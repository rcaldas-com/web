#!/usr/bin/env bash
# Dump do Mongo de producao. Chamado pelo rsnapshot como backup_script:
# ele prepara um cwd temporario, roda isto, e versiona o que for escrito
# aqui com hardlink -- e' o que da' retencao por nivel igual a dos hosts.
#
# Caminho principal: UM dump do servidor inteiro, com o usuario `backup`
# (papel `backup` em admin -- so' le, nao grava nem apaga). A credencial
# fica em /var/rcaldas/mongodb/.env (MONGO_BACKUP_URI), na pasta do proprio
# servico Mongo -- e NAO no .env do rcaldas, que e' env_file de todo app
# (web, car, wallet, emailer): ali ela daria leitura de todos os bancos a
# todos os containers.
#
# Antes eram duas autenticacoes, uma por app (rcaldas e bndes, cada uma
# com o usuario do proprio app). Cada usuario so' enxerga o banco dele, e
# o mongodump nao reclama do que nao ve: boragora, crco, pattycaldas e zx
# ficaram FORA de todo backup sem nenhum erro. Medido em 01/12/2026.
#
# A estrutura de saida nao muda -- uma pasta por banco + prelude.json no
# cwd --, entao os snapshots antigos do rsnapshot seguem validos e os bancos
# novos so' aparecem como pastas a mais. Entra tambem a pasta `admin`
# (usuarios e papeis): sem ela, restaurar o servidor do zero exigiria
# recriar cada usuario a mao.
#
# Sem o .env do mongodb, cai no modo antigo (uma base por app) e avisa --
# assim publicar este script antes de criar o arquivo nao derruba backup.
# No modo antigo as bases sao INDEPENDENTES: falha numa nunca impede a
# tentativa da outra. O script sai com erro se QUALQUER uma falhar -- o
# rsnapshot so' registra o erro (backup_script returned N) e versiona o que
# foi escrito mesmo assim, entao a base que deu certo nao se perde, e a
# falha da outra vira alarme de backup em vez de passar calada.
set -uo pipefail

falhou=0

# $1 = rotulo, $2 = .env no us de onde sai o URI, $3 = 1 se a stack pode
# nao existir naquele host (ausencia do .env nao e' falha), $4 = variavel
# com o URI (padrao MONGO_URI)
dump_base() {
  local rotulo="$1" env_path="$2" opcional="$3" var="${4:-MONGO_URI}" env_txt uri

  # Credencial lida do .env do host de producao NA HORA, pela mesma chave e
  # ssh_config que o rsnapshot ja usa. Uma fonte da verdade so': trocar de
  # provedor la' passa a valer aqui sem sincronizar nada.
  env_txt=$(ssh -F /etc/rsnapshot/ssh_config us-bkp "cat $env_path" 2>/dev/null)
  if [[ -z "$env_txt" ]]; then
    if [[ "$opcional" == 1 ]] && ! ssh -F /etc/rsnapshot/ssh_config us-bkp "test -e $env_path" 2>/dev/null; then
      echo "dump-mongo: $rotulo: $env_path nao existe no us -- stack ausente, pulando" >&2
      return 0
    fi
    echo "dump-mongo: $rotulo: sem acesso a $env_path no us" >&2
    return 1
  fi

  # A URI de producao e' mongodb+srv apontando pro nome com registro SRV,
  # que NAO resolve fora do us. Reescreve pro endereco direto, que o runner
  # alcanca (conferido: us.rcaldas.com:8417 aberto do bag).
  uri=$(printf '%s' "$env_txt" | grep "^$var=" | head -1 | cut -d= -f2- | tr -d '"' \
    | sed -e 's|^mongodb+srv://|mongodb://|' -e 's|@[^/]*/[^?]*|@us.rcaldas.com:8417/|')
  if [[ -z "$uri" ]]; then
    echo "dump-mongo: $rotulo: $var ausente em $env_path" >&2
    return 1
  fi

  # Sem --gzip de proposito: dado comprimido muda inteiro a cada byte
  # alterado, o que destroi tanto o hardlink do rsnapshot quanto a
  # deduplicacao do restic. O restic ja comprime por conta propria.
  #
  # --entrypoint mongodump e' obrigatorio, nao estilo: a imagem oficial do
  # mongo tem um docker-entrypoint.sh (CMD padrao "mongod") que TROCA de
  # usuario internamente pro uid do mongodb antes de exec no comando --
  # mesmo passando --user root, mesmo o comando sendo mongodump e nao mongod.
  # Sem bypassar esse entrypoint, o mongodump roda como um uid sem permissao
  # de escrever no bind mount, e falha com "mkdir /dump/rcaldas: permission
  # denied" -- confirmado isolando cada camada (touch e mkdir manual dentro
  # do container funcionam com --user root; o MESMO mongodump, chamado via
  # CMD do entrypoint padrao, nao). --entrypoint pula o docker-entrypoint.sh
  # inteiro e chama o binario direto, como o processo root que o docker run
  # realmente criou.
  #
  # Saida do mongodump num arquivo FORA do cwd (o cwd e' versionado pelo
  # rsnapshot) e so' o fim dela vai pro log quando falha. Era --quiet ate'
  # 21/12/2026, e o --quiet engole ate' a linha "Failed: ..." do proprio
  # erro: a falha daquele dia ficou registrada so' como "mongodump falhou".
  #
  # Ate' 3 tentativas, com 60s e 180s de espera. A falha de 21/12/2026 foi
  # um soluco de rede bag->us de ~15s (o heartbeat do agente no mesmo
  # minuto levou 13s em vez de 0,5s; o mongod logou reconexoes em serie e
  # "client disconnected"), e custou o dump do dia inteiro -- o dump leva
  # ~11min e nao retoma de onde parou. Repetir na mesma pasta e' seguro: o
  # mongodump reescreve cada colecao e o prelude.json por inteiro.
  local saida tentativa espera
  saida=$(mktemp /tmp/dump-mongo.XXXXXX)
  for tentativa in 1 2 3; do
    if docker run --rm --network host --entrypoint mongodump -v "$PWD:/dump" mongo:7 \
      --uri="$uri" --out=/dump > "$saida" 2>&1; then
      [[ "$tentativa" -gt 1 ]] && echo "dump-mongo: $rotulo: ok na tentativa $tentativa" >&2
      rm -f "$saida"
      return 0
    fi
    # A URI tem a senha; o mongodump nao costuma ecoa-la, mas o filtro
    # garante que nem um erro de parse dela vaze pro log.
    echo "dump-mongo: $rotulo: mongodump falhou (tentativa $tentativa/3):" >&2
    tail -5 "$saida" | sed -E 's#(mongodb(\+srv)?://)[^@/]*@#\1***@#g' | sed 's/^/  /' >&2
    if [[ "$tentativa" -lt 3 ]]; then
      espera=$((tentativa == 1 ? 60 : 180))
      echo "dump-mongo: $rotulo: nova tentativa em ${espera}s" >&2
      sleep "$espera"
    fi
  done
  rm -f "$saida"
  return 1
}

if ssh -F /etc/rsnapshot/ssh_config us-bkp "grep -q '^MONGO_BACKUP_URI=' /var/rcaldas/mongodb/.env" 2>/dev/null; then
  dump_base servidor /var/rcaldas/mongodb/.env 0 MONGO_BACKUP_URI || falhou=1
else
  echo "dump-mongo: sem MONGO_BACKUP_URI em /var/rcaldas/mongodb/.env -- modo antigo, so' rcaldas e bndes" >&2
  dump_base rcaldas /var/rcaldas/rcaldas/.env 0 || falhou=1
  dump_base bndes /var/rcaldas/bndes/.env 1 || falhou=1
fi

exit "$falhou"
