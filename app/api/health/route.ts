import { NextResponse } from 'next/server';
import clientPromise from '@/lib/mongodb';
import redis from '@/lib/redis';

// Contrato fixo: /var/rcaldas/rcaldas/HEALTH.md. Quem lê é a sondagem do
// Monitor (lib/probes.ts) e, depois, o balanceador da Cloudflare -- os dois
// só olham o status HTTP e este corpo. Não acrescente campo: é público e sem
// login, e versão/host/erro ajudariam quem está mapeando a infra. O detalhe
// de cada falha vai pro console.error, que chega no Loki.

export const dynamic = 'force-dynamic';
export const runtime = 'nodejs';

type Health = { status: 'ok' | 'degraded' | 'down'; falhou?: ('mongo' | 'redis')[] };

const MONGO_TIMEOUT_MS = 2_000;
const REDIS_TIMEOUT_MS = 1_000;
const MEMO_MS = 5_000;

// Rejeita depois de `ms`. O timer é cancelado quando a corrida acaba, pra
// não segurar um timeout pendurado por chamada.
function withTimeout<T>(p: Promise<T>, ms: number, nome: string): Promise<T> {
  let timer: ReturnType<typeof setTimeout>;
  const limite = new Promise<never>((_, reject) => {
    timer = setTimeout(() => reject(new Error(`${nome}: sem resposta em ${ms}ms`)), ms);
  });
  return Promise.race([p, limite]).finally(() => clearTimeout(timer));
}

// Mongo é essencial: sem primário o app não grava. O `await clientPromise`
// entra no mesmo timeout -- a seleção de servidor do driver espera 30s por
// padrão, e o Monitor e a Cloudflare desistem bem antes.
async function mongoOk(): Promise<boolean> {
  try {
    await withTimeout(
      (async () => {
        const client = await clientPromise;
        await client.db().command({ ping: 1 }, { readPreference: 'primary' });
      })(),
      MONGO_TIMEOUT_MS,
      'mongo',
    );
    return true;
  } catch (error) {
    console.error('health: mongo falhou:', error instanceof Error ? error.message : error);
    return false;
  }
}

// Redis só degrada: a fila de email e o rate limit podem esperar. O ioredis
// enfileira comandos enquanto reconecta em vez de falhar, por isso o timeout
// é o que transforma "Redis fora" em resposta.
async function redisOk(): Promise<boolean> {
  try {
    await withTimeout(redis.ping(), REDIS_TIMEOUT_MS, 'redis');
    return true;
  } catch (error) {
    console.error('health: redis falhou:', error instanceof Error ? error.message : error);
    return false;
  }
}

async function check(): Promise<Health> {
  const [mongo, redisUp] = await Promise.all([mongoOk(), redisOk()]);
  const falhou: Health['falhou'] = [];
  if (!mongo) falhou.push('mongo');
  if (!redisUp) falhou.push('redis');
  if (!mongo) return { status: 'down', falhou };
  if (falhou.length) return { status: 'degraded', falhou };
  return { status: 'ok' };
}

// Memoizado por 5s guardando a PROMISE (não o resultado): pedidos que chegam
// juntos dividem a mesma checagem. Monitor + checagens da Cloudflare de
// várias regiões não podem virar carga no Mongo.
let memo: { at: number; result: Promise<Health> } | null = null;

function cachedCheck(): Promise<Health> {
  const now = Date.now();
  if (!memo || now - memo.at >= MEMO_MS) {
    memo = { at: now, result: check() };
  }
  return memo.result;
}

const HEADERS = { 'Cache-Control': 'no-store', 'Content-Type': 'application/json' };

export async function GET() {
  const health = await cachedCheck();
  return NextResponse.json(health, { status: health.status === 'down' ? 503 : 200, headers: HEADERS });
}

export async function HEAD() {
  const health = await cachedCheck();
  return new Response(null, { status: health.status === 'down' ? 503 : 200, headers: HEADERS });
}
