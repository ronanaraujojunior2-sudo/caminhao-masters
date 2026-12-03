-- =====================================================================
-- CAMINHÃO MASTERS — Migração 10 (03/12/2026)
-- A) Agenda nos 7 dias da semana: sábados e domingos passam a aceitar
--    solicitações, aprovações, bloqueios e manutenções (períodos iguais:
--    manhã 07–12h, tarde 13–17h). O administrador bloqueia os períodos em
--    que o caminhão não pode ser usado, como em qualquer outro dia.
-- B) Cancelar, desfazer, reabrir e corrigir: cada reversão é uma função do
--    banco, só para quem tem permissão, com motivo obrigatório; nada é
--    apagado (histórico da solicitação + auditoria com valor anterior e novo,
--    quem, quando e motivo). Ao voltar a ocupar a agenda, o banco recusa se o
--    período já estiver ocupado (CONFLITO DE AGENDA) e nada muda.
-- =====================================================================

-- ---------------------------------------------------------------- A) 7 dias
-- “proximo_dia_util” passa a significar “a partir do dia seguinte” (o valor
-- gravado nas configurações é mantido para não alterar dados existentes).
create or replace function public.fn_validar_data_agendamento(p_data date, p_periodo text, p_admin boolean)
returns void language plpgsql stable security definer set search_path = public as $$
declare c public.configuracoes; v_inicio timestamptz; v_horas int;
begin
  if p_data is null or p_periodo not in ('manha','tarde') then
    raise exception 'Informe a data e o período (manhã ou tarde).';
  end if;
  v_inicio := public.fn_inicio_periodo(p_data, p_periodo);
  if v_inicio <= now() then
    raise exception 'Este período já começou ou já passou. Escolha uma data futura.';
  end if;
  if p_admin then return; end if;   -- administrador pode agendar com prazo menor (registrado em auditoria)

  select * into c from public.configuracoes where id = 1;
  if c.antecedencia_modo = 'proximo_dia_util' then
    if p_data < public.fn_hoje_local() + 1 then
      raise exception 'Antecedência mínima: a solicitação deve ser para o dia seguinte ou depois.';
    end if;
  else
    v_horas := case c.antecedencia_modo when '24h' then 24 when '48h' then 48 else c.antecedencia_horas end;
    if v_inicio - now() < make_interval(hours => v_horas) then
      raise exception 'Antecedência mínima de % horas não respeitada para este período.', v_horas;
    end if;
  end if;
end $$;

-- bloqueios: qualquer dia; um bloqueio removido por engano pode ser restaurado
create or replace function public.trg_bloqueio_ocupacao()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    if new.ativo then
      perform public.fn_ocupar(new.caminhao_id, new.data, new.periodo, 'bloqueio', new.id);
    end if;
  elsif tg_op = 'UPDATE' then
    if old.ativo and not new.ativo then
      if coalesce(trim(new.motivo_remocao), '') = '' then
        raise exception 'Informe o motivo da remoção do bloqueio.';
      end if;
      new.removido_em := now();
      new.removido_por := auth.uid();
      perform public.fn_liberar('bloqueio', old.id);
    elsif new.ativo and (old.data, old.periodo, old.caminhao_id) is distinct from (new.data, new.periodo, new.caminhao_id) then
      raise exception 'Para alterar um bloqueio, remova-o e crie outro.';
    elsif not old.ativo and new.ativo then
      if coalesce(current_setting('cm.reversao', true), '') <> 'on' then
        raise exception 'Use “Restaurar bloqueio” para reativar um bloqueio removido.';
      end if;
      perform public.fn_ocupar(new.caminhao_id, new.data, new.periodo, 'bloqueio', new.id);
    end if;
  end if;
  return new;
end $$;

-- ---------------------------------------------------------------- B) Reversões
alter table public.solicitacao_historico drop constraint if exists solicitacao_historico_tipo_check;
alter table public.solicitacao_historico add constraint solicitacao_historico_tipo_check
  check (tipo in ('criacao','aprovacao','recusa','esclarecimento_pedido','esclarecimento_resposta','cancelamento',
                  'conclusao','prioridade','inicio_atendimento','fim_atendimento','comentario','reabertura','correcao'));

-- Anulação (sem apagar) de abastecimentos e checklists registrados por engano
alter table public.abastecimentos add column if not exists anulado_em timestamptz;
alter table public.abastecimentos add column if not exists anulado_por uuid references public.perfis(id);
alter table public.abastecimentos add column if not exists motivo_anulacao text;
alter table public.checklists add column if not exists anulado_em timestamptz;
alter table public.checklists add column if not exists anulado_por uuid references public.perfis(id);
alter table public.checklists add column if not exists motivo_anulacao text;

create or replace function public.fn_motivo(p_motivo text, p_acao text)
returns text language plpgsql immutable set search_path = public as $$
begin
  if length(trim(coalesce(p_motivo, ''))) < 5 then
    raise exception 'Informe o motivo para %(mínimo 5 caracteres).', p_acao || ' ';
  end if;
  return trim(p_motivo);
end $$;

-- 1) Cancelar solicitação: o administrador cancela qualquer solicitação ativa;
--    o solicitante pode desistir da PRÓPRIA solicitação enquanto ela ainda não foi aprovada.
create or replace function public.cancelar_solicitacao(p_id uuid, p_motivo text)
returns public.solicitacoes language plpgsql security definer set search_path = public as $$
declare v public.solicitacoes; v_status_ant text; v_perfil text;
begin
  v_perfil := public.fn_exigir_perfil(array['admin','solicitante']);
  if coalesce(trim(p_motivo), '') = '' then raise exception 'O cancelamento exige motivo.'; end if;
  v := public.fn_carregar_solicitacao(p_id);
  if v_perfil = 'solicitante' then
    if v.solicitante_id <> auth.uid() then raise exception 'Você só pode cancelar as suas próprias solicitações.'; end if;
    if v.status not in ('pendente','esclarecimento') then
      raise exception 'Solicitação já aprovada: peça o cancelamento ao administrador.';
    end if;
  end if;
  if v.status not in ('pendente','esclarecimento','aprovada') then
    raise exception 'Esta solicitação não pode mais ser cancelada.';
  end if;
  if v.execucao = 'em_atendimento' then
    raise exception 'O atendimento já foi iniciado pelo motorista. Aguarde a finalização ou conclua a solicitação.';
  end if;
  v_status_ant := v.status;
  perform public.fn_set_justificativa(p_motivo);
  update public.solicitacoes set status = 'cancelada', decidido_por = auth.uid(), decidido_em = now()
   where id = p_id returning * into v;
  insert into public.solicitacao_historico (solicitacao_id, autor_id, tipo, texto)
  values (p_id, auth.uid(), 'cancelamento', trim(p_motivo));
  if v_perfil = 'admin' then
    perform public.fn_notificar(v.solicitante_id, 'cancelamento', format('Solicitação nº %s cancelada', v.numero),
      'Motivo: ' || trim(p_motivo), '#/solicitacoes/' || v.id);
  else
    perform public.fn_notificar_perfis(array['admin'], 'cancelamento', format('Solicitação nº %s cancelada pelo solicitante', v.numero),
      'Motivo: ' || trim(p_motivo), '#/solicitacoes/' || v.id);
  end if;
  if v_status_ant = 'aprovada' then
    perform public.fn_notificar_perfis(array['motorista'], 'cancelamento',
      format('Atividade nº %s cancelada', v.numero),
      format('%s, %s — período liberado.', to_char(v.data, 'DD/MM/YYYY'), public.fn_rotulo_periodo(v.periodo)), '#/motorista');
  end if;
  return v;
end $$;

-- Volta a solicitação a um estado anterior (uso interno das reversões)
create or replace function public.fn_reverter_solicitacao(p_id uuid, p_de text[], p_para text, p_motivo text,
                                                         p_texto text, p_exigir_futuro boolean)
returns public.solicitacoes language plpgsql security definer set search_path = public as $$
declare v public.solicitacoes;
begin
  v := public.fn_carregar_solicitacao(p_id);
  if not (v.status = any (p_de)) then
    raise exception 'Esta ação não se aplica à situação atual da solicitação (%).', v.status;
  end if;
  if p_exigir_futuro and public.fn_inicio_periodo(v.data, v.periodo) <= now() then
    raise exception 'O período desta solicitação já começou ou passou: não é possível voltar para análise. Crie uma nova solicitação.';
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

-- 2) Desfazer cancelamento: volta à situação que tinha antes de ser cancelada
create or replace function public.desfazer_cancelamento_solicitacao(p_id uuid, p_motivo text)
returns public.solicitacoes language plpgsql security definer set search_path = public as $$
declare v public.solicitacoes; v_para text; m text;
begin
  perform public.fn_exigir_perfil(array['admin']);
  m := public.fn_motivo(p_motivo, 'desfazer o cancelamento');
  -- situação anterior ao cancelamento: lida da auditoria (valor anterior gravado no cancelamento)
  select a.valor_anterior ->> 'status' into v_para from public.auditoria a
   where a.tabela = 'solicitacoes' and a.registro_id = p_id::text
     and a.valor_novo ->> 'status' = 'cancelada' and a.valor_anterior ->> 'status' <> 'cancelada'
   order by a.id desc limit 1;
  if v_para is null or v_para not in ('pendente','esclarecimento','aprovada') then v_para := 'pendente'; end if;
  v := public.fn_reverter_solicitacao(p_id, array['cancelada'], v_para, m, 'Cancelamento desfeito', v_para <> 'aprovada');
  if v_para = 'aprovada' then
    perform public.fn_notificar_perfis(array['motorista'], 'aprovacao', format('Atividade nº %s restabelecida', v.numero),
      format('%s, %s.', to_char(v.data, 'DD/MM/YYYY'), public.fn_rotulo_periodo(v.periodo)), '#/motorista');
  end if;
  return v;
end $$;

-- 3) Desfazer recusa: volta para análise (pendente)
create or replace function public.desfazer_recusa_solicitacao(p_id uuid, p_motivo text)
returns public.solicitacoes language plpgsql security definer set search_path = public as $$
begin
  perform public.fn_exigir_perfil(array['admin']);
  return public.fn_reverter_solicitacao(p_id, array['recusada'], 'pendente', public.fn_motivo(p_motivo, 'desfazer a recusa'),
    'Recusa desfeita', true);
end $$;

-- 4) Desfazer aprovação: volta para análise (o período continua reservado)
create or replace function public.desfazer_aprovacao_solicitacao(p_id uuid, p_motivo text)
returns public.solicitacoes language plpgsql security definer set search_path = public as $$
declare v public.solicitacoes;
begin
  perform public.fn_exigir_perfil(array['admin']);
  select * into v from public.solicitacoes where id = p_id;
  if found and v.execucao <> 'aguardando' then
    raise exception 'O atendimento já foi iniciado ou finalizado: a aprovação não pode ser desfeita.';
  end if;
  v := public.fn_reverter_solicitacao(p_id, array['aprovada'], 'pendente', public.fn_motivo(p_motivo, 'desfazer a aprovação'),
    'Aprovação desfeita', false);
  perform public.fn_notificar_perfis(array['motorista'], 'cancelamento', format('Atividade nº %s voltou para análise', v.numero),
    format('%s, %s — aguarde nova aprovação.', to_char(v.data, 'DD/MM/YYYY'), public.fn_rotulo_periodo(v.periodo)), '#/motorista');
  return v;
end $$;

-- 5) Atendimento: desfazer o início (iniciado por engano) e reabrir um atendimento finalizado
create or replace function public.corrigir_atendimento_solicitacao(p_id uuid, p_acao text, p_motivo text)
returns public.solicitacoes language plpgsql security definer set search_path = public as $$
declare v public.solicitacoes; m text;
begin
  perform public.fn_exigir_perfil(array['admin']);
  m := public.fn_motivo(p_motivo, 'corrigir o atendimento');
  v := public.fn_carregar_solicitacao(p_id);
  if v.status <> 'aprovada' then raise exception 'Somente solicitações aprovadas (não concluídas) podem ter o atendimento corrigido.'; end if;
  if p_acao = 'desfazer_inicio' then
    if v.execucao <> 'em_atendimento' then raise exception 'O atendimento não está em andamento.'; end if;
    perform public.fn_set_justificativa('Início do atendimento desfeito: ' || m);
    update public.solicitacoes set execucao = 'aguardando', execucao_inicio = null where id = p_id returning * into v;
    insert into public.solicitacao_historico (solicitacao_id, autor_id, tipo, texto)
    values (p_id, auth.uid(), 'correcao', 'Início do atendimento desfeito. Motivo: ' || m);
  elsif p_acao = 'reabrir' then
    if v.execucao <> 'finalizada' then raise exception 'O atendimento não está finalizado.'; end if;
    perform public.fn_set_justificativa('Atendimento reaberto: ' || m);
    update public.solicitacoes set execucao = 'em_atendimento', execucao_fim = null where id = p_id returning * into v;
    insert into public.solicitacao_historico (solicitacao_id, autor_id, tipo, texto)
    values (p_id, auth.uid(), 'correcao', 'Atendimento reaberto. Motivo: ' || m);
  else
    raise exception 'Ação inválida.';
  end if;
  perform public.fn_notificar_perfis(array['motorista'], 'reabertura', format('Atividade nº %s corrigida pelo administrador', v.numero),
    'Motivo: ' || m, '#/motorista');
  return v;
end $$;

-- 6) Manutenções/serviços: reabrir concluída e desfazer cancelamento
create or replace function public.trg_atividade_ocupacao()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    if new.status = 'programada' then
      perform public.fn_ocupar(new.caminhao_id, new.data, new.periodo, 'atividade', new.id);
    end if;
  elsif tg_op = 'UPDATE' then
    if (old.data, old.periodo, old.caminhao_id) is distinct from (new.data, new.periodo, new.caminhao_id) then
      if old.status <> 'programada' then
        raise exception 'Somente atividades programadas podem mudar de data.';
      end if;
      perform public.fn_liberar('atividade', old.id);
      perform public.fn_ocupar(new.caminhao_id, new.data, new.periodo, 'atividade', new.id);
    end if;
    if new.status = 'cancelada' and old.status <> 'cancelada' then
      perform public.fn_liberar('atividade', old.id);
    elsif old.status = 'cancelada' and new.status <> 'cancelada' then
      if coalesce(current_setting('cm.reversao', true), '') <> 'on' then
        raise exception 'Use “Desfazer cancelamento” para reabrir uma atividade cancelada.';
      end if;
      perform public.fn_ocupar(new.caminhao_id, new.data, new.periodo, 'atividade', new.id);
    end if;
    -- conclusão de manutenção vinculada a plano preventivo atualiza o plano
    if new.status = 'concluida' and old.status <> 'concluida' and new.plano_id is not null then
      update public.planos_manutencao
         set ultima_data = new.data,
             ultimo_km = coalesce(new.km_execucao, (select km_atual from public.caminhoes where id = new.caminhao_id))
       where id = new.plano_id;
    end if;
  end if;
  return new;
end $$;

create or replace function public.reabrir_atividade(p_id uuid, p_motivo text)
returns public.atividades_operacionais language plpgsql security definer set search_path = public as $$
declare v public.atividades_operacionais; m text;
begin
  perform public.fn_exigir_perfil(array['admin']);
  select * into v from public.atividades_operacionais where id = p_id for update;
  if not found then raise exception 'Atividade não encontrada.'; end if;
  if v.status = 'programada' then raise exception 'A atividade já está programada.'; end if;
  m := public.fn_motivo(p_motivo, case when v.status = 'cancelada' then 'desfazer o cancelamento' else 'reabrir a atividade' end);
  perform public.fn_set_justificativa(case when v.status = 'cancelada' then 'Cancelamento desfeito: ' else 'Atividade reaberta: ' end || m);
  perform set_config('cm.reversao', 'on', true);
  update public.atividades_operacionais set status = 'programada' where id = p_id returning * into v;
  perform set_config('cm.reversao', 'off', true);
  return v;
end $$;

-- 7) Bloqueio removido por engano: restaurar (respeita conflitos)
create or replace function public.restaurar_bloqueio(p_id uuid, p_motivo text)
returns public.bloqueios language plpgsql security definer set search_path = public as $$
declare v public.bloqueios; m text;
begin
  perform public.fn_exigir_perfil(array['admin']);
  m := public.fn_motivo(p_motivo, 'restaurar o bloqueio');
  select * into v from public.bloqueios where id = p_id for update;
  if not found then raise exception 'Bloqueio não encontrado.'; end if;
  if v.ativo then raise exception 'O bloqueio já está ativo.'; end if;
  perform public.fn_set_justificativa('Bloqueio restaurado: ' || m);
  perform set_config('cm.reversao', 'on', true);
  update public.bloqueios set ativo = true where id = p_id returning * into v;
  perform set_config('cm.reversao', 'off', true);
  return v;
end $$;

-- 8) Ocorrência resolvida: reabrir com motivo (a resolução anterior fica na auditoria)
create or replace function public.trg_ocorrencia_reabertura()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if old.status = 'resolvida' and new.status <> 'resolvida'
     and coalesce(current_setting('cm.reversao', true), '') <> 'on' then
    raise exception 'Use “Reabrir ocorrência” (com motivo) para reabrir uma ocorrência resolvida.';
  end if;
  return new;
end $$;
drop trigger if exists t_oco_reabertura on public.ocorrencias;
create trigger t_oco_reabertura before update on public.ocorrencias for each row execute function public.trg_ocorrencia_reabertura();

create or replace function public.reabrir_ocorrencia(p_id uuid, p_motivo text)
returns public.ocorrencias language plpgsql security definer set search_path = public as $$
declare v public.ocorrencias; m text;
begin
  perform public.fn_exigir_perfil(array['admin']);
  m := public.fn_motivo(p_motivo, 'reabrir a ocorrência');
  select * into v from public.ocorrencias where id = p_id for update;
  if not found then raise exception 'Ocorrência não encontrada.'; end if;
  if v.status <> 'resolvida' then raise exception 'Somente ocorrências resolvidas podem ser reabertas.'; end if;
  perform public.fn_set_justificativa('Ocorrência reaberta: ' || m);
  perform set_config('cm.reversao', 'on', true);
  update public.ocorrencias set status = 'aberta', resolvido_em = null, resolvido_por = null where id = p_id returning * into v;
  perform set_config('cm.reversao', 'off', true);
  return v;
end $$;

-- 9) Expediente encerrado por engano: reabrir o último expediente do motorista
create or replace function public.reabrir_expediente(p_id uuid, p_motivo text)
returns public.expedientes language plpgsql security definer set search_path = public as $$
declare v public.expedientes; m text;
begin
  perform public.fn_exigir_perfil(array['admin']);
  m := public.fn_motivo(p_motivo, 'reabrir o expediente');
  select * into v from public.expedientes where id = p_id for update;
  if not found then raise exception 'Expediente não encontrado.'; end if;
  if v.fim_em is null then raise exception 'O expediente já está aberto.'; end if;
  if exists (select 1 from public.expedientes where motorista_id = v.motorista_id and inicio_em > v.inicio_em) then
    raise exception 'Só o último expediente do motorista pode ser reaberto.';
  end if;
  if exists (select 1 from public.expedientes where fim_em is null and (motorista_id = v.motorista_id or caminhao_id = v.caminhao_id)) then
    raise exception 'Já existe um expediente aberto para este motorista ou caminhão.';
  end if;
  perform public.fn_set_justificativa('Expediente reaberto: ' || m);
  update public.expedientes set fim_em = null, km_final = null
   where id = p_id returning * into v;
  perform public.fn_notificar(v.motorista_id, 'reabertura', 'Expediente reaberto pelo administrador',
    'Encerre novamente quando terminar. Motivo: ' || m, '#/motorista');
  return v;
end $$;

-- 10) Abastecimento: corrigir dados registrados errado
create or replace function public.corrigir_abastecimento(p_id uuid, p_km numeric, p_litros numeric, p_posto text,
                                                         p_valor numeric, p_observacoes text, p_motivo text)
returns public.abastecimentos language plpgsql security definer set search_path = public as $$
declare v public.abastecimentos; m text;
begin
  perform public.fn_exigir_perfil(array['admin']);
  m := public.fn_motivo(p_motivo, 'corrigir o abastecimento');
  select * into v from public.abastecimentos where id = p_id for update;
  if not found then raise exception 'Abastecimento não encontrado.'; end if;
  if v.anulado_em is not null then raise exception 'Abastecimento anulado: desfaça a anulação antes de corrigir.'; end if;
  perform public.fn_set_justificativa('Abastecimento corrigido: ' || m);
  update public.abastecimentos set km = p_km, litros = p_litros, posto = nullif(trim(p_posto), ''), valor = p_valor,
         observacoes = nullif(trim(coalesce(p_observacoes, '')), '')
   where id = p_id returning * into v;
  return v;
end $$;

-- 11) Anular (ou desfazer a anulação de) abastecimento ou checklist registrado por engano.
--     O registro NÃO é apagado: fica marcado como anulado, com quem, quando e motivo.
create or replace function public.anular_registro(p_tabela text, p_id uuid, p_anular boolean, p_motivo text)
returns void language plpgsql security definer set search_path = public as $$
declare m text; n int;
begin
  perform public.fn_exigir_perfil(array['admin']);
  if p_tabela not in ('abastecimentos','checklists') then raise exception 'Registro inválido.'; end if;
  m := public.fn_motivo(p_motivo, case when p_anular then 'anular o registro' else 'desfazer a anulação' end);
  perform public.fn_set_justificativa(case when p_anular then 'Registro anulado: ' else 'Anulação desfeita: ' end || m);
  if p_anular then
    execute format('update public.%I set anulado_em = now(), anulado_por = auth.uid(), motivo_anulacao = $2
                     where id = $1 and anulado_em is null', p_tabela) using p_id, m;
  else
    execute format('update public.%I set anulado_em = null, anulado_por = null, motivo_anulacao = null
                     where id = $1 and anulado_em is not null', p_tabela) using p_id;
  end if;
  get diagnostics n = row_count;
  if n = 0 then
    raise exception '%', case when p_anular then 'Registro não encontrado ou já anulado.' else 'Registro não encontrado ou não está anulado.' end;
  end if;
end $$;

-- Permissões: só pela API para usuários logados; cada função confere o perfil
do $$
declare f text;
begin
  foreach f in array array[
    'public.cancelar_solicitacao(uuid, text)', 'public.desfazer_cancelamento_solicitacao(uuid, text)',
    'public.desfazer_recusa_solicitacao(uuid, text)', 'public.desfazer_aprovacao_solicitacao(uuid, text)',
    'public.corrigir_atendimento_solicitacao(uuid, text, text)', 'public.reabrir_atividade(uuid, text)',
    'public.restaurar_bloqueio(uuid, text)', 'public.reabrir_ocorrencia(uuid, text)', 'public.reabrir_expediente(uuid, text)',
    'public.corrigir_abastecimento(uuid, numeric, numeric, text, numeric, text, text)',
    'public.anular_registro(text, uuid, boolean, text)'] loop
    execute format('revoke all on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated', f);
  end loop;
  foreach f in array array['public.fn_reverter_solicitacao(uuid, text[], text, text, text, boolean)', 'public.fn_motivo(text, text)',
                           'public.trg_ocorrencia_reabertura()'] loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
  end loop;
end $$;
