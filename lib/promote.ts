// Promocao = escrever no git. NUNCA executar o deploy daqui.
//
// Esta e a decisao que decide se o Monitor porta pro Kubernetes ou nao. Se
// o botao rodasse `docker compose up -d`, o Monitor ficaria amarrado ao
// compose. Escrevendo a tag no repo, quem aplica e o reconciliador -- hoje
// o agente do host de deploy, amanha um controlador de cluster lendo o
// mesmo repo. Troca-se o executor, nao a UI nem o modelo. Ver CICD.md.

import clientPromise from './mongodb';
import { getRepoStates, getService, listServices, recordPromotion, stackOf } from './services';
import { enqueueDeployJobs, listDeployTargets } from './monitor';
import { getStack, imageBaseFor, serviceIdentity, splitIdentity, stackFromImage, STACKS } from './stacks';

const GITHUB_API = 'https://api.github.com';

export type PromoteResult =
  | { ok: true; commit: string; de: string; para: string }
  | { ok: false; erro: string };

export function promoteConfigurado(): boolean {
  return Boolean(process.env.GITHUB_TOKEN);
}

function escapaRegex(s: string): string {
  return s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

async function gh(path: string, init?: RequestInit) {
  const res = await fetch(`${GITHUB_API}${path}`, {
    ...init,
    headers: {
      Authorization: `Bearer ${process.env.GITHUB_TOKEN}`,
      Accept: 'application/vnd.github+json',
      'X-GitHub-Api-Version': '2022-11-28',
      ...(init?.headers || {}),
    },
    cache: 'no-store',
  });
  const body = await res.json().catch(() => ({}));
  return { res, body } as { res: Response; body: Record<string, unknown> };
}

/**
 * Troca a tag da imagem de UM servico no compose de producao e commita.
 *
 * Edita a linha, nao gera o arquivo: o compose tem volumes, redes, limites
 * e comentarios escritos a mao, e regerar perderia tudo isso. A linha
 * `image:` e alvo estavel e unico por servico.
 *
 * A validacao aqui e mais forte que um parse de YAML pra este caso
 * especifico: exige que o padrao case EXATAMENTE uma linha (zero = servico
 * inexistente ou renomeado; duas = ambiguidade que nao se resolve
 * sozinha), e depois confere que o arquivo novo difere do velho em
 * exatamente uma linha. Um parser diria "ainda e YAML valido" mesmo se a
 * substituicao tivesse acertado o servico errado.
 *
 * Fim de linha preservado de proposito: o docker-compose.prod.yml esta em
 * CRLF, e normalizar geraria um diff de centenas de linhas fantasma que
 * esconderia a mudanca de verdade.
 */
export async function promoteImage(imageBase: string, novaTag: string): Promise<PromoteResult> {
  if (!promoteConfigurado()) {
    return { ok: false, erro: 'GITHUB_TOKEN nao configurado no .env.web do servidor' };
  }

  // A stack sai do proprio imageBase (registry.rcaldas.com/<stack>/<app>)
  // -- e' o que diz em qual repo/compose esta linha image: mora. Ver
  // lib/stacks.ts sobre por que isso nunca pode ser um global so'.
  const stackNome = stackFromImage(imageBase);
  const stack = stackNome ? getStack(stackNome) : null;
  if (!stack) {
    return { ok: false, erro: `nao sei em que stack/repo promover ${imageBase} (namespace desconhecido)` };
  }
  const { repo: REPO, composeFile: COMPOSE_PATH, branch: BRANCH } = stack;

  const url = `/repos/${REPO}/contents/${encodeURIComponent(COMPOSE_PATH)}`;
  const atual = await gh(`${url}?ref=${BRANCH}`);
  if (!atual.res.ok) {
    return { ok: false, erro: `nao consegui ler ${COMPOSE_PATH}: ${atual.res.status}` };
  }

  const sha = String(atual.body.sha || '');
  const conteudo = Buffer.from(String(atual.body.content || ''), 'base64').toString('utf8');

  // split('\n') mantem o \r no fim de cada linha em arquivo CRLF -- e' o
  // que permite recolocar o terminador exatamente como estava.
  const linhas = conteudo.split('\n');
  const padrao = new RegExp(`^\\s*image:\\s*${escapaRegex(imageBase)}:`);
  const indices = linhas.map((l, i) => (padrao.test(l) ? i : -1)).filter((i) => i >= 0);

  if (indices.length === 0) {
    return { ok: false, erro: `nenhuma linha image: para ${imageBase} em ${COMPOSE_PATH}` };
  }
  if (indices.length > 1) {
    return { ok: false, erro: `${indices.length} linhas image: para ${imageBase} -- ambiguo, nao vou adivinhar` };
  }

  const i = indices[0];
  const original = linhas[i];
  const cr = original.endsWith('\r') ? '\r' : '';
  const indentacao = original.match(/^\s*/)?.[0] ?? '    ';
  const tagAtual = original.trim().split(':').pop()?.replace('\r', '') ?? '';
  if (tagAtual === novaTag) {
    return { ok: false, erro: `producao ja esta em ${novaTag}` };
  }

  linhas[i] = `${indentacao}image: ${imageBase}:${novaTag}${cr}`;
  const novoConteudo = linhas.join('\n');

  // Cinto e suspensorio: confirma que so' aquela linha mudou antes de
  // mandar. Se a contagem der diferente de 1, algo saiu do controle e e'
  // melhor nao commitar do que commitar errado.
  const diferentes = linhas.filter((l, idx) => l !== conteudo.split('\n')[idx]).length;
  if (diferentes !== 1) {
    return { ok: false, erro: `edicao alterou ${diferentes} linhas, esperava 1 -- abortado` };
  }

  const commit = await gh(url, {
    method: 'PUT',
    body: JSON.stringify({
      message: `promove ${imageBase.split('/').pop()}:${novaTag}\n\nPromovido pelo Monitor. O container so muda quando o reconciliador\naplicar este commit -- promover e escrever no git.`,
      content: Buffer.from(novoConteudo, 'utf8').toString('base64'),
      sha,
      branch: BRANCH,
    }),
  });

  if (!commit.res.ok) {
    const msg = (commit.body as { message?: string }).message || String(commit.res.status);
    return { ok: false, erro: `falha ao commitar: ${msg}` };
  }

  const novoSha = ((commit.body.commit as { sha?: string }) || {}).sha || '';

  // Commit feito: pede a reconciliacao. O deploy nao acontece aqui -- o
  // agente do host de producao e' quem aplica, e o que ele aplica e' o
  // commit, nao um parametro que passamos. Se esta chamada falhar, o
  // proximo ciclo de inventario ainda detecta o host atrasado.
  try {
    const alvos = await enqueueDeployJobs();
    if (alvos.length) console.log(`reconciliacao pedida a: ${alvos.join(', ')}`);
  } catch (error) {
    console.error('nao consegui pedir reconciliacao:', error);
  }

  // Registra o PEDIDO. Fica aqui, e nao nos chamadores, porque sao tres
  // caminhos que promovem (botao, auto-promocao ao terminar build, e ligar
  // a caixa de auto-promover) -- se cada um tivesse que lembrar, um deles
  // esqueceria e a tela ficaria muda justo naquele.
  //
  // O nome do servico sai do imageBase porque e' dele que a linha do
  // compose foi encontrada: os dois sao sempre o mesmo servico, entao nao
  // ha como divergirem. Mas a CHAVE do registro inclui a stack (ver
  // serviceIdentity) -- sem isso, promover "bolo" gravaria o selo num doc
  // "bolo" que nao existe (o real e' "bndes/bolo"), e a tela continuaria
  // oferecendo "promover" num build que ja foi.
  const servico = serviceIdentity(stackNome!, imageBase.split('/').pop() || '');
  if (servico) {
    try {
      await recordPromotion(servico, novaTag);
    } catch (error) {
      // A promocao em si ja deu certo -- falhar aqui so' custa o aviso na
      // tela, nunca o deploy. Nao pode virar erro do fluxo.
      console.error(`nao consegui registrar a promocao de ${servico}:`, error);
    }
  }

  return { ok: true, commit: novoSha.slice(0, 7), de: tagAtual, para: novaTag };
}

/**
 * Promove sozinho, se o servico estiver marcado pra isso.
 *
 * Chamado quando um build TERMINA BEM. O default e' desmarcado em todo
 * servico: subir pra producao sem clique tem que ser escolha explicita por
 * servico, nunca o comportamento padrao.
 *
 * Falha aqui nunca derruba o heartbeat que trouxe o resultado do build --
 * o build deu certo e a imagem esta publicada de qualquer forma.
 */
export async function maybeAutoPromote(service: string, tag: string): Promise<void> {
  try {
    const svc = await getService(service);
    if (!svc?.autoPromote) return;
    const r = await promoteImage(imageBaseFor(stackOf(svc), splitIdentity(service).service), tag);
    if (r.ok) {
      console.log(`auto-promovido ${service}: ${r.de} -> ${r.para} (commit ${r.commit})`);
    } else {
      console.error(`auto-promocao de ${service}:${tag} falhou: ${r.erro}`);
    }
  } catch (error) {
    console.error('auto-promocao falhou:', error);
  }
}

/**
 * Fase 5 do CICD.md: producao converge pro git, tenha o git mudado por quem
 * for.
 *
 * Ate aqui o deploy so' era enfileirado pelo promoteImage. Qualquer outra
 * escrita no compose -- bot de dependencia, edicao a mao, outro chat --
 * ficava no git sem chegar em producao, e so' era aplicada por acidente,
 * de carona no proximo deploy que alguma promocao nao relacionada
 * disparasse. Num modelo em que o git e' a fonte da verdade, isso e' um
 * buraco: o repo dizia uma coisa e a maquina rodava outra, sem ninguem
 * avisar.
 *
 * Compara o que o compose do git manda subir com o que o host reporta ter
 * declarado (observed.declaredImage, do inventario). Divergiu -> deploy.
 *
 * Sem estado proprio de proposito: a propria comparacao e' a memoria. E
 * enqueueDeployJobs faz upsert por {host, type, pending}, entao chamar de
 * novo enquanto um deploy espera nao empilha nada -- e ele ja pede o
 * inventario junto, que e' o que fecha o ciclo e faz a divergencia sumir.
 *
 * UM job 'deploy' por host cobre TODAS as stacks (o agente reconcilia
 * cada /var/rcaldas/<stack> que existir nele -- ver install.sh) -- por
 * isso esta funcao so' precisa decidir SE pede, checando cada stack, e
 * enqueueDeployJobs() uma vez so' resolve as duas de uma vez.
 */
async function checarDerivaDaStack(stack: (typeof STACKS)[number]): Promise<string | null> {
  const atual = await gh(`/repos/${stack.repo}/contents/${encodeURIComponent(stack.composeFile)}?ref=${stack.branch}`);
  if (!atual.res.ok) return null;

  // HEAD do repo, nao do arquivo: e' contra ele que o host se compara.
  const ref = await gh(`/repos/${stack.repo}/commits/${stack.branch}`);
  const shaRemoto = ref.res.ok ? String(ref.body.sha || '') : '';

  const conteudo = Buffer.from(String(atual.body.content || ''), 'base64').toString('utf8');
  // servico -> tag que o git manda subir. O nome sai do proprio caminho da
  // imagem, que e' como o resto do sistema ja identifica servico.
  const noGit = new Map<string, string>();
  for (const linha of conteudo.split('\n')) {
    const m = linha.match(/^\s*image:\s*(\S+?):(\S+?)\s*$/);
    if (!m) continue;
    const nome = m[1].split('/').pop();
    if (nome) noGit.set(nome, m[2]);
  }
  if (!noGit.size) return null;

  // Antes disto a comparacao era so' de TAG de imagem, e isso deixava
  // passar tudo que nao fosse promocao: mudar `user:`, porta, volume,
  // variavel ou acrescentar servico nao mexe em tag nenhuma. Aconteceu de
  // verdade -- o commit que fez o web rodar com outro uid ficou parado no
  // git, e eu tinha afirmado que producao convergia "tenha o git mudado
  // por quem for". So' convergia pra metade dos casos.
  //
  // O commit e' o sinal certo: se o host esta noutro commit, ele esta
  // desatualizado, seja qual for a linha que mudou.
  const estados = shaRemoto ? (await getRepoStates()).filter((e) => e.stack === stack.name) : [];
  const alvosDeploy = await listDeployTargets();
  const atrasados = alvosDeploy.filter((h) => {
    const st = estados.find((e) => e.host === h);
    // Sem head reportado (agente velho ou stack ainda nao clonada nesse
    // host) nao da pra afirmar atraso -- e chutar aqui viraria deploy em
    // loop ou pediria reconciliacao de uma stack que o host nem tem.
    return st?.head && st.head !== shaRemoto;
  });
  if (atrasados.length) {
    return `[${stack.name}] deriva de commit: ${atrasados.join(', ')} em ${estados.find((e) => atrasados.includes(e.host))?.head?.slice(0, 7)}, repo em ${shaRemoto.slice(0, 7)}`;
  }

  // So' os servicos DESTA stack -- o nome bruto (sem prefixo) e' o que bate
  // com a chave que noGit usa, extraida do mesmo compose.
  const servicos = (await listServices()).filter((s) => stackOf(s) === stack.name);
  const divergentes = servicos.filter((s) => {
    const declarada = s.observed?.declaredImage?.split(':').pop();
    // Sem inventario ainda, nao da pra afirmar divergencia -- e chutar
    // aqui viraria deploy em loop no primeiro servico nunca visto.
    if (!declarada) return false;
    const esperada = noGit.get(splitIdentity(s.name).service);
    return Boolean(esperada) && esperada !== declarada;
  });
  if (!divergentes.length) {
    // Terceiro caso: git e compose do host batem, mas o CONTAINER roda
    // outra imagem -- o merge entrou e o up -d nao (pull que morreu no rate
    // limit do Docker Hub, 17/12, bolo). As duas checagens acima nao veem
    // isso: o host ja esta no commit e declara a tag certa. So' o banner
    // "falta um up -d" via, e ninguem pedia o deploy.
    //
    // Com trava de tempo, ao contrario das outras: se o up -d falha de
    // verdade (imagem que nao existe no registry), a deriva continua e
    // isto pediria deploy a cada janela de 150s pra sempre. Uma tentativa
    // a cada 15min basta pra convergir sozinho sem martelar o host.
    const rodandoOutra = servicos.filter((s) => s.drift);
    if (!rodandoOutra.length) return null;
    const client = await clientPromise;
    const recente = await client
      .db()
      .collection('monitor_agent_jobs')
      .findOne({ type: 'deploy', createdAt: { $gte: new Date(Date.now() - 15 * 60 * 1000) } });
    if (recente) return null;
    return `[${stack.name}] container fora do compose: ${rodandoOutra.map((s) => `${s.name} roda ${s.observed?.runningImage?.split(':').pop()}, declara ${s.observed?.declaredImage?.split(':').pop()}`).join(', ')}`;
  }

  return `[${stack.name}] deriva do compose:${divergentes.map((s) => `${s.name} ${s.observed?.declaredImage?.split(':').pop()}->${noGit.get(splitIdentity(s.name).service)}`).join(', ')}`;
}

export async function reconcileComposeDrift(): Promise<void> {
  if (!promoteConfigurado()) return;
  try {
    const motivos = (await Promise.all(STACKS.map(checarDerivaDaStack))).filter((m): m is string => Boolean(m));
    if (!motivos.length) return;

    const alvos = await enqueueDeployJobs();
    console.log(`${motivos.join(' | ')} | reconciliacao pedida a: ${alvos.join(', ')}`);
  } catch (error) {
    // Nunca pode derrubar o heartbeat que chamou.
    console.error('checagem de deriva do compose falhou:', error);
  }
}
