-- =====================================================================
-- CAMINHÃO MASTERS — Migração 11 (03/12/2026)
-- 1) Campos obrigatórios da solicitação validados NO BANCO, com mensagens
--    específicas (vale para criação e edição; requisições manipuladas não
--    contornam). O solicitante é sempre o usuário da sessão (auth.uid()).
-- 2) Edição de solicitação — exclusiva do administrador: atualiza o mesmo
--    registro, respeita conflitos de agenda, registra no histórico o que
--    mudou (de → para) e preserva os valores anteriores na auditoria.
-- =====================================================================

alter table public.solicitacao_historico drop constraint if exists solicitacao_historico_tipo_check;
alter table public.solicitacao_historico add constraint solicitacao_historico_tipo_check
  check (tipo in ('criacao','aprovacao','recusa','esclarecimento_pedido','esclarecimento_resposta','cancelamento',
                  'conclusao','prioridade','inicio_atendimento','fim_atendimento','comentario','reabertura','correcao','edicao'));

-- Regras dos campos (mesmas da tela): obrigatórios e tamanhos
create or replace function public.fn_validar_campos_solicitacao(
  p_obra_id uuid, p_data date, p_periodo text, p_categoria_id uuid,
  p_descricao text, p_justificativa text, p_local_especifico text, p_observacoes text)
returns void language plpgsql stable set search_path = public as $$
begin
  if p_obra_id is null then raise exception 'Selecione a obra.'; end if;
  if p_data is null then raise exception 'Informe a data da atividade.'; end if;
  if p_periodo is null or p_periodo not in ('manha','tarde') then raise exception 'Escolha o período: manhã ou tarde.'; end if;
  if p_categoria_id is null then raise exception 'Selecione a categoria do serviço.'; end if;
  if length(trim(coalesce(p_descricao, ''))) < 3 then raise exception 'Descreva a atividade (mínimo 3 caracteres).'; end if;
  if length(trim(p_descricao)) > 1000 then raise exception 'A descrição pode ter no máximo 1000 caracteres.'; end if;
  if length(trim(coalesce(p_justificativa, ''))) < 3 then raise exception 'Informe a justificativa da solicitação (mínimo 3 caracteres).'; end if;
  if length(trim(p_justificativa)) > 1000 then raise exception 'A justificativa pode ter no máximo 1000 caracteres.'; end if;
  if length(trim(coalesce(p_local_especifico, ''))) > 200 then raise exception 'O local específico pode ter no máximo 200 caracteres.'; end if;
  if length(trim(coalesce(p_observacoes, ''))) > 500 then raise exception 'As observações podem ter no máximo 500 caracteres.'; end if;
end $$;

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

  -- o solicitante é SEMPRE o usuário autenticado (não há parâmetro para informá-lo)
  insert into public.solicitacoes (caminhao_id, obra_id, solicitante_id, data, periodo, categoria_id,
         categoria_nome, descricao, local_especifico, justificativa, observacoes)
  values (p_caminhao_id, p_obra_id, auth.uid(), p_data, p_periodo, p_categoria_id, v_cat.nome,
         trim(p_descricao), nullif(trim(p_local_especifico), ''), trim(p_justificativa), nullif(trim(p_observacoes), ''))
  returning * into v_s;

  insert into public.solicitacao_historico (solicitacao_id, autor_id, tipo, texto)
  values (v_s.id, auth.uid(), 'criacao', 'Solicitação criada.');

  perform public.fn_notificar_perfis(array['admin'], 'nova_solicitacao',
    format('Nova solicitação nº %s', v_s.numero),
    format('%s — %s, %s. Obra: %s.', v_cat.nome, to_char(v_s.data, 'DD/MM/YYYY'),
           public.fn_rotulo_periodo(v_s.periodo), v_obra.nome),
    '#/solicitacoes/' || v_s.id, null, auth.uid());
  return v_s;
end $$;

-- texto curto para o histórico
create or replace function public.fn_resumo_texto(p text)
returns text language sql immutable set search_path = public as $$
  select case when p is null or trim(p) = '' then '(vazio)'
              when length(p) > 120 then '“' || left(p, 117) || '…”' else '“' || p || '”' end
$$;

-- Edição pelo administrador
create or replace function public.editar_solicitacao(
  p_id uuid, p_obra_id uuid, p_data date, p_periodo text, p_categoria_id uuid,
  p_descricao text, p_justificativa text, p_local_especifico text, p_observacoes text,
  p_motivo text, p_reanalisar boolean default false)
returns public.solicitacoes language plpgsql security definer set search_path = public as $$
declare
  v public.solicitacoes; n public.solicitacoes; v_obra public.obras; v_cat public.categorias;
  mud text[] := '{}'; m text; v_chave boolean; v_volta boolean := false;
  v_desc text := trim(coalesce(p_descricao, '')); v_just text := trim(coalesce(p_justificativa, ''));
  v_local text := nullif(trim(coalesce(p_local_especifico, '')), ''); v_obs text := nullif(trim(coalesce(p_observacoes, '')), '');
begin
  perform public.fn_exigir_perfil(array['admin']);
  m := public.fn_motivo(p_motivo, 'editar a solicitação');
  v := public.fn_carregar_solicitacao(p_id);
  perform public.fn_validar_campos_solicitacao(p_obra_id, p_data, p_periodo, p_categoria_id,
    p_descricao, p_justificativa, p_local_especifico, p_observacoes);

  -- obra e categoria novas precisam estar ativas (a atual pode ser mantida mesmo se foi inativada depois)
  select * into v_obra from public.obras where id = p_obra_id;
  if not found then raise exception 'Obra não encontrada.'; end if;
  if p_obra_id <> v.obra_id and not v_obra.ativa then raise exception 'A obra escolhida está inativa.'; end if;
  select * into v_cat from public.categorias where id = p_categoria_id;
  if not found then raise exception 'Categoria não encontrada.'; end if;
  if p_categoria_id <> v.categoria_id and not v_cat.ativa then raise exception 'A categoria escolhida está desativada.'; end if;

  -- data e período: só em solicitações ativas e com o atendimento ainda não iniciado
  if (p_data, p_periodo) is distinct from (v.data, v.periodo) then
    if v.status not in ('pendente','esclarecimento','aprovada') then
      raise exception 'Data e período só podem ser alterados em solicitações pendentes, em esclarecimento ou aprovadas.';
    end if;
    if v.execucao <> 'aguardando' then
      raise exception 'O atendimento já foi iniciado: a data e o período não podem mais ser alterados.';
    end if;
    perform public.fn_validar_data_agendamento(p_data, p_periodo, true);
  end if;

  if p_obra_id <> v.obra_id then mud := mud || format('Obra: %s → %s', (select nome from public.obras where id = v.obra_id), v_obra.nome); end if;
  if p_data <> v.data then mud := mud || format('Data: %s → %s', to_char(v.data, 'DD/MM/YYYY'), to_char(p_data, 'DD/MM/YYYY')); end if;
  if p_periodo <> v.periodo then mud := mud || format('Período: %s → %s', public.fn_rotulo_periodo(v.periodo), public.fn_rotulo_periodo(p_periodo)); end if;
  if p_categoria_id <> v.categoria_id then mud := mud || format('Categoria: %s → %s', v.categoria_nome, v_cat.nome); end if;
  if v_desc <> v.descricao then mud := mud || format('Descrição: %s → %s', public.fn_resumo_texto(v.descricao), public.fn_resumo_texto(v_desc)); end if;
  if v_just <> v.justificativa then mud := mud || format('Justificativa: %s → %s', public.fn_resumo_texto(v.justificativa), public.fn_resumo_texto(v_just)); end if;
  if v_local is distinct from v.local_especifico then mud := mud || format('Local na obra: %s → %s', public.fn_resumo_texto(v.local_especifico), public.fn_resumo_texto(v_local)); end if;
  if v_obs is distinct from v.observacoes then mud := mud || format('Observações: %s → %s', public.fn_resumo_texto(v.observacoes), public.fn_resumo_texto(v_obs)); end if;
  if cardinality(mud) = 0 then raise exception 'Nenhuma informação foi alterada.'; end if;

  -- mudança em obra, data, período ou categoria de solicitação aprovada: o administrador
  -- escolhe se valida agora (mantém aprovada) ou se ela volta para análise
  v_chave := p_obra_id <> v.obra_id or p_data <> v.data or p_periodo <> v.periodo or p_categoria_id <> v.categoria_id;
  v_volta := v.status = 'aprovada' and v_chave and coalesce(p_reanalisar, false);
  if v_volta and v.execucao <> 'aguardando' then
    raise exception 'O atendimento já foi iniciado: a solicitação não pode voltar para análise.';
  end if;

  perform public.fn_set_justificativa('Solicitação editada: ' || m);
  -- o gatilho de ocupação troca a reserva do período (ou recusa por CONFLITO DE AGENDA, sem alterar nada)
  update public.solicitacoes set obra_id = p_obra_id, data = p_data, periodo = p_periodo,
         categoria_id = p_categoria_id,
         categoria_nome = case when p_categoria_id = v.categoria_id then v.categoria_nome else v_cat.nome end,
         descricao = v_desc, justificativa = v_just, local_especifico = v_local, observacoes = v_obs,
         status = case when v_volta then 'pendente' else status end,
         decidido_por = case when v_volta then null else decidido_por end,
         decidido_em = case when v_volta then null else decidido_em end
   where id = p_id returning * into n;

  insert into public.solicitacao_historico (solicitacao_id, autor_id, tipo, texto)
  values (p_id, auth.uid(), 'edicao', 'Solicitação editada pelo administrador. ' || array_to_string(mud, '; ') || '.'
    || case when v.status = 'aprovada' and v_chave then
         case when v_volta then ' A solicitação voltou para análise.' else ' Alteração validada pelo administrador (aprovação mantida).' end
       else '' end
    || ' Motivo: ' || m);

  perform public.fn_notificar(n.solicitante_id, 'edicao', format('Solicitação nº %s alterada pelo administrador', n.numero),
    array_to_string(mud, '; ') || '. Motivo: ' || m, '#/solicitacoes/' || n.id);
  if v.status = 'aprovada' and v_chave then
    perform public.fn_notificar_perfis(array['motorista'], 'edicao', format('Atividade nº %s alterada', n.numero),
      format('%s, %s — %s.%s', to_char(n.data, 'DD/MM/YYYY'), public.fn_rotulo_periodo(n.periodo), v_obra.nome,
             case when v_volta then ' Aguarde nova aprovação.' else '' end), '#/motorista');
  end if;
  return n;
end $$;

revoke all on function public.editar_solicitacao(uuid, uuid, date, text, uuid, text, text, text, text, text, boolean) from public, anon;
grant execute on function public.editar_solicitacao(uuid, uuid, date, text, uuid, text, text, text, text, text, boolean) to authenticated;
revoke all on function public.fn_validar_campos_solicitacao(uuid, date, text, uuid, text, text, text, text) from public, anon, authenticated;
revoke all on function public.fn_resumo_texto(text) from public, anon, authenticated;
