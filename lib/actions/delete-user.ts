'use server';

import { ObjectId } from 'mongodb';
import { revalidatePath } from 'next/cache';
import { requireAdmin, isMasterAdmin } from '@/lib/auth';
import clientPromise from '@/lib/mongodb';
import { previewUserWalletsClose, closeUserWallets, type SweepPreview } from '@/lib/wallet-internal';
import { previewCarUserPurge, purgeCarUserData, type CarUserPreview } from '@/lib/car-internal';
import { deleteLink } from '@/lib/shortlinks';

export type UserDeletionPreview =
  | Extract<SweepPreview, { blocked: true }>
  | (Extract<SweepPreview, { blocked: false }> & { car: CarUserPreview; shortLinks: number });

// Sem a prévia de um dos apps não dá pra saber o que vai acontecer lá:
// bloqueia a exclusão em vez de seguir no escuro.
export async function getUserDeletionPreview(userId: string): Promise<UserDeletionPreview> {
  await requireAdmin();
  let wallet: SweepPreview;
  try {
    wallet = await previewUserWalletsClose(userId);
  } catch (err) {
    console.error('Falha na prévia das carteiras do usuário:', err);
    const detail = err instanceof Error ? ` (${err.message})` : '';
    return { blocked: true, reason: `Não foi possível consultar as carteiras do usuário no wallet${detail}. Nada foi feito.` };
  }
  if (wallet.blocked) return wallet;
  try {
    const car = await previewCarUserPurge(userId);
    const shortLinks = ObjectId.isValid(userId)
      ? await (await clientPromise).db().collection('short_links').countDocuments({ createdBy: new ObjectId(userId) })
      : 0;
    return { ...wallet, car, shortLinks };
  } catch (err) {
    console.error('Falha na prévia dos dados do usuário no car:', err);
    const detail = err instanceof Error ? ` (${err.message})` : '';
    return { blocked: true, reason: `Não foi possível consultar os dados do usuário no car${detail}. Nada foi feito.` };
  }
}

export type DeleteUserState = {
  success: boolean;
  message: string;
};

// Exclui um usuário e tudo que é pessoal dele nos três apps. Cada app apaga o
// que é seu: o wallet encerra as carteiras (o histórico financeiro fica), o car
// apaga acessos, listas de compra com fotos e tokens (carros e manutenções
// ficam; o carro sem outro dono fica sem dono, e apagar é pelo car), o web
// apaga o financeiro e por último o documento `user`. Nenhum email é enviado.
// Se uma etapa falha, as seguintes não rodam e o usuário continua existindo;
// repetir a exclusão é seguro (wallet e car não refazem o que já fizeram).
export async function deleteUserAction(userId: string): Promise<DeleteUserState> {
  try {
    await requireAdmin();

    if (!ObjectId.isValid(userId)) {
      return { success: false, message: 'Usuário inválido.' };
    }

    const client = await clientPromise;
    const db = client.db();
    const userObjectId = new ObjectId(userId);

    const userDoc = await db.collection('user').findOne({ _id: userObjectId });
    if (!userDoc) {
      return { success: false, message: 'Usuário não encontrado.' };
    }
    if (isMasterAdmin(userDoc.email)) {
      return { success: false, message: 'Não é possível excluir o administrador master.' };
    }

    // 1) O wallet varre e encerra a(s) carteira(s) Stellar custodiada(s),
    // ARQUIVA os docs delas com o histórico (walletClosure, com nome e email,
    // porque o doc do usuário some no passo 5) e apaga as carteiras externas.
    // As movimentações (deposit/withdraw/conversion) nunca são apagadas.
    // Aborta a exclusão inteira se falhar (inclusive saque pendente).
    try {
      await closeUserWallets(userId);
    } catch (err) {
      console.error('Falha ao varrer carteira Stellar do usuário:', err);
      const detail = err instanceof Error ? ` (${err.message})` : '';
      return {
        success: false,
        message: `Falha ao esvaziar a carteira Stellar do usuário. Nada foi apagado — verifique o erro e tente novamente.${detail}`,
      };
    }

    // 2) O car apaga o que é dele (S3 primeiro). Antes do financeiro do web:
    // se falhar, o usuário continua inteiro no web e dá pra repetir.
    try {
      await purgeCarUserData(userId);
    } catch (err) {
      console.error('Falha ao apagar os dados do usuário no car:', err);
      const detail = err instanceof Error ? ` (${err.message})` : '';
      return {
        success: false,
        message: `O wallet já concluiu a parte dele, mas falhou ao apagar os dados do usuário no car. O usuário não foi excluído — tente de novo.${detail}`,
      };
    }

    // 3) Dados do módulo finance (web).
    await db.collection('financeProfile').deleteMany({ userId });
    await db.collection('financeCard').deleteMany({ userId });
    await db.collection('financeExpense').deleteMany({ userId });
    await db.collection('financeInstallment').deleteMany({ userId });
    await db.collection('financeMonth').deleteMany({ userId });
    // Registro de alterações do financeiro do usuário (userId = dono do dado;
    // até 12/2026 ficava pra trás). As entradas em que ele foi só o autor, via
    // personificação, são do financeiro de outra pessoa e ficam.
    await db.collection('financeJournal').deleteMany({ userId });

    // Links curtos do usuário, com o arquivo em disco quando é upload (mesma
    // função do botão de apagar link; arquivo de link 'existing' fica).
    const links = await db.collection('short_links').find({ createdBy: userObjectId }, { projection: { _id: 1 } }).toArray();
    for (const link of links) await deleteLink(link._id.toString(), userId);

    // 4) Tokens de verificação/reset do web (o car já apagou os dele e estes).
    if (userDoc.email) {
      await db.collection('rcaldas_token').deleteMany({ email: userDoc.email });
    }

    // 5) O usuário em si.
    await db.collection('user').deleteOne({ _id: userObjectId });

    revalidatePath('/configuracoes/usuarios');
    return { success: true, message: 'Usuário excluído com sucesso.' };
  } catch (error) {
    console.error('Delete user error:', error);
    return { success: false, message: 'Erro ao excluir usuário.' };
  }
}
