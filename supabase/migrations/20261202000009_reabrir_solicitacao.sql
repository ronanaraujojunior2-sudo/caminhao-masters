-- =====================================================================
-- CAMINHÃO MASTERS — Migração 9: desfazer a conclusão de uma solicitação
-- O administrador pode reabrir uma solicitação concluída por engano:
-- - ela volta para "aprovada" e o período volta a ser reservado na agenda;
-- - se o período já tiver sido ocupado por outra solicitação ou bloqueio,
--   o banco recusa (CONFLITO DE AGENDA) e nada muda;
-- - o andamento do atendimento volta ao que era antes da conclusão: se o motorista
--   não finalizou (sem "fim_atendimento" no histórico), volta para "em atendimento";
-- - o gatilho de ocupação reserva o período de novo (ou recusa por conflito);
-- - motivo obrigatório; fica no histórico da solicitação e na auditoria;
-- - o solicitante é notificado. Depois de reaberta, pode ser cancelada normalmente.
-- =====================================================================

alter table public.solicitacao_historico drop constraint if exists solicitacao_historico_tipo_check;
alter table public.solicitacao_historico add constraint solicitacao_historico_tipo_check
  check (tipo in ('criacao','aprovacao','recusa','esclarecimento_pedido','esclarecimento_resposta','cancelamento',
                  'conclusao','prioridade','inicio_atendimento','fim_atendimento','comentario','reabertura'));

create or replace function public.reabrir_solicitacao(p_id uuid, p_motivo text)
returns public.solicitacoes language plpgsql security definer set search_path = public as $$
declare v public.solicitacoes; v_exec text; v_fim timestamptz;
begin
  perform public.fn_exigir_perfil(array['admin']);
  if length(trim(coalesce(p_motivo, ''))) < 5 then
    raise exception 'Informe o motivo para desfazer a conclusão (mínimo 5 caracteres).';
  end if;
  v := public.fn_carregar_solicitacao(p_id);
  if v.status <> 'concluida' then raise exception 'Somente solicitações concluídas podem ter a conclusão desfeita.'; end if;

  v_exec := v.execucao; v_fim := v.execucao_fim;
  if v.execucao = 'finalizada' and not exists (select 1 from public.solicitacao_historico
       where solicitacao_id = p_id and tipo = 'fim_atendimento') then
    v_exec := 'em_atendimento'; v_fim := null;
  end if;

  perform public.fn_set_justificativa('Conclusão desfeita: ' || trim(p_motivo));
  update public.solicitacoes
     set status = 'aprovada', execucao = v_exec, execucao_fim = v_fim
   where id = p_id returning * into v;
  insert into public.solicitacao_historico (solicitacao_id, autor_id, tipo, texto)
  values (p_id, auth.uid(), 'reabertura', 'Conclusão desfeita pelo administrador. Motivo: ' || trim(p_motivo));
  perform public.fn_notificar(v.solicitante_id, 'reabertura', format('Solicitação nº %s reaberta', v.numero),
    'A conclusão foi desfeita pelo administrador e a solicitação voltou para aprovada. Motivo: ' || trim(p_motivo),
    '#/solicitacoes/' || v.id);
  return v;
end $$;

revoke all on function public.reabrir_solicitacao(uuid, text) from public, anon;
grant execute on function public.reabrir_solicitacao(uuid, text) to authenticated;
