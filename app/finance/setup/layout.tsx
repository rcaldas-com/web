import Link from 'next/link';
import SetupTabs from './SetupTabs';

export default async function SetupLayout({
  children,
}: {
  children: React.ReactNode;
}) {
  return (
    <div className="finance-setup max-w-2xl mx-auto px-4 py-8">
      {/* Mesmo "← Voltar" de Histórico e Cartões: sem ele, quem só queria
          olhar as abas ficava sem caminho de volta ao painel no topo. */}
      <div className="mb-4 flex items-center justify-between gap-3">
        <h1 className="text-2xl font-bold text-zinc-950 dark:text-zinc-50">Configuração Financeira</h1>
        <Link href="/finance" className="shrink-0 text-sm text-blue-600 hover:underline">← Voltar</Link>
      </div>
      <SetupTabs />
      {children}
    </div>
  );
}
