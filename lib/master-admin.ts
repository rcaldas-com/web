// Administrador principal: sempre tem papel de admin e nao pode ser excluido,
// rebaixado, ter o email trocado nem ser personificado (web e wallet).
//
// Vem do ambiente, nao do codigo: os apps podem ser cedidos a outra
// organizacao, e quem e' o admin principal e' configuracao de cada
// instalacao. MASTER_ADMIN_EMAIL fica no .env comum porque web e wallet leem.
//
// Sem a variavel, NINGUEM e' admin principal -- e por isso toda comparacao
// passa por isMasterAdmin(): comparar direto com MASTER_ADMIN_EMAIL vazio
// trataria como admin principal qualquer usuario sem email.
export const MASTER_ADMIN_EMAIL = (process.env.MASTER_ADMIN_EMAIL || '').trim().toLowerCase();

export function isMasterAdmin(email: string | null | undefined): boolean {
  return Boolean(MASTER_ADMIN_EMAIL) && typeof email === 'string' && email.trim().toLowerCase() === MASTER_ADMIN_EMAIL;
}
