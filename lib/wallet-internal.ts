import 'server-only';
import { cookies } from 'next/headers';

// Carteiras Stellar do usuário na exclusão de conta. Quem varre e encerra é o
// app wallet (POST /api/internal/user-wallets/{preview,close}, pela rede
// interna do Docker); o web não tem nenhuma secret Stellar nem o SDK. Até
// 12/2026 a varredura vivia aqui (lib/wallet-sweep.ts) e lia a MAIN_WALLET e as
// secrets dos usuários só pra isso.
//
// Autorização no wallet: INTERNAL_TICK_SECRET + o token de sessão REAL (cookie
// `userId`) do admin que está excluindo — o wallet confere que é admin.
//
// Dev: o wallet tem basePath /wallet, então WALLET_INTERNAL_URL vem do
// docker-compose.yml (http://wallet:3000/wallet). Prod: sem basePath.
const WALLET_INTERNAL_URL = process.env.WALLET_INTERNAL_URL || 'http://wallet:3000';

export type SweepBalanceLine = { coin: string; amount: string; destination: 'issuer' | 'main' };

export type SweepPreview =
  | { blocked: true; reason: string }
  | { blocked: false; wallets: { key: string; lines: SweepBalanceLine[]; willCloseAccount: boolean }[] };

async function callWallet<T>(path: 'preview' | 'close', userId: string, timeoutMs: number): Promise<T> {
  const secret = process.env.INTERNAL_TICK_SECRET;
  if (!secret) throw new Error('INTERNAL_TICK_SECRET não configurado no web.');
  const session = (await cookies()).get('userId')?.value;
  if (!session) throw new Error('Sessão ausente.');

  let res: Response;
  try {
    res = await fetch(`${WALLET_INTERNAL_URL}/api/internal/user-wallets/${path}`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', 'x-internal-secret': secret, 'x-admin-session': session },
      body: JSON.stringify({ userId }),
      cache: 'no-store',
      signal: AbortSignal.timeout(timeoutMs),
    });
  } catch (err) {
    throw new Error(`wallet inacessível (${err instanceof Error ? err.message : String(err)})`);
  }
  const body = (await res.json().catch(() => null)) as (T & { error?: string }) | null;
  if (!res.ok || !body) {
    throw new Error(body?.error || `wallet respondeu ${res.status}`);
  }
  return body;
}

// O que a exclusão vai fazer com as carteiras, sem enviar nada.
export function previewUserWalletsClose(userId: string): Promise<SweepPreview> {
  return callWallet<SweepPreview>('preview', userId, 30_000);
}

// Varre e encerra as carteiras custodiadas e arquiva os documentos (o histórico
// fica no wallet, com nome e email). Lança erro se algo falhar; o que o wallet
// já fez fica registrado lá como encerramento interrompido.
// Timeout longo: são algumas transações por carteira na rede Stellar.
export async function closeUserWallets(userId: string): Promise<void> {
  await callWallet<{ ok: true; closed: string[] }>('close', userId, 180_000);
}
