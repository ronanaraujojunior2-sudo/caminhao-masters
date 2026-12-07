-- =====================================================================
-- CAMINHÃO MASTERS — Migração 12 (07/12/2026)
-- Solicitações de ÚLTIMA HORA (inclusive para o mesmo dia e o mesmo
-- período, mesmo depois de ele ter começado):
--  • um período pode ser solicitado até o seu FIM (manhã até 12h, tarde até 17h);
--  • a antecedência configurada deixa de impedir o cadastro: vira o prazo
--    recomendado, e o que vier dentro dele é marcado como "última hora"
--    (destaque e aviso URGENTE ao administrador);
--  • nada é aprovado automaticamente: o fluxo de aprovação, a verificação de
--    disponibilidade e o CONFLITO DE AGENDA continuam iguais (uma reserva
--    existente nunca é sobrescrita).
-- =====================================================================

-- Fim do período: manhã 12h, tarde 17h (horário local configurado)
create or replace function public.fn_fim_periodo(p_data date, p_periodo text)
returns timestamptz language sql stable set search_path = public as $$
  select (p_data + case when p_periodo = 'tarde' then time '17:00' else time '12:00' end)
         at time zone public.fn_fuso()
$$;

-- Está dentro do prazo recomendado de antecedência? (então é "última hora")
create or replace function public.fn_ultima_hora(p_data date, p_periodo text)
returns boolean language plpgsql stable security definer set search_path = public as $$
declare c public.configuracoes; v_horas int;
begin
  select * into c from public.configuracoes where id = 1;
  if c.antecedencia_modo = 'proximo_dia_util' then
    return p_data <= public.fn_hoje_local();
  end if;
  v_horas := case c.antecedencia_modo when '24h' then 24 when '48h' then 48 else coalesce(c.antecedencia_horas, 0) end;
  return public.fn_inicio_periodo(p_data, p_periodo) - now() < make_interval(hours => v_horas);
end $$;

-- Regra de data: só recusa período que JÁ TERMINOU. Antecedência não bloqueia mais.
-- (p_admin mantido na assinatura por compatibilidade com as funções que a chamam)
create or replace function public.fn_validar_data_agendamento(p_data date, p_periodo text, p_admin boolean)
returns void language plpgsql stable security definer set search_path = public as $$
begin
  if p_data is null or p_periodo not in ('manha','tarde') then
    raise exception 'Informe a data e o período (manhã ou tarde).';
  end if;
  if public.fn_fim_periodo(p_data, p_periodo) <= now() then
    raise exception 'Este período já terminou (manhã até 12h, tarde até 17h). Escolha um período atual ou futuro.';
  end if;
end $$;

-- Marca de última hora, calculada pelo banco (não pode ser informada pela tela)
alter table public.solicitacoes add column if not exists ultima_hora boolean not null default false;

create or replace function public.trg_solicitacao_ultima_hora()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' or (new.data, new.periodo) is distinct from (old.data, old.periodo) then
    new.ultima_hora := public.fn_ultima_hora(new.data, new.periodo);
  else
    new.ultima_hora := old.ultima_hora;
  end if;
  return new;
end $$;
drop trigger if exists t_sol_ultima_hora on public.solicitacoes;
create trigger t_sol_ultima_hora before insert or update on public.solicitacoes
  for each row execute function public.trg_solicitacao_ultima_hora();

-- Criação: igual à anterior; aviso ao administrador destaca a urgência
create or replace function public.criar_solicitacao(
  p_caminhao_id uuid, p_obra_id uuid, p_data date, p_periodo text, p_categoria_id uuid,
  p_descricao text, p_justificativa text, p_local_especifico text default null, p_observacoes text default null)
returns public.solicitacoes language plpgsql security definer set search_path = public as $$
declare v_perfil text; v_cat public.categorias; v_obra public.obras; v_s public.solicitacoes;
begin
  v_perfil := public.fn_exigir_perfil(array['admin','solicitante']);

  if not exists (select 1 from public.caminhoes where id = p_caminhao_id and ativo) then
    raise exception 'Caminhão não encontrado ou inativo.';
  end if;
  perform public.fn_validar_campos_solicitacao(p_obra_id, p_data, p_periodo, p_categoria_id,
    p_descricao, p_justificativa, p_local_especifico, p_observacoes);
  select * into v_obra from public.obras where id = p_obra_id;
  if not found or not v_obra.ativa then
    raise exception 'Obra não encontrada ou inativa. Obras inativas não recebem novas solicitações.';
  end if;
  select * into v_cat from public.categorias where id = p_categoria_id;
  if not found or not v_cat.ativa then raise exception 'Categoria inválida ou desativada.'; end if;

  perform public.fn_validar_data_agendamento(p_data, p_periodo, v_perfil = 'admin');

  -- o solicitante é SEMPRE o usuário autenticado (não há parâmetro para informá-lo);
  -- o período é reservado pelo gatilho de ocupação (ou recusado por CONFLITO DE AGENDA)
  insert into public.solicitacoes (caminhao_id, obra_id, solicitante_id, data, periodo, categoria_id,
         categoria_nome, descricao, local_especifico, justificativa, observacoes)
  values (p_caminhao_id, p_obra_id, auth.uid(), p_data, p_periodo, p_categoria_id, v_cat.nome,
         trim(p_descricao), nullif(trim(p_local_especifico), ''), trim(p_justificativa), nullif(trim(p_observacoes), ''))
  returning * into v_s;

  insert into public.solicitacao_historico (solicitacao_id, autor_id, tipo, texto)
  values (v_s.id, auth.uid(), 'criacao', case when v_s.ultima_hora then 'Solicitação de última hora criada.' else 'Solicitação criada.' end);

  perform public.fn_notificar_perfis(array['admin'], 'nova_solicitacao',
    case when v_s.ultima_hora then format('URGENTE — última hora: solicitação nº %s', v_s.numero)
         else format('Nova solicitação nº %s', v_s.numero) end,
    format('%s — %s%s, %s. Obra: %s.', v_cat.nome,
           case when v_s.data = public.fn_hoje_local() then 'HOJE, ' else '' end,
           to_char(v_s.data, 'DD/MM/YYYY'), public.fn_rotulo_periodo(v_s.periodo), v_obra.nome),
    '#/solicitacoes/' || v_s.id, null, auth.uid());
  return v_s;
end $$;

-- Aprovação: permitida até o FIM do período (antes: até o início + 5 h)
create or replace function public.aprovar_solicitacao(p_id uuid, p_prioridade text default null, p_comentario text default null)
returns public.solicitacoes language plpgsql security definer set search_path = public as $$
declare v public.solicitacoes;
begin
  perform public.fn_exigir_perfil(array['admin']);
  v := public.fn_carregar_solicitacao(p_id);
  if v.status not in ('pendente','esclarecimento') then
    raise exception 'Somente solicitações pendentes ou em esclarecimento podem ser aprovadas.';
  end if;
  if public.fn_fim_periodo(v.data, v.periodo) <= now() then
    raise exception 'O período desta solicitação já terminou. Recuse ou cancele a solicitação.';
  end if;
  perform public.fn_set_justificativa(p_comentario);
  update public.solicitacoes
     set status = 'aprovada', prioridade = coalesce(p_prioridade, prioridade),
         decidido_por = auth.uid(), decidido_em = now()
   where id = p_id returning * into v;
  insert into public.solicitacao_historico (solicitacao_id, autor_id, tipo, texto)
  values (p_id, auth.uid(), 'aprovacao', coalesce(nullif(trim(p_comentario), ''), 'Solicitação aprovada.'));
  perform public.fn_notificar(v.solicitante_id, 'aprovacao', format('Solicitação nº %s aprovada', v.numero),
    format('%s, %s.', to_char(v.data, 'DD/MM/YYYY'), public.fn_rotulo_periodo(v.periodo)), '#/solicitacoes/' || v.id);
  perform public.fn_notificar_perfis(array['motorista'], 'programacao',
    case when v.data = public.fn_hoje_local() then format('Atividade para HOJE (nº %s)', v.numero)
         else format('Nova atividade programada (nº %s)', v.numero) end,
    format('%s, %s — %s.', to_char(v.data, 'DD/MM/YYYY'), public.fn_rotulo_periodo(v.periodo), v.categoria_nome), '#/motorista');
  return v;
end $$;

-- Reversões que voltam para análise: permitidas até o FIM do período
create or replace function public.fn_reverter_solicitacao(p_id uuid, p_de text[], p_para text, p_motivo text,
                                                         p_texto text, p_exigir_futuro boolean)
returns public.solicitacoes language plpgsql security definer set search_path = public as $$
declare v public.solicitacoes;
begin
  v := public.fn_carregar_solicitacao(p_id);
  if not (v.status = any (p_de)) then
    raise exception 'Esta ação não se aplica à situação atual da solicitação (%).', v.status;
  end if;
  if p_exigir_futuro and public.fn_fim_periodo(v.data, v.periodo) <= now() then
    raise exception 'O período desta solicitação já terminou: não é possível voltar para análise. Crie uma nova solicitação.';
  end if;
  perform public.fn_set_justificativa(p_texto || ': ' || p_motivo);
  -- o gatilho de ocupação volta a reservar o período (ou recusa por CONFLITO DE AGENDA)
  update public.solicitacoes set status = p_para,
         decidido_por = case when p_para = 'aprovada' then decidido_por else null end,
         decidido_em  = case when p_para = 'aprovada' then decidido_em  else null end
   where id = p_id returning * into v;
  insert into public.solicitacao_historico (solicitacao_id, autor_id, tipo, texto)
  values (p_id, auth.uid(), 'reabertura', p_texto || '. Motivo: ' || p_motivo);
  perform public.fn_notificar(v.solicitante_id, 'reabertura', format('Solicitação nº %s: %s', v.numero, lower(p_texto)),
    'Motivo: ' || p_motivo, '#/solicitacoes/' || v.id);
  return v;
end $$;

revoke all on function public.fn_fim_periodo(date, text) from public, anon;
grant execute on function public.fn_fim_periodo(date, text) to authenticated;
revoke all on function public.fn_ultima_hora(date, text) from public, anon, authenticated;
revoke all on function public.trg_solicitacao_ultima_hora() from public, anon, authenticated;
