import 'server-only';
import { cookies } from 'next/headers';

// Dados do usuário no app car na exclusão de conta. Quem apaga é o car
// (POST /api/internal/user-data/{preview,purge}, pela rede interna do Docker),
// com a chave de S3 dele: o web não tem credencial de S3 nem conhece o
// formato dos dados do car. Até 12/2026 o web apagava as coleções do car
// direto no Mongo e deixava as fotos da lista de compra no bucket.
//
// Autorização no car: INTERNAL_TICK_SECRET + o token de sessão REAL (cookie
// `userId`) do admin que está excluindo, como no wallet (lib/wallet-internal.ts).
// O car não tem basePath, nem em dev.
const CAR_INTERNAL_URL = process.env.CAR_INTERNAL_URL || 'http://car:3000';

export type OrphanCar = { id: string; label: string; url: string; repairs: number; files: number };

export type CarUserPreview = {
  accesses: number;
  wishlists: number;
  wishcars: number;
  wishcarPhotos: number;
  tokens: number;
  orphanCars: OrphanCar[]; // ficam sem dono; apagar é pelo car
};

async function callCar<T>(path: 'preview' | 'purge', userId: string, timeoutMs: number): Promise<T> {
  const secret = process.env.INTERNAL_TICK_SECRET;
  if (!secret) throw new Error('INTERNAL_TICK_SECRET não configurado no web.');
  const session = (await cookies()).get('userId')?.value;
  if (!session) throw new Error('Sessão ausente.');

  let res: Response;
  try {
    res = await fetch(`${CAR_INTERNAL_URL}/api/internal/user-data/${path}`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', 'x-internal-secret': secret, 'x-admin-session': session },
      body: JSON.stringify({ userId }),
      cache: 'no-store',
      signal: AbortSignal.timeout(timeoutMs),
    });
  } catch (err) {
    throw new Error(`car inacessível (${err instanceof Error ? err.message : String(err)})`);
  }
  const body = (await res.json().catch(() => null)) as (T & { error?: string }) | null;
  if (!res.ok || !body) throw new Error(body?.error || `car respondeu ${res.status}`);
  return body;
}

// O que a exclusão vai apagar no car, sem apagar nada.
export function previewCarUserPurge(userId: string): Promise<CarUserPreview> {
  return callCar<CarUserPreview>('preview', userId, 30_000);
}

// Apaga no car (S3 primeiro, depois o banco). Lança erro se algo falhar; pode
// ser repetida, o que já saiu não volta a ser achado.
export async function purgeCarUserData(userId: string): Promise<void> {
  await callCar<{ ok: true }>('purge', userId, 120_000);
}
