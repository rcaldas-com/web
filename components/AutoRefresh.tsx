'use client';

import { useEffect, useRef } from 'react';
import { useRouter } from 'next/navigation';

// router.refresh() periódico (enquanto a aba está visível) e ao voltar pra
// aba. refresh() só re-renderiza os Server Components: estado de Client
// Component (picker aberto, campo controlado) sobrevive.
//
// Duas instâncias convivem: a global, no layout raiz (30s, todo o app), e
// uma específica de seção (o /monitor, a cada 10s). Se as duas polassem, o
// /monitor teria dois relógios batendo no servidor -- então, enquanto houver
// uma específica montada, a global fica parada.
let specificMounted = 0;

// Não atualiza enquanto alguém está editando:
//   - foco num campo: o re-render no meio da digitação dá solavanco, e um
//     <select> aberto fecha sozinho no celular;
//   - formulário com alteração não salva (data-dirty, ver useFormDirty):
//     os forms de Configurar remontam pela `key` quando os ids mudam, e um
//     refresh trazendo item novo (salvo em outro aparelho) jogaria fora o
//     que estava sendo digitado.
function isEditing(): boolean {
  const el = document.activeElement as HTMLElement | null;
  if (el && (el.isContentEditable || ['INPUT', 'TEXTAREA', 'SELECT'].includes(el.tagName))) return true;
  return document.querySelector('form[data-dirty="true"]') !== null;
}

export default function AutoRefresh({
  minIntervalMs = 30_000,
  pollMs,
  global = false,
}: {
  // Na volta pra aba: no máximo uma vez a cada minIntervalMs.
  minIntervalMs?: number;
  // Intervalo fixo enquanto a aba está visível. Sem ele, só na volta.
  pollMs?: number;
  global?: boolean;
}) {
  const router = useRouter();
  const lastRefresh = useRef(Date.now());

  useEffect(() => {
    if (global) return;
    specificMounted++;
    return () => {
      specificMounted--;
    };
  }, [global]);

  useEffect(() => {
    const refresh = (now: number) => {
      if (global && specificMounted > 0) return;
      if (isEditing()) return;
      lastRefresh.current = now;
      router.refresh();
    };

    const handleVisibility = () => {
      if (document.visibilityState !== 'visible') return;
      const now = Date.now();
      if (now - lastRefresh.current >= minIntervalMs) refresh(now);
    };
    document.addEventListener('visibilitychange', handleVisibility);

    const id = pollMs
      ? setInterval(() => {
          if (document.visibilityState === 'visible') refresh(Date.now());
        }, pollMs)
      : undefined;

    return () => {
      document.removeEventListener('visibilitychange', handleVisibility);
      clearInterval(id);
    };
  }, [router, minIntervalMs, pollMs, global]);

  return null;
}
