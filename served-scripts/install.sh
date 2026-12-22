#!/usr/bin/env bash
set -euo pipefail

APP_URL="@@APP_URL@@"
CONFIG_DIR="/etc/rcaldas-agent"
CONFIG_FILE="$CONFIG_DIR/config.env"
AGENT_BIN="/usr/local/bin/rcaldas-agent"
CRON_FILE="/etc/cron.d/rcaldas-agent"
# Precisa existir NESTE escopo (o do instalador), nao so no do agente:
# e usado tanto pra escrever o config.env quanto pro rsyslog.d abaixo.
LOG_FORWARD_PORT="5514"

need_root() {
  if [[ "$EUID" -ne 0 ]]; then
    echo "Este instalador precisa de sudo/root. Tentando relancar com sudo..."
    exec sudo -E bash "$0" "$@"
  fi
}

ask() {
  local prompt="$1"
  local default="$2"
  local answer
  read < /dev/tty -r -p "$prompt [$default]: " answer || true
  echo "${answer:-$default}"
}

ask_bool() {
  local prompt="$1"
  local default="$2"
  local answer
  read < /dev/tty -r -p "$prompt [$default]: " answer || true
  answer="${answer:-$default}"
  case "${answer,,}" in
    s|sim|y|yes|1|true) echo "true" ;;
    *) echo "false" ;;
  esac
}

need_root "$@"

mkdir -p "$CONFIG_DIR"
chmod 700 "$CONFIG_DIR"

[[ -f "$CONFIG_FILE" ]] && source "$CONFIG_FILE"

DEFAULT_HOST="${HOST_NAME:-$(hostname -s 2>/dev/null || hostname)}"
HOST_NAME="$(ask 'Nome do host para o monitor' "$DEFAULT_HOST")"
# Token: so' pergunta quando NAO existe um. Perguntar com o token atual
# como default tinha dois problemas -- imprimia o segredo em texto claro no
# terminal (o ask() ecoa o default no prompt) e deixava ambiguo o que
# "enter" faz. Foi assim que o m2 acabou reinstalado sem token: a primeira
# execucao nao chegou a registrar, a segunda perguntou, e nao havia como
# saber que a resposta certa era vazio mesmo.
#
# Token nao e' coisa que alguem escolhe: o servidor emite no primeiro
# heartbeat e o agente grava sozinho aqui. Digitar so' faz sentido pra
# mover um host ja cadastrado -- e pra isso da' pra exportar AGENT_TOKEN
# antes de rodar, que o source acima respeita.
if [[ -n "${AGENT_TOKEN:-}" ]]; then
  echo "Token do agente: ja cadastrado, mantendo."
else
  AGENT_TOKEN="$(ask 'Token do agente (vazio para primeiro cadastro)' '')"
fi
DEFAULT_TUNNEL="sim"
[[ "${ENABLE_TUNNEL:-}" == "false" ]] && DEFAULT_TUNNEL="nao"
ENABLE_TUNNEL="$(ask_bool 'Habilitar tunel SSH reverso' "$DEFAULT_TUNNEL")"

cat > "$CONFIG_FILE" <<EOF
APP_URL=$APP_URL
HOST_NAME=$HOST_NAME
AGENT_TOKEN=$AGENT_TOKEN
ENABLE_TUNNEL=$ENABLE_TUNNEL
TUNNEL_RELAY=us.rcaldas.com
TUNNEL_RELAY_PORT=8422
LOG_FORWARD_PORT=$LOG_FORWARD_PORT
EOF
chmod 600 "$CONFIG_FILE"

# Encaminha o syslog local pro coletor central, por dentro do tunel SSH
# (o -L abre 127.0.0.1:$LOG_FORWARD_PORT apontando pro rsyslog do relay).
# So faz sentido se o tunel estiver ligado -- sem ele nao ha caminho.
# Debian 13 nao traz rsyslog (so journald), entao instala se faltar --
# e o rsyslog quem fala com o coletor.
if [[ "$ENABLE_TUNNEL" == "true" ]] && ! command -v rsyslogd >/dev/null 2>&1; then
  echo "instalando rsyslog (necessario pra centralizar logs)..."
  DEBIAN_FRONTEND=noninteractive apt-get -qq install rsyslog > /dev/null 2>&1 ||     echo "  AVISO: nao consegui instalar rsyslog -- logs nao serao centralizados"
fi

if [[ "$ENABLE_TUNNEL" == "true" ]] && [[ -d /etc/rsyslog.d ]]; then
  # O coletor central arquiva em /var/log/remote/%HOSTNAME%/ -- o nome que
  # o rsyslog ANUNCIA, nao o IP (pelo tunel todo mundo chega como
  # 127.0.0.1). Sem fixar aqui, o rsyslog usa o hostname resolvido, e basta
  # o /etc/hosts trazer o nome como apelido de localhost
  # ("127.0.0.1 localhost <nome>", em vez da linha 127.0.1.1 do padrao
  # Debian) pra ele se anunciar como "localhost".
  #
  # O estrago e' silencioso e confunde: o host nunca aparece no Grafana, e
  # os logs dele vao TODOS pro diretorio de outro host, misturados. Foi o
  # caso do 'len' -- levava 27k linhas/dia pro stream do 'us' e parecia
  # simplesmente "nao coletado". Numerado 01 pra valer antes de qualquer
  # regra de saida.
  cat > /etc/rsyslog.d/01-hostname.conf <<EOF
# Fixado pelo /install: o coletor central chaveia por este nome.
\$LocalHostName $HOST_NAME
EOF

  cat > /etc/rsyslog.d/60-forward-central.conf <<EOF
# Fila EM DISCO com teto: se o coletor cair, enfileira ate 200MB e drena
# sozinho quando voltar; se estourar o teto, descarta o mais antigo em vez
# de encher o disco do host. resumeRetryCount=-1 = tenta pra sempre.
action(type="omfwd"
       target="127.0.0.1" port="$LOG_FORWARD_PORT" protocol="tcp"
       queue.type="LinkedList"
       queue.filename="fwd-central"
       queue.maxdiskspace="200m"
       queue.saveonshutdown="on"
       action.resumeRetryCount="-1")
EOF

  # O log do agente e um ARQUIVO, nao syslog -- e por isso a saida dos
  # builds era invisivel no coletor mesmo com o host encaminhando tudo.
  # O log() escreve com 'tee -a', e a saida dos jobs (docker build, git
  # worktree, docker compose pull) vai por redirecionamento direto pro
  # arquivo. Nada disso passa pelo syslog.
  #
  # imfile le o arquivo e injeta no fluxo, entao captura tudo que for
  # escrito nele, independente de como foi escrito.
  #
  # Numerado 59 e nao 61 de proposito: o filtro abaixo precisa rodar ANTES
  # do encaminhamento do 60-forward-central.conf, e o rsyslog avalia as
  # regras na ordem alfabetica dos arquivos.
  cat > /etc/rsyslog.d/59-agent-log.conf <<'AGENTLOGEOF'
module(load="imfile")

input(type="imfile"
      File="/var/log/rcaldas-agent.log"
      Tag="rcaldas-agent"
      Severity="info"
      Facility="local0"
      # Sem isto o rsyslog reprocessa o arquivo inteiro a cada restart e
      # duplica o historico no coletor.
      #
      # O arquivo de estado vai pro WorkDirectory do rsyslog.conf principal
      # (/var/spool/rsyslog no Debian, conferido em us e bag). Se algum host
      # nao tiver essa diretiva, o imfile grava o estado no diretorio
      # corrente -- que sob systemd e a raiz. Se aparecer imfile-state:* em
      # /, e' isso.
      PersistStateInterval="200")

# "heartbeat ok" e uma linha por minuto por host, com o JSON inteiro da
# resposta -- a maior parte do volume deste arquivo, e nao informa nada
# que o Monitor ja nao mostre melhor (lastSeen). Descartado aqui, antes de
# ocupar banda do tunel e espaco no Loki. A FALHA continua passando, que e
# a linha que importa.
if $programname == "rcaldas-agent" and $msg contains "heartbeat ok:" then stop
AGENTLOGEOF

  systemctl restart rsyslog &> /dev/null || true
fi

# Mail local -> journal -> coletor central.
#
# Um monte de coisa do sistema so' avisa por mail local pro root e nunca
# passa pelo syslog: saida de cron que falhou, apt/unattended-upgrades,
# mdadm, smartd, zed. Sem isto e' descartado em silencio -- foi exatamente
# assim que um disco com erro de I/O no host 'bag' passou 3 dias despercebido,
# com o zed configurado e apontando pro email certo.
#
# Isto NAO e' um MTA: nao entrega nada, nao tem fila, nao pode ficar preso.
# Joga no journal, que ja vai pro Loki (90 dias, pesquisavel, com grafico).
# Email como canal de alerta ja provou que falha calado nesta infra: o 'us'
# ficou com 17 mensagens presas na fila por dias sem ninguem perceber.
MAIL_SHIM="/usr/local/sbin/mail-to-journal"
mkdir -p /usr/local/sbin
cat > "$MAIL_SHIM" <<'SHIMEOF'
#!/bin/bash
# Recebe destinatarios em argv e a mensagem inteira em stdin, como o
# sendmail. argv nao e' interpretado de proposito: o que importa e' o
# conteudo, e tudo que chega aqui merece ficar registrado.
destinatarios="$*"
{
  echo "--- inicio de mail local (para: ${destinatarios:-root}) ---"
  cat
  echo "--- fim de mail local ---"
} | /usr/bin/logger -t local-mail -p mail.err
exit 0
SHIMEOF
chmod 755 "$MAIL_SHIM"

# Guarda o sendmail real UMA vez. O teste "nao e' link" e' o que impede a
# segunda execucao do instalador de salvar o proprio shim como "original" e
# perder o binario de verdade pra sempre.
for sm in /usr/sbin/sendmail /usr/lib/sendmail; do
  if [[ -e "$sm" && ! -L "$sm" ]]; then
    cp -a "$sm" "$sm.real-mta" 2>/dev/null || true
  fi
  ln -sf "$MAIL_SHIM" "$sm" 2>/dev/null || true
done
echo "mail local -> journal (tag local-mail); sendmail real, se havia, em *.real-mta"

# Estado de disco -> journal -> coletor central.
#
# O log da EVENTO, nunca ESTADO: o zed do ZFS grita quando o erro JA
# aconteceu, e um pool degradando devagar nao gera linha nenhuma. Foi assim
# que um disco com erro de I/O passou 3 dias despercebido -- quem contou a
# historia no fim nao foi o log, foi rodar smartctl na mao.
#
# No-op onde nao houver zpool/smartctl, entao custa zero no resto da frota.
# smartmontools entra se faltar, tolerando falha: isto e monitoramento, nao
# pode derrubar a instalacao do agente.
if ! command -v smartctl >/dev/null 2>&1; then
  DEBIAN_FRONTEND=noninteractive apt-get -qq install smartmontools > /dev/null 2>&1 || true
fi

cat > /usr/local/sbin/rcaldas-disk-health <<'DHEOF'
#!/bin/bash
# Sem -e: e COLETA, nao acao. Um smartctl que falha num disco nao pode
# impedir a checagem dos outros nem derrubar o timer.
set -uo pipefail
ok()       { logger -t disk-health -p daemon.info "$*"; }
problema() { logger -t disk-health -p daemon.err  "$*"; }

if command -v zpool >/dev/null 2>&1; then
  saida=$(zpool status -x 2>/dev/null)
  if [ -n "$saida" ]; then
    if [ "$saida" = "all pools are healthy" ]; then
      ok "zfs: todos os pools saudaveis"
    else
      # Uma linha de log por linha: o Loki indexa por linha, e um bloco de
      # 20 linhas numa entrada so fica ilegivel na busca.
      printf '%s\n' "$saida" | while IFS= read -r linha; do
        [ -n "$linha" ] && problema "zfs: $linha"
      done
    fi
  fi
  # Contadores por vdev: o -x acima pode dizer que esta tudo bem enquanto
  # um disco acumula CKSUM -- o ZFS corrige e segue.
  zpool status 2>/dev/null | awk '
    /^	NAME/ { t=1; next }
    /^$/       { t=0 }
    t && NF>=5 && $3 ~ /^[0-9]+$/ && ($3+0 || $4+0 || $5+0) {
      printf "%s READ=%s WRITE=%s CKSUM=%s\n", $1, $3, $4, $5
    }' | while IFS= read -r l; do
      [ -n "$l" ] && problema "zfs erros: $l"
    done
fi

if command -v smartctl >/dev/null 2>&1; then
  lsblk -dno NAME,TYPE 2>/dev/null | awk '$2=="disk"{print $1}' | while IFS= read -r d; do
    [ -z "$d" ] && continue
    saude=$(smartctl -H "/dev/$d" 2>/dev/null | awk -F': *' '/overall-health/{print $2}')
    [ -z "$saude" ] && continue
    # PASSED e o indicador MENOS informativo do SMART: ele so reprova
    # quando um atributo cruza o limiar, e um disco pode ter centenas de
    # setores realocados antes disso. Os contadores e que contam a
    # historia -- por isso vao junto, e por isso a soma decide o nivel.
    linha=$(smartctl -A "/dev/$d" 2>/dev/null | awk '
      /Reallocated_Sector_Ct/ {r=$10} /Current_Pending_Sector/ {p=$10}
      /Offline_Uncorrectable/ {o=$10}  /Reported_Uncorrect/     {u=$10}
      END { printf "realoc=%d pendentes=%d incorrigiveis=%d reportados=%d|%d",
                   r+0, p+0, o+0, u+0, (r+0)+(p+0)+(o+0)+(u+0) }')
    soma=$(printf '%s' "$linha" | cut -d"|" -f2)
    attrs=$(printf '%s' "$linha" | cut -d"|" -f1)
    if [ "$saude" = "PASSED" ] && [ "$soma" = "0" ]; then
      ok "smart /dev/$d: $saude ($attrs)"
    else
      problema "smart /dev/$d: $saude ($attrs)"
    fi
  done
fi
DHEOF
chmod 755 /usr/local/sbin/rcaldas-disk-health

if command -v systemctl >/dev/null 2>&1; then
  cat > /etc/systemd/system/rcaldas-disk-health.service <<'DHSEOF'
[Unit]
Description=Coleta estado de disco (ZFS/SMART) para o journal

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/rcaldas-disk-health
DHSEOF
  cat > /etc/systemd/system/rcaldas-disk-health.timer <<'DHTEOF'
[Unit]
Description=Estado de disco de hora em hora

[Timer]
OnBootSec=5min
OnUnitActiveSec=1h
AccuracySec=1min

[Install]
WantedBy=timers.target
DHTEOF
  systemctl daemon-reload
  systemctl enable --now rcaldas-disk-health.timer &> /dev/null || true
fi

cat > "$AGENT_BIN" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

CONFIG_FILE="/etc/rcaldas-agent/config.env"
[[ -f "$CONFIG_FILE" ]] && source "$CONFIG_FILE"

APP_URL="${APP_URL:-https://web.rcaldas.com}"
HOST_NAME="${HOST_NAME:-$(hostname -s 2>/dev/null || hostname)}"
AGENT_TOKEN="${AGENT_TOKEN:-}"
ENABLE_TUNNEL="${ENABLE_TUNNEL:-false}"
TUNNEL_RELAY="${TUNNEL_RELAY:-us.rcaldas.com}"
TUNNEL_RELAY_PORT="${TUNNEL_RELAY_PORT:-8422}"
# Porta local que o -L do tunel expoe apontando pro rsyslog do relay.
LOG_FORWARD_PORT="${LOG_FORWARD_PORT:-5514}"
# So setado em hosts com papel de router (hoje, a mao no config.env; no
# futuro, pelo instalador /router). Vazio aqui = bloco de descoberta abaixo
# nunca roda, custo zero pro resto da frota.
DHCP_LEASES_FILE="${DHCP_LEASES_FILE:-}"
VERSION="@@AGENT_VERSION@@"
# Lista de stacks conhecidas (lib/stacks.ts, fonte unica) -- [{"name",
# "dir","composeFile"}]. service-inventory e deploy percorrem isto E
# PULAM qualquer "dir" que nao exista neste host: uma stack so aparece de
# verdade depois do bootstrap manual dela (clone + .env + Mongo + HAProxy,
# ver README da stack) em CADA host, nunca so por entrar nesta lista.
STACKS_JSON='@@STACKS_JSON@@'
LOG="/var/log/rcaldas-agent.log"
PENDING_RESULTS_FILE="/etc/rcaldas-agent/pending-results.json"
TIMER_FILE="/etc/systemd/system/rcaldas-agent.timer"
QUIET_STAMP="/etc/rcaldas-agent/quiet-since"
QUIET_COUNT="/etc/rcaldas-agent/quiet-count"

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" | tee -a "$LOG" >/dev/null; }
json_escape() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g' | sed -z 's/\n/\\n/g; s/\t/\\t/g'; }

ipv4=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") {print $(i+1); exit}}' || true)
ipv6=$(ip -6 addr show scope global 2>/dev/null | grep '/64' | grep -v 'temporary|deprecated' | awk '{print $2}' | cut -d/ -f1 | head -1 || true)
uptime_seconds=$(cut -d' ' -f1 /proc/uptime 2>/dev/null | cut -d. -f1 || echo 0)
load1=$(awk '{print $1}' /proc/loadavg 2>/dev/null || echo 0)

# CPU% medio DESDE O CICLO ANTERIOR (delta de /proc/stat guardado em
# arquivo de estado), nao amostra instantanea. Janela de ~60s: o provedor
# (Linode) so alerta na media de 2 HORAS, entao aqui da pra ver o problema
# muito antes. Mesma unidade do painel deles: 100% = 1 nucleo.
CPU_STATE="/etc/rcaldas-agent/cpu.state"
cpu_count=$(nproc 2>/dev/null || echo 1)
cpu_pct=0
cpu_now=$(awk '/^cpu /{t=0; for(i=2;i<=NF;i++) t+=$i; print t, $5+$6; exit}' /proc/stat 2>/dev/null || echo "0 0")
cur_total=$(echo "$cpu_now" | cut -d' ' -f1)
cur_idle=$(echo "$cpu_now" | cut -d' ' -f2)
if [[ -s "$CPU_STATE" ]]; then
  prev_total=$(cut -d' ' -f1 "$CPU_STATE" 2>/dev/null || echo 0)
  prev_idle=$(cut -d' ' -f2 "$CPU_STATE" 2>/dev/null || echo 0)
  dt=$((cur_total - prev_total))
  di=$((cur_idle - prev_idle))
  if [[ "$dt" -gt 0 ]]; then
    cpu_pct=$(( (100 * cpu_count * (dt - di)) / dt ))
  fi
fi
printf '%s %s' "$cur_total" "$cur_idle" > "$CPU_STATE" 2>/dev/null || true

# Quem esta consumindo -- o detalhe que o alerta do provedor nao da.
top_cpu=$(ps -eo pcpu,comm --sort=-pcpu --no-headers 2>/dev/null | head -3 | awk '{printf "%s%s %s%%", (NR>1?", ":""), $2, $1}' || true)
disk_pct() { df -P "$1" 2>/dev/null | awk 'NR==2 {gsub("%", "", $5); print $5}'; }
disk_dev() { df -P "$1" 2>/dev/null | awk 'NR==2 {print $1}'; }

disk_root=$(disk_pct / || echo 0)
root_dev=$(disk_dev /)
disk_var_pct="null"
disk_varlog_pct="null"
if [[ -d /var ]]; then
  var_dev=$(disk_dev /var)
  [[ -n "$var_dev" && "$var_dev" != "$root_dev" ]] && disk_var_pct=$(disk_pct /var)
fi
if [[ -d /var/log ]]; then
  varlog_dev=$(disk_dev /var/log)
  [[ -n "$varlog_dev" && "$varlog_dev" != "$root_dev" && "$varlog_dev" != "${var_dev:-}" ]] && disk_varlog_pct=$(disk_pct /var/log)
fi
memory_pct=$(awk '/MemTotal/ {total=$2} /MemAvailable/ {avail=$2} END {if(total>0) printf "%d", ((total-avail)*100/total); else print 0}' /proc/meminfo 2>/dev/null || echo 0)

# Descoberta de dispositivo (so em host com papel de router). Compara o
# lease file do dnsmasq contra os MACs ja vistos e reporta so os novos --
# vira alarme type:"alarm" (pipeline agnostico de origem, sem mudar nada no
# servidor), que upsertIncident transforma em incidente newdev:<mac>. Uma
# linha por MAC em KNOWN_MACS_FILE evita re-reportar o mesmo host a cada
# minuto -- so entra de novo a cada minuto ele, mas so soma ${count},
# nao reenvia email.
KNOWN_MACS_FILE="/etc/rcaldas-agent/known-macs.state"
newdev_results=""
if [[ -n "$DHCP_LEASES_FILE" && -f "$DHCP_LEASES_FILE" ]]; then
  touch "$KNOWN_MACS_FILE"
  while read -r _expiry mac ip hostname _clientid; do
    [[ -z "$mac" ]] && continue
    grep -qxF "$mac" "$KNOWN_MACS_FILE" && continue
    echo "$mac" >> "$KNOWN_MACS_FILE"
    hn="${hostname:-desconhecido}"
    [[ "$hn" == "*" ]] && hn="desconhecido"
    msg="Novo dispositivo na LAN: $mac, IP $ip, hostname $hn"
    [[ -n "$newdev_results" ]] && newdev_results="$newdev_results,"
    newdev_results="$newdev_results{\"id\":\"newdev:$mac\",\"type\":\"alarm\",\"status\":\"new\",\"message\":\"$(json_escape "$msg")\",\"details\":{\"mac\":\"$mac\",\"ip\":\"$(json_escape "$ip")\",\"hostname\":\"$(json_escape "$hn")\"}}"
  done < "$DHCP_LEASES_FILE"
fi
if [[ -n "$newdev_results" ]]; then
  if [[ -s "$PENDING_RESULTS_FILE" ]]; then
    # Colchetes escapados: sem a \, o sed le "[//; s/]" como UMA classe de
    # caracteres e nao tira nada -- a fila virava [[...],{...}], JSON que o
    # servidor rejeita, e o lote inteiro (backup, benchmark) se perdia.
    existente=$(sed 's/^\[//; s/\]$//' "$PENDING_RESULTS_FILE")
    [[ -n "$existente" ]] && newdev_results="$existente,$newdev_results"
  fi
  printf '[%s]' "$newdev_results" > "$PENDING_RESULTS_FILE"
fi

# So o runner tem este arquivo (escrito pelo setup-backup-runner): uso do
# disco onde os backups sao guardados. E o numero que decide se cabe mais
# um host no plano -- sem ele, so se descobre quando enche.
backup_disk_pct="null"
if [[ -s /etc/rcaldas-backup/snapshot-root ]]; then
  bkp_root=$(cat /etc/rcaldas-backup/snapshot-root)
  [[ -d "$bkp_root" ]] && backup_disk_pct=$(disk_pct "$bkp_root")
  [[ -z "$backup_disk_pct" ]] && backup_disk_pct="null"
fi

# Rename atomico em vez de truncar: se o POST falhar, o lote ainda existe
# em .sending e volta pra fila no fim. Truncar antes de saber se o envio
# deu certo perde o lote sempre que o servidor/rede estiver fora.
results_payload="[]"
SENDING_FILE="$PENDING_RESULTS_FILE.sending"
# Sobrou .sending de uma execucao anterior que morreu no meio? Recupera.
if [[ -s "$SENDING_FILE" ]]; then
  cat "$SENDING_FILE" >> "$PENDING_RESULTS_FILE" 2>/dev/null || true
  rm -f "$SENDING_FILE"
fi
if [[ -s "$PENDING_RESULTS_FILE" ]]; then
  mv "$PENDING_RESULTS_FILE" "$SENDING_FILE"
  results_payload=$(cat "$SENDING_FILE")
fi

# Porta do tunel reverso que este agente ja tem aberto agora, se tiver --
# reportado no heartbeat, e usado abaixo pra decidir se precisa abrir,
# trocar ou derrubar, sem depender de nenhum job vindo do servidor.
active_port=$(ps -Af | grep -- '-fNR ' | grep "$TUNNEL_RELAY" | grep -v grep | sed -n 's/.*-fNR \([0-9]*\):.*/\1/p' | head -1 || true)
# Para ONDE o tunel aponta deste lado, nao so' em que porta ele escuta do
# outro. Um tunel pode estar "aberto" e nao levar a lugar nenhum: se
# apontar pra uma porta onde nao ha sshd, quem chega pelo relay leva
# connection reset. Comparar so' a porta remota nunca detecta isso.
active_local=$(ps -Af | grep -- '-fNR ' | grep "$TUNNEL_RELAY" | grep -v grep | sed -n 's/.*-fNR [0-9]*:[^:]*:\([0-9]*\).*/\1/p' | head -1 || true)

payload=$(cat <<JSON
{
  "host":"$(json_escape "$HOST_NAME")",
  "token":"$(json_escape "$AGENT_TOKEN")",
  "version":"$VERSION",
  "time":"$(date -u '+%Y-%m-%dT%H:%M:%SZ')",
  "network":{"ipv4":"$(json_escape "$ipv4")","ipv6":"$(json_escape "$ipv6")"},
  "system":{"uptime":$uptime_seconds,"load1":$load1,"cpuPct":$cpu_pct,"cpuCount":$cpu_count,"topCpu":"$(json_escape "$top_cpu")","diskRootPct":$disk_root,"diskVarPct":$disk_var_pct,"diskVarLogPct":$disk_varlog_pct,"backupDiskPct":$backup_disk_pct,"memoryPct":$memory_pct},
  "tunnel":{"enabled":$ENABLE_TUNNEL,"activeRemotePort":${active_port:-null}},
  "capabilities":["heartbeat","tcp_banner","tunnel","service-inventory","build","repo-heads","deploy","image-check","image-apply"],
  "results":$results_payload
}
JSON
)

response=$(curl -fsS -m 20 -H 'Content-Type: application/json' -X POST "$APP_URL/heartbeat" -d "$payload") || {
  log "heartbeat falhou"
  # Devolve o lote pra fila -- o proximo ciclo tenta de novo.
  if [[ -s "$SENDING_FILE" ]]; then
    cat "$SENDING_FILE" >> "$PENDING_RESULTS_FILE" 2>/dev/null || true
    rm -f "$SENDING_FILE"
  fi
  exit 1
}

# Entregue com sucesso: so agora o lote pode ser descartado.
rm -f "$SENDING_FILE"

new_token=$(printf '%s' "$response" | sed -n 's/.*"token":"\([^"]*\)".*/\1/p')
if [[ -n "$new_token" && -z "$AGENT_TOKEN" ]]; then
  sed -i "s/^AGENT_TOKEN=.*/AGENT_TOKEN=$new_token/" "$CONFIG_FILE"
  log "token do agente salvo"
fi

# Chave do host que faz backup da frota, distribuida pelo servidor. Fica
# aqui, e nao so no /init, pra que TROCAR DE RUNNER nao exija reprovisionar
# host nenhum: muda o arquivo no servidor e em ate 60s todo mundo autorizou
# a chave nova sozinho.
runner_key=$(printf '%s' "$response" | sed -n 's/.*"backupRunnerKey":"\([^"]*\)".*/\1/p')
if [[ -n "$runner_key" ]]; then
  bkp_home=$(getent passwd rcaldas 2>/dev/null | cut -d: -f6)
  if [[ -n "$bkp_home" && -d "$bkp_home" ]]; then
    bkp_auth="$bkp_home/.ssh/authorized_keys"
    mkdir -p "$bkp_home/.ssh" && chmod 700 "$bkp_home/.ssh"
    # So' cria se nao existe. `touch` em arquivo existente atualiza a data, e
    # este arquivo e' um LINK pro authorized_keys do live (Syncthing): cada
    # heartbeat de cada host mudava a data do arquivo sincronizado, o
    # Syncthing nunca terminava de sincronizar ("file modified but not
    # rescanned") e o alerta de log do bag disparou dezenas de vezes em 23/10.
    [[ -e "$bkp_auth" ]] || touch "$bkp_auth"
    if ! grep -qsF "$runner_key" "$bkp_auth"; then
      # Remove chave de runner anterior antes de gravar a nova, senao a
      # cada troca sobraria uma chave velha ainda valida no host.
      #
      # --follow-symlinks NAO e' opcional aqui. Em host com Syncthing este
      # arquivo e' um LINK pra /var/rcaldas/live/home/.ssh/authorized_keys,
      # que e' a fonte unica de chaves da frota. O sed -i escreve num
      # temporario e renomeia por cima do caminho: sem esta flag ele
      # SUBSTITUI o link por arquivo comum, o host silenciosamente para de
      # receber chave nova pelo Syncthing, e ninguem percebe ate precisar
      # entrar num host a partir de um cliente novo. Foi assim que 4 hosts
      # (us, bag, len, tp) ficaram com o link quebrado enquanto o .ssh/config
      # e o .bashrc do lado continuavam linkados -- exatamente a assimetria
      # que denunciou o problema.
      sed -i --follow-symlinks '/backup-runner@/d' "$bkp_auth" 2>/dev/null || true
      echo "$runner_key" >> "$bkp_auth"
      # chown/chmod no ALVO do link, nao no link (chmod num symlink nao faz
      # nada util, e chown trocaria o dono do link, nao do arquivo).
      alvo_auth=$(readlink -f "$bkp_auth")
      chown rcaldas: "$alvo_auth" 2>/dev/null || true
      chmod 600 "$alvo_auth" 2>/dev/null || true
      log "chave do runner de backup autorizada"
    fi
  fi
fi

# Reconciliacao do tunel: compara o estado desejado com o que existe de
# fato, a cada heartbeat. Se o processo cair, o ciclo seguinte (ate 60s)
# reabre sozinho -- mesma ideia do polling do zxnet.
#
# wanted_port vazio significa "nao deve haver tunel": ou o host desabilitou
# localmente, ou o admin desligou no Monitor. A comparacao abaixo fica FORA
# de qualquer if de ENABLE_TUNNEL de proposito -- com ela dentro, desligar
# o tunel nunca derrubava o que ja estava aberto, e o us acabou com um
# tunel orfao apontando pra ele mesmo.
wanted_port=""
if [[ "$ENABLE_TUNNEL" == "true" ]]; then
  wanted_port=$(printf '%s' "$response" | sed -n 's/.*"tunnel":{"enabled":true,"port":\([0-9]*\).*/\1/p')
fi

# Porta onde o sshd DESTE host escuta. Descoberta, nunca fixa: a frota usa
# 8422, mas um host novo pode estar em 22 antes de o /init trocar.
#
# Sem fallback de proposito. O fallback pra 22 que existia aqui criava um
# tunel quebrado e PERMANENTE: o agente sobe junto com o boot e chega neste
# ponto antes de o sshd terminar de subir (medido no r64: boot 02:20:51,
# tunel aberto 02:21:07, 16s depois), a deteccao volta vazia, o tunel abre
# apontando pra 127.0.0.1:22 -- onde nao ha nada -- e a reconciliacao nunca
# mais mexe nele, porque a porta REMOTA esta certa. Resultado: o Monitor
# mostra tunel de pe, e todo acesso por ele (inclusive o backup) falha com
# connection reset. Vazio agora significa "tenta de novo no proximo ciclo",
# 60s depois, com o sshd ja no ar.
local_ssh_port=$(ss -4tlnp 2>/dev/null | awk '/sshd/ {print $4}' | sed 's/.*://' | head -1)

if [[ -n "$active_port" && "$active_port" != "$wanted_port" ]]; then
  log "derrubando tunel na porta $active_port (desejado: ${wanted_port:-nenhum})"
  pkill -f -- "-fNR $active_port:.*$TUNNEL_RELAY" &> /dev/null || true
  active_port=""
elif [[ -n "$active_port" && -n "$local_ssh_port" && -n "$active_local" && "$active_local" != "$local_ssh_port" ]]; then
  # Mesma porta remota, alvo local errado -- o caso do tunel que existe e
  # nao serve pra nada. Derruba pra reabrir apontando certo logo abaixo.
  log "tunel na porta $active_port aponta pro 127.0.0.1:$active_local, mas o sshd esta em $local_ssh_port -- reabrindo"
  pkill -f -- "-fNR $active_port:.*$TUNNEL_RELAY" &> /dev/null || true
  active_port=""
fi

if [[ -n "$wanted_port" && -z "$active_port" && -n "$local_ssh_port" ]]; then
  log "abrindo tunel reverso na porta $wanted_port via $TUNNEL_RELAY (sshd local em $local_ssh_port)"
  # O mesmo processo ssh leva as duas direcoes: -R da acesso ao host, -L
  # leva o syslog daqui pro coletor do us. Um processo so, reaproveitando
  # o loop de reconciliacao que ja se auto-recupera -- e nenhuma porta
  # nova exposta na internet, porque tudo trafega dentro do SSH.
  ssh -i /root/.ssh/id_ed25519 -o UserKnownHostsFile=/etc/rcaldas-agent/known_hosts -o StrictHostKeyChecking=accept-new       -fNR "$wanted_port:127.0.0.1:$local_ssh_port"       -L "$LOG_FORWARD_PORT:127.0.0.1:514"       -p "$TUNNEL_RELAY_PORT" "zxnet@$TUNNEL_RELAY" 2>>"$LOG"       || log "falha ao abrir tunel na porta $wanted_port"
elif [[ -n "$wanted_port" && -z "$active_port" && -z "$local_ssh_port" ]]; then
  # Nao da' pra abrir sem saber pra onde apontar. Silencio aqui seria pior
  # que o bug antigo: o tunel simplesmente nunca subiria e nada diria por
  # que. Normal nos primeiros segundos de boot; persistente e' problema.
  log "sshd local ainda nao esta escutando -- adiando o tunel pro proximo ciclo"
fi

# Jobs: o heartbeat so avisa que existe algo; o conteudo vem daqui. Cada
# tipo e uma acao conhecida do agente -- nunca comando arbitrario vindo do
# servidor. O resultado volta pela mesma fila dos results, que so e limpa
# apos POST com sucesso, entao nada se perde se o servidor cair no meio.
if printf '%s' "$response" | grep -q '"hasJobs":true'; then
  jobs=$(curl -fsS -m 20 -H 'Content-Type: application/json' -X POST "$APP_URL/agent-jobs"     -d "{\"host\":\"$(json_escape "$HOST_NAME")\",\"token\":\"$(json_escape "$AGENT_TOKEN")\"}" 2>/dev/null || true)
  job_results=""
  while IFS= read -r job; do
    [[ -z "$job" ]] && continue
    jid=$(printf '%s' "$job" | sed -n 's/.*"id":"\([^"]*\)".*/\1/p')
    jtype=$(printf '%s' "$job" | sed -n 's/.*"type":"\([^"]*\)".*/\1/p')
    [[ -z "$jid" || -z "$jtype" ]] && continue

    jstatus="fail"; jmsg="tipo desconhecido: $jtype"; info_result=""
    case "$jtype" in
      backup-config)
        log "job $jid: regerando configs de backup"
        if curl -fsSL "$APP_URL/backup-config?runner=$HOST_NAME" | bash >> "$LOG" 2>&1; then
          jstatus="ok"; jmsg="configs de backup atualizadas"
        else
          jmsg="falha ao aplicar configs de backup"
        fi
        ;;
      update-agent)
        log "job $jid: atualizando o proprio agente"
        # Roda em background e desacoplado: o /install reescreve este
        # mesmo arquivo, entao continuar executando daqui e furada.
        setsid bash -c "sleep 2; curl -fsSL '$APP_URL/install' | bash" >> "$LOG" 2>&1 &
        jstatus="ok"; jmsg="atualizacao do agente disparada"
        ;;
      host-info)
        log "job $jid: coletando informacoes do host (fastfetch)"
        # Mesmo comando filtrado que roda no fim do /init. Vai como result
        # SEPARADO (type:info, id fixo "host-info", nao o $jid do job) --
        # o texto e bem maior que o resto e o servidor trata os dois canais
        # de forma diferente (job trunca em 500 chars, info nao).
        if ! command -v fastfetch >/dev/null 2>&1; then
          jmsg="fastfetch nao instalado neste host"
        else
          info_text=$(fastfetch --logo none --pipe true -s "OS:Host:Kernel:Uptime:Packages:Shell:CPU:GPU:Memory:Swap:Disk:LocalIP:Locale" 2>&1)
          if [[ -n "$info_text" ]]; then
            jstatus="ok"; jmsg="fastfetch coletado"
            info_result=",{\"id\":\"host-info\",\"type\":\"info\",\"status\":\"ok\",\"message\":\"$(json_escape "$info_text")\"}"
          else
            jmsg="fastfetch sem saida"
          fi
        fi
        ;;
      service-inventory)
        log "job $jid: inventariando servicos do compose"
        # Tres results pequenos por stack em vez de um JSON montado aqui.
        # Compor um objeto so exigiria jq com --slurpfile e bem mais shell
        # dentro do template literal do JS -- que e onde este arquivo ja se
        # queimou duas vezes. Cada linha abaixo e independente e trivial de
        # checar.
        #
        # Percorre TODAS as stacks de STACKS_JSON (ver topo deste arquivo),
        # pulando qualquer "dir" que nao exista neste host -- e' assim que
        # um host sem a stack bndes clonada simplesmente nao reporta nada
        # dela, sem job falho e sem precisar saber de antemao quais hosts
        # tem o que.
        if ! command -v jq >/dev/null 2>&1; then
          jmsg="jq nao instalado neste host"
        else
          inv_ok=0
          inv_tried=0
          while IFS= read -r inv_st; do
            inv_stack=$(printf '%s' "$inv_st" | jq -r .name)
            inv_dir=$(printf '%s' "$inv_st" | jq -r .dir)
            inv_file=$(printf '%s' "$inv_st" | jq -r .composeFile)
            [[ -d "$inv_dir" ]] || continue
            [[ -f "$inv_dir/$inv_file" ]] || continue
            inv_tried=$((inv_tried + 1))

            # Guarda de saida em cada pipeline, pelo mesmo motivo do git
            # abaixo: com pipefail, um docker compose que falhe derrubaria o
            # agente inteiro em vez de so' falhar o job.
            #
            # (Nunca use crase em comentario deste arquivo -- ela fecha o
            # template literal do JS e o build quebra com erro de parse de
            # ecmascript, nao de bash.)
            inv_dec=$(cd "$inv_dir" && docker compose -f "$inv_file" config --format json 2>/dev/null \
              | jq -c '[.services | to_entries[] | {name: .key, image: (.value.image // "")}]' 2>/dev/null || echo "")
            inv_run=$(cd "$inv_dir" && docker compose -f "$inv_file" ps --all --format json 2>/dev/null \
              | jq -sc '[.[] | {name: .Service, image: .Image, state: .State}]' 2>/dev/null || echo "")
            # Montado por jq com --argjson, nunca concatenando string: aspas
            # dentro de aspas dentro de template literal e' onde este arquivo
            # ja quebrou a frota inteira uma vez.
            # safe.directory nas TRES chamadas de git, e nao e' zelo: sob
            # systemd o HOME vem VAZIO, entao o git nao le /root/.gitconfig e
            # recusa um repo cujo dono e' outro usuario (aqui uid 8484 vs root)
            # com "dubious ownership" e exit 128. Pelo sudo funciona -- o sudo
            # seta HOME=/root -- o que faz o teste manual passar e o agente de
            # verdade falhar. Custou uma sessao inteira de diagnostico.
            #
            # E cada pipeline tem "|| echo", tambem obrigatorio: com
            # "set -o pipefail" o 128 do git vira o status do PIPELINE, que
            # vira o status da substituicao de comando, que com "set -e" mata
            # o agente inteiro -- heartbeat junto. Nenhum job pode ter esse
            # poder; na duvida ele reporta vazio e o ciclo continua.
            inv_git="git -c safe.directory=*"
            # --untracked-files=no de proposito: arquivo solto no diretorio nao
            # e' deriva de deploy. Sem isso, qualquer script temporario no host
            # apareceria como alarme -- e alarme que acende por qualquer coisa
            # e' alarme que se aprende a ignorar.
            # --ignore-submodules=all pelo mesmo motivo: o deploy faz merge do
            # repo raiz e nunca 'submodule update' (producao roda imagem, nao
            # o fonte), entao TODA promocao deixava car/web/wallet... como
            # " M" -- ponteiro de submodulo, ruido permanente no banner.
            inv_dirty=$(cd "$inv_dir" && $inv_git status --porcelain --untracked-files=no --ignore-submodules=all 2>/dev/null | awk '{print $NF}' | jq -Rsc 'split("\n") | map(select(. != ""))' 2>/dev/null || echo "[]")
            inv_dirty="${inv_dirty:-[]}"
            inv_ahead=$(cd "$inv_dir" && $inv_git rev-list --count '@{u}'..HEAD 2>/dev/null || echo 0)
            inv_behind=$(cd "$inv_dir" && $inv_git rev-list --count HEAD..'@{u}' 2>/dev/null || echo 0)
            # HEAD local. 'behind' depende de '@{u}', que so' e' verdade logo apos
            # um fetch -- e o inventario nao faz fetch, entao marcava 0 mesmo com o
            # host atrasado. O sha nao depende disso: o servidor ja le o HEAD do
            # repo pela API do GitHub e compara.
            inv_head=$(cd "$inv_dir" && $inv_git rev-parse HEAD 2>/dev/null || echo "")
            inv_repo=$(jq -nc --argjson dirty "$inv_dirty" --arg a "$inv_ahead" --arg b "$inv_behind" --arg h "$inv_head" \
              '{dirty: $dirty, ahead: ($a | tonumber), behind: ($b | tonumber), head: $h}' 2>/dev/null)
            if [[ -n "$inv_dec" && -n "$inv_run" && -n "$inv_repo" ]]; then
              inv_ok=$((inv_ok + 1))
              info_result="$info_result,{\"id\":\"services-declared:$inv_stack\",\"type\":\"inventory\",\"status\":\"ok\",\"message\":\"$(json_escape "$inv_dec")\"}"
              info_result="$info_result,{\"id\":\"services-running:$inv_stack\",\"type\":\"inventory\",\"status\":\"ok\",\"message\":\"$(json_escape "$inv_run")\"}"
              info_result="$info_result,{\"id\":\"repo-state:$inv_stack\",\"type\":\"inventory\",\"status\":\"ok\",\"message\":\"$(json_escape "$inv_repo")\"}"
            fi
          done < <(printf '%s' "$STACKS_JSON" | jq -c '.[]')

          if [[ "$inv_ok" -gt 0 ]]; then
            jstatus="ok"; jmsg="inventario coletado ($inv_ok/$inv_tried stacks)"
          else
            jmsg="nenhuma stack com compose neste host, ou falha ao ler compose config/ps"
          fi
        fi
        ;;
      deploy)
        # Reconciliacao: traz o commit novo e converge o estado do host pro
        # que o repo declara. NAO decide nada -- quem decidiu foi o commit.
        #
        # Roda tudo como o DONO do repo, nunca como root: um git pull de
        # root deixaria objetos root-owned dentro do .git e quebraria o
        # proximo comando do usuario. De quebra, a credencial do registry
        # sai do lugar certo, sem gambiarra de DOCKER_CONFIG.
        # UM job de deploy reconcilia TODAS as stacks presentes neste host
        # (ver STACKS_JSON no topo) -- nao ha um job por stack: o host que
        # tem rcaldas e bndes aplica as duas no mesmo ciclo, e o que so
        # tem rcaldas (ainda nao fez o bootstrap da bndes) so aplica essa,
        # sem erro pela outra nao existir.
        d_run="/usr/sbin/runuser -u rcaldas -- env HOME=/var/rcaldas"
        d_ok=0
        d_tried=0
        d_msgs=""
        while IFS= read -r d_st; do
          d_stack=$(printf '%s' "$d_st" | jq -r .name)
          d_dir=$(printf '%s' "$d_st" | jq -r .dir)
          d_file=$(printf '%s' "$d_st" | jq -r .composeFile)
          [[ -d "$d_dir" ]] || continue
          d_tried=$((d_tried + 1))
          log "job $jid: reconciliando $d_dir"
          if [[ ! -d "$d_dir/.git" ]]; then
            d_msgs="$d_msgs; [$d_stack] nao e' um repo git"
          elif ! $d_run git -C "$d_dir" fetch -q origin main 2>>"$LOG"; then
            d_msgs="$d_msgs; [$d_stack] fetch falhou"
          else
            d_local=$($d_run git -C "$d_dir" rev-parse HEAD 2>/dev/null || echo "")
            d_remoto=$($d_run git -C "$d_dir" rev-parse origin/main 2>/dev/null || echo "")
            if [[ -z "$d_local" || -z "$d_remoto" ]]; then
              d_msgs="$d_msgs; [$d_stack] nao consegui resolver os shas"
            # Git em dia NAO quer dizer containers em dia. Ate a 2.21 este
            # ramo so' reportava "ja em dia" e saia -- e ai uma falha entre o
            # merge e o up -d virava deriva PERMANENTE: em 17/12 o merge da
            # bndes passou, o pull morreu no rate limit do Docker Hub (redis),
            # o up -d nunca rodou, e todo job seguinte via git em dia e
            # pulava. O bolo ficou na imagem velha ate alguem entrar por ssh.
            #
            # Entao aqui tambem converge: up -d sem pull explicito. O default
            # do compose (pull_policy missing) baixa so' o que nao existe
            # local -- a tag da pipeline que faltou --, sem gastar cota do
            # Hub re-checando imagem publica a cada job. Sem nada a mudar, o
            # up -d e' no-op.
            elif [[ "$d_local" == "$d_remoto" ]]; then
              if $d_run sh -c "cd $d_dir && docker compose -f $d_file up -d" >> "$LOG" 2>&1; then
                d_ok=$((d_ok + 1))
                d_msgs="$d_msgs; [$d_stack] ja em dia (${d_local:0:7}), up -d convergido"
              else
                d_msgs="$d_msgs; [$d_stack] ja em dia (${d_local:0:7}) mas up -d falhou: $(tail -3 "$LOG" | tr '\n' ' ' | tail -c 300)"
              fi
            # --ff-only e' a trava principal: NUNCA reset --hard. O .env nao
            # esta no git e ha ajuste manual legitimo no host -- um deploy que
            # descarta isso e' pior que um deploy que nao acontece. Se nao for
            # fast-forward, para e reporta pra alguem olhar.
            elif ! $d_run git -C "$d_dir" merge --ff-only -q origin/main 2>>"$LOG"; then
              d_msgs="$d_msgs; [$d_stack] nao e' fast-forward -- alguem mexeu no host, reconciliacao abortada"
            # --ignore-pull-failures: uma imagem publica barrada pelo rate
            # limit do Hub nao pode impedir o deploy da imagem NOSSA que
            # acabou de ser promovida. Se o que falhou nao existe local, o
            # up -d abaixo e' que falha -- e reporta.
            elif ! $d_run sh -c "cd $d_dir && docker compose -f $d_file pull -q --ignore-pull-failures" >> "$LOG" 2>&1; then
              d_msgs="$d_msgs; [$d_stack] pull das imagens falhou"
            # up -d GLOBAL, nao por servico: o compose respeita depends_on
            # assim (wallet depende de ccxt e redis). Subir servico isolado
            # ignora essa ordem.
            elif ! $d_run sh -c "cd $d_dir && docker compose -f $d_file up -d" >> "$LOG" 2>&1; then
              d_msgs="$d_msgs; [$d_stack] up -d falhou: $(tail -3 "$LOG" | tr '\n' ' ' | tail -c 300)"
            else
              d_ok=$((d_ok + 1))
              d_msgs="$d_msgs; [$d_stack] ${d_local:0:7} -> ${d_remoto:0:7} aplicado"
            fi
          fi
        done < <(printf '%s' "$STACKS_JSON" | jq -c '.[]')

        d_msgs="${d_msgs#; }"
        if [[ "$d_tried" -eq 0 ]]; then
          jmsg="nenhuma stack clonada neste host"
        elif [[ "$d_ok" -eq "$d_tried" ]]; then
          jstatus="ok"; jmsg="$d_msgs"
        else
          jmsg="$d_msgs"
        fi
        ;;
      repo-heads)
        # Le o HEAD remoto de cada repo. Sem token e sem API de propósito:
        # ls-remote fala direto com o git por SSH, nao tem rate limit, e o
        # worker ja tem a chave. Pela API do GitHub sem token seriam 60
        # req/h por IP -- 6 repos a cada 5min dao 72/h e estouram.
        #
        # So submodulo entra: um diretorio comum dentro do dev (ccxt) teria
        # como "HEAD" o sha do proprio dev, e mudaria a cada commit da
        # stack inteira -- buildaria sem nada dele ter mudado.
        #
        # Cada token chega como "<stack>/<repo>" (nao so' <repo>): e' o que
        # diz em qual /var/rcaldas/<stack> procurar, e tambem e' a CHAVE que
        # volta no JSON -- o servidor casa por essa mesma chave (ver
        # ingestRepoHeads em lib/polling.ts), entao nunca remova a stack do
        # token, so' use-a pra achar o diretorio.
        rh_repos=$(printf '%s' "$job" | sed -n 's/.*"repos":"\([^"]*\)".*/\1/p')
        rh_git="git -c safe.directory=*"
        # Operacao de REDE vai pelo usuario rcaldas, nao pelo root: e' ele
        # que tem a chave do GitHub e o insteadOf que troca https por ssh.
        # Como root nao tem chave nenhuma, repo privado pedia usuario e
        # morria em silencio (o repo sumia do mapa e o servico nunca
        # buildava). Passou despercebido porque so' o car e' privado -- os
        # outros quatro sao publicos e a leitura anonima por https
        # funcionava mesmo sem chave.
        #
        # Mesmo runuser que o job de deploy ja usa. Nao da pra resolver
        # so' com insteadOf global: sem chave no root ela transformaria os
        # quatro que hoje funcionam em Permission denied.
        rh_run="/usr/sbin/runuser -u rcaldas -- env HOME=/var/rcaldas"
        rh_tmp="/tmp/rcaldas-repo-heads.$$"
        log "job $jid: lendo HEAD remoto de $rh_repos"
        if [[ -z "$rh_repos" ]]; then
          jmsg="job sem lista de repos"
        else
          : > "$rh_tmp"
          for rh_r in $(printf '%s' "$rh_repos" | tr ',' ' '); do
            rh_stack="${rh_r%%/*}"
            rh_repo="${rh_r#*/}"
            rh_dir=$(printf '%s' "$STACKS_JSON" | jq -r --arg s "$rh_stack" '.[] | select(.name==$s) | .dir' 2>/dev/null)
            [[ -n "$rh_dir" && -e "$rh_dir/$rh_repo/.git" ]] || continue
            rh_sha=$($rh_run $rh_git -C "$rh_dir/$rh_repo" ls-remote origin HEAD 2>/dev/null | awk '{print $1}' | head -1 || echo "")
            # Chave no JSON de saida e' o token INTEIRO ("stack/repo"), nao
            # so' rh_repo -- ver comentario acima.
            [[ -n "$rh_sha" ]] && printf '%s %s\n' "$rh_r" "$rh_sha" >> "$rh_tmp"
          done
          # Montado por jq a partir de linhas "repo sha": concatenar JSON no
          # shell e' o que ja quebrou este arquivo antes.
          rh_out=$(jq -Rsc 'split("\n") | map(select(. != "")) | map(split(" ")) | map({(.[0]): .[1]}) | add // {}' < "$rh_tmp" 2>/dev/null || echo "")
          rm -f "$rh_tmp"
          if [[ -n "$rh_out" ]]; then
            jstatus="ok"; jmsg="HEADs lidos"
            info_result=",{\"id\":\"repo-heads\",\"type\":\"repo-heads\",\"status\":\"ok\",\"message\":\"$(json_escape "$rh_out")\"}"
          else
            jmsg="falha ao ler HEAD dos repos"
          fi
        fi
        ;;
      image-check)
        # Verificacao de imagem publica nova SEM baixar nada: compara o digest
        # remoto com o do container rodando (ver served-scripts/atualiza-
        # imagens.sh --json). `refs` = imagens BASE dos nossos builds, so' nos
        # workers -- e' de onde sai o "este app precisa de rebuild".
        ic_refs=$(printf '%s' "$job" | sed -n 's/.*"refs":"\([^"]*\)".*/\1/p')
        log "job $jid: verificando imagens publicas${ic_refs:+ e bases ($ic_refs)}"
        ic_out=$(curl -fsSL -m 30 "$APP_URL/atualiza-imagens" 2>/dev/null | timeout 600 bash -s -- --json ${ic_refs:+--bases "$ic_refs"} 2>>"$LOG" || echo "")
        if [[ -n "$ic_out" ]] && printf '%s' "$ic_out" | jq -e .images >/dev/null 2>&1; then
          jstatus="ok"; jmsg="$(printf '%s' "$ic_out" | jq -r '"\(.images|length) imagens, \([.images[]|select(.status=="atualizar")]|length) com atualizacao"')"
          info_result=",{\"id\":\"image-check\",\"type\":\"image-check\",\"status\":\"ok\",\"message\":\"$(json_escape "$ic_out")\"}"
        else
          jmsg="falha na verificacao de imagens"
        fi
        ;;
      image-apply)
        # Atualizacao pedida pela tela do Monitor: o mesmo atualiza-imagens,
        # em modo de aplicacao sem perguntar. `projects` vazio = todos.
        ia_proj=$(printf '%s' "$job" | sed -n 's/.*"projects":"\([^"]*\)".*/\1/p')
        ia_args=(--aplicar --sim)
        for ia_p in ${ia_proj//,/ }; do ia_args+=(--projeto "$ia_p"); done
        log "job $jid: aplicando atualizacao de imagens ${ia_proj:-(todos os projetos)}"
        ia_tmp=$(mktemp)
        if curl -fsSL -m 30 "$APP_URL/atualiza-imagens" 2>/dev/null | timeout 1800 bash -s -- "${ia_args[@]}" > "$ia_tmp" 2>&1; then
          jstatus="ok"
        fi
        cat "$ia_tmp" >> "$LOG"
        # So' o resumo vai no result (500 chars); o detalhe fica no log.
        jmsg="$(sed -n '/^Resumo/,$p' "$ia_tmp" | sed 's/\x1b\[[0-9;]*m//g' | tail -n +2 | sed 's/^ *//' | paste -sd ';' | cut -c1-480)"
        [[ -n "$jmsg" ]] || jmsg="$(tail -3 "$ia_tmp" | tr '\n' ' ' | cut -c1-480)"
        rm -f "$ia_tmp"
        # Depois de aplicar, verifica de novo: e' o que fecha o incidente.
        ic_out=$(curl -fsSL -m 30 "$APP_URL/atualiza-imagens" 2>/dev/null | timeout 600 bash -s -- --json 2>>"$LOG" || echo "")
        if printf '%s' "$ic_out" | jq -e .images >/dev/null 2>&1; then
          info_result=",{\"id\":\"image-check\",\"type\":\"image-check\",\"status\":\"ok\",\"message\":\"$(json_escape "$ic_out")\"}"
        fi
        ;;
      build)
        # Parametros vem planos no job (repo, imageBase, ref) -- lidos com o
        # mesmo sed do id/type, porque o recorte do lado de la e
        # grep -o '{[^}]*}' e nao aguenta objeto aninhado.
        b_repo=$(printf '%s' "$job" | sed -n 's/.*"repo":"\([^"]*\)".*/\1/p')
        b_image=$(printf '%s' "$job" | sed -n 's/.*"imageBase":"\([^"]*\)".*/\1/p')
        b_ref=$(printf '%s' "$job" | sed -n 's/.*"ref":"\([^"]*\)".*/\1/p')
        b_ref="${b_ref:-main}"
        # root/stack vem do job (o servidor ja sabe de qual stack e'); o
        # default aqui so' protege um job velho (de antes desta mudanca)
        # que ainda estivesse na fila sem esses dois campos.
        b_root=$(printf '%s' "$job" | sed -n 's/.*"root":"\([^"]*\)".*/\1/p')
        b_root="${b_root:-/var/rcaldas/rcaldas}"
        b_stack=$(printf '%s' "$job" | sed -n 's/.*"stack":"\([^"]*\)".*/\1/p')
        b_stack="${b_stack:-rcaldas}"
        # Sufixo de tag so' no REBUILD do mesmo commit (base nova sem codigo
        # novo): sem ele a imagem nova sairia com a tag da anterior e a
        # promocao recusaria ("producao ja esta nesta tag"). So' [a-z0-9.-].
        b_suffix=$(printf '%s' "$job" | sed -n 's/.*"tagSuffix":"\([^"]*\)".*/\1/p' | tr -cd 'a-z0-9.-')
        b_git="git -c safe.directory=*"
        # Mesmo motivo do repo-heads: o fetch e' rede e precisa da chave do
        # rcaldas. Sem isto o car ate seria detectado, mas morreria aqui.
        b_run="/usr/sbin/runuser -u rcaldas -- env HOME=/var/rcaldas"
        log "job $jid: build de $b_repo ($b_ref)"
        if [[ -z "$b_repo" || -z "$b_image" ]]; then
          jmsg="job de build sem repo/imageBase"
        elif [[ ! -d "$b_root/$b_repo" ]]; then
          jmsg="diretorio $b_repo nao existe em $b_root"
        else
          # Submodulo tem .git proprio (arquivo, apontando pro modules/ do
          # pai); diretorio comum nao tem. Isso decide de qual repo sai a
          # worktree e qual e' o contexto do build.
          if [[ -e "$b_root/$b_repo/.git" ]]; then
            b_src="$b_root/$b_repo"; b_ctx_sub=""
          else
            b_src="$b_root"; b_ctx_sub="/$b_repo"
          fi
          # Nome leva a stack -- sem isso, duas stacks com repo homonimo
          # disputariam a MESMA worktree (um apagaria a arvore do outro no
          # meio do docker build). Nao e' o caso hoje, mas e' barato evitar.
          b_wt="/var/rcaldas/build/${b_stack}-${b_repo}"
          # O agente roda como ROOT, e a credencial do registry foi feita
          # com docker login pelo usuario rcaldas -- ela vive em
          # /var/rcaldas/.docker, nao em /root/.docker. Sem apontar o
          # DOCKER_CONFIG, o build passa e o PUSH falha com "no basic auth
          # credentials", que nao diz nada sobre a causa.
          #
          # Reusar a credencial existente em vez de pedir um docker login
          # como root em cada worker: um segredo a menos pra manter em
          # sincronia, e host novo vira worker sem passo manual.
          if [[ -f /var/rcaldas/.docker/config.json ]]; then
            export DOCKER_CONFIG=/var/rcaldas/.docker
          fi
          b_sha=$($b_run $b_git -C "$b_src" fetch -q origin "$b_ref" 2>/dev/null && $b_git -C "$b_src" rev-parse FETCH_HEAD 2>/dev/null || echo "")
          if [[ -z "$b_sha" ]]; then
            jmsg="nao consegui resolver $b_ref em $b_repo"
          else
            b_tag="${b_sha:0:7}${b_suffix}"
            # Emitido AQUI, antes de buildar, e nao so' no sucesso: o
            # servidor precisa do sha mesmo quando falha. Sem isso o build
            # falho ia pro banco sem sha, o lastAttemptedSha (que filtra por
            # sha existente) o ignorava, e o polling reenfileirava o MESMO
            # commit a cada 5 minutos pra sempre -- a trava anti-loop
            # contornada justo no caso que ela devia cobrir. Aconteceu: 4
            # builds do web sem sha e o mesmo commit enfileirado 3x.
            #
            # O status daqui nao decide nada; quem diz se deu certo e' o
            # result do JOB. Este canal so' carrega os detalhes.
            info_result=",{\"id\":\"build\",\"type\":\"build\",\"status\":\"ok\",\"message\":\"$(json_escape "$jid $b_sha $b_tag $b_image:$b_tag")\"}"
            # Worktree em vez de buildar no checkout: docker build usa o
            # diretorio como CONTEXTO e arrastaria arquivo nao commitado pra
            # dentro da imagem. Build "do commit X" tem que sair de arvore
            # limpa. --force porque uma worktree orfa de um build anterior
            # interrompido nao pode travar todos os proximos.
            rm -rf "$b_wt" 2>/dev/null || true
            mkdir -p /var/rcaldas/build
            $b_git -C "$b_src" worktree prune 2>/dev/null || true
            if ! $b_git -C "$b_src" worktree add --force --detach "$b_wt" "$b_sha" >> "$LOG" 2>&1; then
              jmsg="falha ao criar worktree de $b_sha"
            # --pull: sem ele o worker reaproveita para sempre a imagem BASE
            # que tem em cache (FROM nginx:alpine, FROM node:24-alpine) -- o
            # site foi pra producao com nginx 1.31.4 quando ja havia correcao
            # de seguranca publicada. Com ele, todo build novo sai com a base
            # atual daquela tag; o cache das camadas de cima segue valendo se
            # a base nao mudou.
            #
            # --pull e' TENTATIVA, nao requisito: ele consulta o registry da
            # base a cada build, e com o Docker Hub limitando a rede (429 em
            # HEAD anonimo) TODO build falhava -- aconteceu em 23/10, com o
            # web parado em "failed to resolve source metadata". Se a falha e'
            # so' o registry nao responder, refaz com a base em cache, como era
            # antes do --pull; a verificacao periodica de imagens avisa depois
            # que a base ficou velha.
            elif ! docker build --pull -t "$b_image:$b_tag" "$b_wt$b_ctx_sub" >> "$LOG" 2>&1 \
                 && ! { tail -60 "$LOG" | grep -qiE 'failed to resolve source metadata|toomanyrequests|429 too many|unexpected status from head' \
                        && log "job $jid: registry da imagem base nao respondeu, refazendo o build sem --pull" \
                        && docker build -t "$b_image:$b_tag" "$b_wt$b_ctx_sub" >> "$LOG" 2>&1; }; then
              # So o rabo do log vai no result: o log inteiro de um next
              # build nao cabe num campo de JSON do heartbeat, e ja esta no
              # Loki de qualquer forma.
              jmsg="build falhou: $(tail -3 "$LOG" | tr '\n' ' ' | tail -c 300)"
            # Push com uma segunda tentativa: docker push e' idempotente
            # (reenvia so' o que faltou) e a falha aqui costuma ser rede,
            # nao imagem. Isso importa porque falha QUEIMA o sha --
            # lastAttemptedSha impede o polling de reconstruir, entao um
            # timeout de upload deixaria o commit sem imagem ate alguem
            # clicar. Ja aconteceu: push do web pelo tp, "net/http: timeout
            # awaiting response headers", em internet residencial.
            # 60s entre as tentativas, nao 5: no uplink residencial o
            # travamento (upload de blob parado ate o HAProxy cortar) dura
            # minutos, e 5s depois a segunda tentativa caia no mesmo buraco.
            elif ! { docker push "$b_image:$b_tag" >> "$LOG" 2>&1 ||                      { sleep 60; docker push "$b_image:$b_tag" >> "$LOG" 2>&1; }; }; then
              jmsg="push falhou 2x: $(tail -3 "$LOG" | tr '\n' ' ' | tail -c 300)"
            else
              jstatus="ok"; jmsg="$b_image:$b_tag"
              # Digest de cada imagem BASE (FROM) com que este build saiu --
              # e' contra isso que a verificacao periodica compara o digest
              # remoto pra dizer "este app tem base nova, precisa rebuild".
              # Pula estagio interno (FROM builder), scratch e ref com ARG.
              #
              # O digest vem do REGISTRY, nao de `docker image inspect`: com
              # BuildKit o --pull resolve a base no cache proprio dele e NAO
              # cria a imagem local (no bag, depois do build, nginx:alpine
              # "nao existe"). O digest remoto agora e' o que o --pull acabou
              # de usar -- a janela pra base ser republicada no meio e' o
              # tempo do build.
              b_df="$b_wt$b_ctx_sub/Dockerfile"
              b_bases=$(awk 'toupper($1)=="FROM"{i=2; while($i ~ /^--/) i++; ref=$i; alias=""; if (toupper($(i+1))=="AS") alias=tolower($(i+2)); if (!(tolower(ref) in seen) && ref!="scratch" && ref !~ /\$/) print ref; if (alias!="") seen[alias]=1}' "$b_df" 2>/dev/null | sort -u \
                | while read -r b_ref; do
                    b_d=$(timeout 30 docker buildx imagetools inspect "$b_ref" --format '{{json .Manifest}}' 2>/dev/null | jq -r '.digest // empty' 2>/dev/null)
                    [[ -n "$b_d" ]] && printf '%s\t%s\n' "$b_ref" "$b_d"
                  done | jq -Rsc --arg j "$jid" '{jobId: $j, bases: (split("\n") | map(select(length>0) | split("\t") | {(.[0]): .[1]}) | add // {})}' 2>/dev/null || echo "")
              [[ -n "$b_bases" ]] && info_result="$info_result,{\"id\":\"build-bases\",\"type\":\"build-bases\",\"status\":\"ok\",\"message\":\"$(json_escape "$b_bases")\"}"
            fi
            $b_git -C "$b_src" worktree remove --force "$b_wt" >> "$LOG" 2>&1 || rm -rf "$b_wt" 2>/dev/null || true
          fi
        fi
        ;;
    esac

    [[ -n "$job_results" ]] && job_results="$job_results,"
    job_results="$job_results{\"id\":\"$jid\",\"type\":\"job\",\"status\":\"$jstatus\",\"message\":\"$(json_escape "$jmsg")\"}$info_result"
  done < <(printf '%s' "$jobs" | grep -o '{[^}]*}')

  if [[ -n "$job_results" ]]; then
    if [[ -s "$PENDING_RESULTS_FILE" ]]; then
      # Ja ha lote na fila: junta em vez de sobrescrever.
      existente=$(sed 's/^\[//; s/\]$//' "$PENDING_RESULTS_FILE")
      [[ -n "$existente" ]] && job_results="$existente,$job_results"
    fi
    printf '[%s]' "$job_results" > "$PENDING_RESULTS_FILE"
  fi
fi

# Ajusta o proprio timer quando o servidor pede outro intervalo. Host com
# atribuicao de ci/cd (worker, deployer, proxy, router) roda na metade do
# tempo pra pipeline andar antes; o resto da frota fica em 60s pra nao somar
# trafego a toa. Converge sozinho -- marcar um host como worker no Monitor
# muda o intervalo dele na proxima batida, sem reinstalar nada.
#
# No fim da rodada de proposito: reiniciar o timer no meio do processamento
# de job nao derruba o servico (unidades distintas), mas nao ha motivo pra
# arriscar. Host em cron nao tem TIMER_FILE e simplesmente ignora.
hb_int=$(printf '%s' "$response" | sed -n 's/.*"nextIntervalSec":\([0-9]*\).*/\1/p')
if [[ "$hb_int" =~ ^[0-9]+$ && -f "$TIMER_FILE" ]]; then
  cur_int=$(sed -n 's/^OnUnitActiveSec=\([0-9]*\)$/\1/p' "$TIMER_FILE" | head -1)
  if [[ -n "$cur_int" && "$cur_int" != "$hb_int" ]]; then
    log "intervalo do heartbeat: ${cur_int}s -> ${hb_int}s"
    sed -i "s/^OnUnitActiveSec=.*/OnUnitActiveSec=$hb_int/" "$TIMER_FILE"
    systemctl daemon-reload 2>/dev/null && systemctl restart rcaldas-agent.timer 2>/dev/null \
      || log "falha ao aplicar o intervalo de $hb_int""s"
  fi
fi

# Heartbeat silencioso. A resposta era identica batida apos batida
# (hasJobs:false) e ainda arrastava a chave do runner inteira: 59 linhas/h
# por host, ~1MB acumulado so no us, tudo ruido. Registrando so o que
# ACONTECE, o host de 30s passa a gerar MENOS log do que gerava a 60s -- que
# era a condicao pra poder acelerar a pipeline sem inchar o log.
#
# O rastro de vida nao se perde: sai um resumo por hora com a contagem. E
# quem responde "o agente esta vivo?" e o lastSeen do Monitor, nao este
# arquivo.
if printf '%s' "$response" | grep -q '"hasJobs":true'; then
  log "heartbeat: havia job pendente"
else
  agora=$(date +%s)
  quiet_desde=$(cat "$QUIET_STAMP" 2>/dev/null || echo 0)
  quiet_n=$(cat "$QUIET_COUNT" 2>/dev/null || echo 0)
  [[ "$quiet_desde" =~ ^[0-9]+$ ]] || quiet_desde=0
  [[ "$quiet_n" =~ ^[0-9]+$ ]] || quiet_n=0
  quiet_n=$((quiet_n + 1))
  if (( agora - quiet_desde >= 3600 )); then
    log "heartbeat ok ($quiet_n batidas sem novidade)"
    printf '%s' "$agora" > "$QUIET_STAMP"
    printf '0' > "$QUIET_COUNT"
  else
    printf '%s' "$quiet_n" > "$QUIET_COUNT"
  fi
fi
EOF
chmod 755 "$AGENT_BIN"

# O agente escreve uma linha por minuto e nenhuma distro rotaciona esse
# arquivo sozinha -- sem isso ele cresce pra sempre em todo host.
# tee -a reabre o arquivo a cada execucao, entao rotate simples basta
# (nao precisa de copytruncate).
mkdir -p /etc/logrotate.d
cat > /etc/logrotate.d/rcaldas-agent <<'EOF'
/var/log/rcaldas-agent.log {
	weekly
	rotate 4
	missingok
	notifempty
	compress
	delaycompress
}
EOF

if command -v systemctl >/dev/null 2>&1; then
  cat > /etc/systemd/system/rcaldas-agent.service <<EOF
[Unit]
Description=RCaldas monitor agent heartbeat

[Service]
Type=oneshot
# Sem isso, systemd mata o cgroup do servico inteiro quando o oneshot
# termina -- inclusive o ssh -fNR que ja fez fork pra background, que so
# escapa do PROCESSO pai, nao do cgroup. O tunel abria e morria segundos
# depois, toda vez, silenciosamente (sem nenhum erro nos logs).
KillMode=process
ExecStart=$AGENT_BIN
EOF
  # Preserva o ritmo que o host ja segue. Sem isto, toda atualizacao de
  # agente jogaria um host de ci/cd de volta pros 60s ate a batida seguinte
  # corrigir -- blip curto e auto-sanado, mas que apareceria no log a cada
  # update e faria parecer que a marcacao no Monitor tinha se perdido.
  # O fallback com 'echo' NAO e' zelo: num host NOVO o .timer ainda nao existe, o
  # sed sai diferente de zero, o pipefail propaga isso pro
  # pipeline, e o set -e mata o instalador AQUI -- depois de gravar o
  # .service e antes de gravar o .timer. O agente fica instalado e nunca
  # roda, sem timer e sem log, e o host aparece eternamente offline no
  # Monitor. Foi exatamente o que aconteceu com o m2.
  #
  # Hosts que ja tinham o .timer nao viam o problema (o sed achava o
  # arquivo e devolvia zero), entao a frota inteira mascarava o bug: so'
  # quebrava em host novo, que e' justamente quando ninguem esta olhando.
  hb_atual=$(sed -n 's/^OnUnitActiveSec=\([0-9]*\)$/\1/p' /etc/systemd/system/rcaldas-agent.timer 2>/dev/null | head -1 || echo "")
  [[ -n "$hb_atual" ]] || hb_atual=@@HEARTBEAT_INTERVAL_SEC@@
  cat > /etc/systemd/system/rcaldas-agent.timer <<EOF
[Unit]
Description=Run RCaldas monitor agent

[Timer]
OnBootSec=30
# Valor inicial. O agente reescreve esta linha sozinho quando o servidor
# pede outro ritmo (host com atribuicao de ci/cd roda na metade do tempo),
# entao nao adianta editar aqui a mao -- muda a marcacao no Monitor.
#
# AccuracySec mantido folgado de proposito: o desvio que ele permite
# dessincroniza os hosts naturalmente, evitando que a frota inteira bata
# no mesmo segundo -- o que importa mais agora que parte dela bate no dobro
# da frequencia.
OnUnitActiveSec=$hb_atual
AccuracySec=10
Unit=rcaldas-agent.service

[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
  systemctl enable --now rcaldas-agent.timer
  systemctl start rcaldas-agent.service || true
  echo "Instalado com systemd timer: rcaldas-agent.timer"
else
  echo "* * * * * root $AGENT_BIN >/dev/null 2>&1" > "$CRON_FILE"
  chmod 644 "$CRON_FILE"
  "$AGENT_BIN" || true
  echo "Instalado com cron: $CRON_FILE"
fi
