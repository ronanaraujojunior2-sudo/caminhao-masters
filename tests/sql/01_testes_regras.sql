-- =====================================================================
-- CAMINHÃO MASTERS — TESTES AUTOMATIZADOS DO BANCO
-- Executa como superusuário e "se passa" por cada perfil, exatamente como
-- o Supabase faz (papel authenticated + token JWT).
-- Rodar com:  bash tests/rodar_testes_banco.sh
-- =====================================================================
\set ON_ERROR_STOP 1
\set QUIET 1
set client_min_messages = notice;

create schema if not exists teste;
grant usage on schema teste to anon, authenticated, service_role;

create table if not exists teste.ids (nome text primary key, id uuid);
grant select, insert on teste.ids to authenticated, service_role;

create or replace function teste.id(p text) returns uuid language sql stable as $$
  select id from teste.ids where nome = p $$;

create or replace function teste.entrar(p_nome text, p_iat bigint default null) returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claims', json_build_object('sub', teste.id(p_nome), 'role', 'authenticated',
    'iat', coalesce(p_iat, floor(extract(epoch from now()))::bigint))::text, false);
end $$;

-- n-ésimo dia útil a partir de daqui a 7 dias (sempre respeita antecedência)
create or replace function teste.dia(n int) returns date language plpgsql stable as $$
declare d date := current_date + 7; c int := 0;
begin
  loop
    if extract(isodow from d) <= 5 then c := c + 1; if c = n then return d; end if; end if;
    d := d + 1;
  end loop;
end $$;

create or replace function teste.sabado() returns date language sql stable as $$
  select d::date from generate_series(current_date + 7, current_date + 14, interval '1 day') d
   where extract(isodow from d) = 6 limit 1 $$;

create or replace function teste.ok(p_cond boolean, p_msg text) returns void language plpgsql as $$
begin
  if p_cond is not true then raise exception 'FALHOU: %', p_msg; end if;
  raise notice 'ok - %', p_msg;
end $$;

-- executa SQL que DEVE falhar; confere trecho da mensagem
create or replace function teste.erro(p_sql text, p_trecho text, p_msg text) returns void language plpgsql as $$
begin
  begin
    execute p_sql;
  exception when others then
    if sqlerrm ilike '%' || p_trecho || '%' then raise notice 'ok - %', p_msg; return; end if;
    raise exception 'FALHOU: % (erro inesperado: %)', p_msg, sqlerrm;
  end;
  raise exception 'FALHOU: % (deveria ter dado erro)', p_msg;
end $$;
grant execute on all functions in schema teste to anon, authenticated, service_role;

-- ---------------------------------------------------------------------
-- PREPARAÇÃO: usuários (como faria a Edge Function)
-- ---------------------------------------------------------------------
do $$
declare r record; v uuid;
begin
  for r in select * from (values ('admin','Administrador Teste','admin'),
                                 ('admin2','Segundo Admin','admin'),
                                 ('sol1','Solicitante Um','solicitante'),
                                 ('sol2','Solicitante Dois','solicitante'),
                                 ('mot','Motorista Teste','motorista')) t(u, n, p) loop
    insert into auth.users (email) values (r.u || '@caminhaomasters.local') returning id into v;
    insert into public.perfis (id, nome_completo, usuario, perfil, primeiro_acesso_pendente, sessoes_invalidadas_em)
    values (v, r.n, r.u, r.p, false, now() - interval '1 hour');
    insert into teste.ids values (r.u, v);
  end loop;
end $$;

\echo '--- 0. Visitante não autenticado'
set role anon;
do $$ begin
  perform teste.erro($q$select * from public.obras$q$, 'permission denied', 'visitante NÃO lê obras');
  perform teste.erro($q$select * from public.perfis$q$, 'permission denied', 'visitante NÃO lê usuários (não revela contas)');
  perform teste.erro($q$select public.svc_validar_codigo_acesso('a','b')$q$, 'permission denied', 'visitante NÃO executa funções de acesso');
end $$;
reset role;
\echo '--- 1. Cadastros e permissões de cadastro'
select teste.entrar('admin');
set role authenticated;
do $$
declare v uuid;
begin
  insert into public.caminhoes (nome, placa, marca_modelo, responsavel_nome) values ('Munck 01','ABC1D23','VW Constellation','Responsável Geral') returning id into v;
  insert into teste.ids values ('cam', v);
  insert into public.obras (nome, responsavel_nome) values ('Obra Ativa','Engenheiro A') returning id into v;
  insert into teste.ids values ('obra', v);
  insert into public.obras (nome, responsavel_nome, ativa) values ('Obra Inativa','Engenheiro B', false) returning id into v;
  insert into teste.ids values ('obra_inativa', v);
  insert into teste.ids select 'cat', id from public.categorias where nome = 'Transporte de materiais';
  insert into teste.ids select 'outros', id from public.categorias where nome = 'Outros';
  perform teste.ok(true, 'admin cadastra caminhão e obras');
  perform teste.erro($q$update public.categorias set ativa = false where nome = 'Outros'$q$, 'Outros', 'categoria Outros não pode ser desativada');
end $$;
reset role;
-- teste.ids precisa de escrita pelo bloco acima
\echo ''

select teste.entrar('sol1');
set role authenticated;
do $$ begin
  perform teste.erro($q$insert into public.obras (nome, responsavel_nome) values ('X','Fulano de Tal')$q$, 'row-level security', 'solicitante NÃO cadastra obra');
  perform teste.erro($q$insert into public.bloqueios (caminhao_id, data, periodo, motivo) values (teste.id('cam'), teste.dia(1), 'manha', 'teste')$q$, 'row-level security', 'solicitante NÃO cria bloqueio');
  perform teste.erro($q$select * from public.credenciais_acesso$q$, 'permission denied', 'solicitante NÃO lê credenciais');
  perform teste.ok((select count(*) from public.auditoria) = 0, 'solicitante NÃO lê auditoria');
end $$;
reset role;

\echo '--- 2. Solicitações e conflitos'
select teste.entrar('sol1');
set role authenticated;
do $$
declare s public.solicitacoes;
begin
  s := public.criar_solicitacao(teste.id('cam'), teste.id('obra'), teste.dia(1), 'manha', teste.id('cat'), 'Levar vergalhões', 'Concretagem dia seguinte');
  perform teste.ok(s.status = 'pendente' and s.solicitante_id = teste.id('sol1'), 'solicitante cria solicitação (pendente, autor = sessão)');
  perform teste.ok(s.categoria_nome = 'Transporte de materiais', 'nome da categoria preservado na solicitação');
  perform teste.erro(format($q$select public.criar_solicitacao(%L, %L, %L, 'manha', %L, 'x desc', 'just')$q$,
    teste.id('cam'), teste.id('obra'), teste.dia(1), teste.id('cat')), 'CONFLITO DE AGENDA', 'mesmo período bloqueado por solicitação pendente');
  perform teste.erro(format($q$select public.criar_solicitacao(%L, %L, %L, 'tarde', %L, 'desc', 'just')$q$,
    teste.id('cam'), teste.id('obra'), current_date - 1, teste.id('cat')), 'já terminou', 'período que já TERMINOU é recusado (ontem)');
  perform teste.erro(format($q$select public.criar_solicitacao(%L, %L, %L, 'tarde', %L, 'desc', 'just')$q$,
    teste.id('cam'), teste.id('obra_inativa'), teste.dia(1), teste.id('cat')), 'inativa', 'obra inativa não recebe solicitação');
  perform teste.erro(format($q$select public.criar_solicitacao(%L, %L, %L, 'noite', %L, 'desc', 'just')$q$,
    teste.id('cam'), teste.id('obra'), teste.dia(1), teste.id('cat')), 'período', 'período inválido recusado');
  perform teste.erro(format($q$select public.criar_solicitacao(%L, %L, %L, 'tarde', %L, 'desc', '  ')$q$,
    teste.id('cam'), teste.id('obra'), teste.dia(1), teste.id('cat')), 'justificativa', 'justificativa obrigatória');
  perform teste.erro(format($q$select public.aprovar_solicitacao(%L)$q$, s.id), 'permissão', 'solicitante NÃO aprova');
  perform teste.erro(format($q$select public.reabrir_solicitacao(%L, 'motivo qualquer')$q$, teste.id('aprov')), 'permissão', 'solicitante NÃO desfaz conclusão');
  perform teste.erro(format($q$select public.cancelar_solicitacao(%L, '')$q$, s.id), 'motivo', 'cancelamento pelo solicitante exige motivo');
  perform teste.erro($q$insert into public.solicitacoes (caminhao_id, obra_id, solicitante_id, data, periodo, categoria_id, categoria_nome, descricao, justificativa) select teste.id('cam'), teste.id('obra'), teste.id('sol2'), teste.dia(5), 'manha', teste.id('cat'), 'x', 'abc', 'abc'$q$, 'permission denied', 'inserção direta na tabela bloqueada (identidade não pode ser forjada)');
end $$;
reset role;

-- antecedência configurável: NÃO impede mais o cadastro; marca como "última hora"
select teste.entrar('admin'); set role authenticated;
update public.configuracoes set antecedencia_modo = 'personalizado', antecedencia_horas = 24*30;
reset role;
select teste.entrar('sol2'); set role authenticated;
do $$ declare s public.solicitacoes; begin
  s := public.criar_solicitacao(teste.id('cam'), teste.id('obra'), teste.dia(2), 'tarde', teste.id('cat'), 'Pedido urgente', 'Demanda surgiu hoje');
  perform teste.ok(s.status = 'pendente' and s.ultima_hora, 'dentro da antecedência (720 h): ACEITA, pendente e marcada como última hora');
end $$;
reset role;
select teste.entrar('admin'); set role authenticated;
do $$ declare s public.solicitacoes; begin
  s := public.criar_solicitacao(teste.id('cam'), teste.id('obra'), teste.dia(2), 'manha', teste.id('outros'), 'Urgente admin', 'Emergência');
  perform teste.ok(s.ultima_hora and s.status = 'pendente', 'administrador registra última hora (segue o fluxo de aprovação)');
  perform teste.ok((select titulo from public.notificacoes where usuario_id = auth.uid() and link = '#/solicitacoes/' || (select id from public.solicitacoes where descricao = 'Pedido urgente'))
    like 'URGENTE — última hora%', 'administrador recebe aviso URGENTE da solicitação de última hora');
end $$;
update public.configuracoes set antecedencia_modo = 'proximo_dia_util';
reset role;

\echo '--- 3. Esclarecimento, recusa e liberação do período'
select teste.entrar('admin'); set role authenticated;
do $$
declare s public.solicitacoes;
begin
  select * into s from public.solicitacoes where data = teste.dia(1) and periodo = 'manha';
  s := public.pedir_esclarecimento(s.id, 'Qual a quantidade de vergalhões?');
  perform teste.ok(s.status = 'esclarecimento', 'admin pede esclarecimento');
  perform teste.ok(exists (select 1 from public.ocupacoes where origem_id = s.id), 'período continua reservado durante esclarecimento');
end $$;
reset role;
select teste.entrar('sol2'); set role authenticated;
do $$ declare v uuid; begin
  select id into v from public.solicitacoes where data = teste.dia(1) and periodo = 'manha';
  perform teste.erro(format($q$select public.responder_esclarecimento(%L, 'resp')$q$, v), 'Somente o solicitante', 'outro solicitante NÃO responde');
  perform teste.erro(format($q$select public.criar_solicitacao(%L, %L, %L, 'manha', %L, 'desc', 'just')$q$,
    teste.id('cam'), teste.id('obra'), teste.dia(1), teste.id('cat')), 'aguardando esclarecimentos', 'conflito informa o motivo da ocupação');
end $$;
reset role;
select teste.entrar('sol1'); set role authenticated;
do $$ declare s public.solicitacoes; begin
  select * into s from public.solicitacoes where data = teste.dia(1) and periodo = 'manha';
  s := public.responder_esclarecimento(s.id, '2 toneladas');
  perform teste.ok(s.status = 'pendente', 'solicitante responde e volta para análise');
  perform teste.ok((select count(*) from public.solicitacao_historico where solicitacao_id = s.id) = 3, 'histórico registra toda a comunicação');
end $$;
reset role;
select teste.entrar('admin'); set role authenticated;
do $$ declare s public.solicitacoes; begin
  select * into s from public.solicitacoes where data = teste.dia(1) and periodo = 'manha';
  perform teste.erro(format($q$select public.recusar_solicitacao(%L, '')$q$, s.id), 'justificativa', 'recusa sem justificativa bloqueada');
  s := public.recusar_solicitacao(s.id, 'Caminhão reservado para serviço interno');
  perform teste.ok(s.status = 'recusada' and not exists (select 1 from public.ocupacoes where origem_id = s.id), 'recusa libera o período');
end $$;
reset role;
select teste.entrar('sol2'); set role authenticated;
do $$ declare s public.solicitacoes; begin
  s := public.criar_solicitacao(teste.id('cam'), teste.id('obra'), teste.dia(1), 'manha', teste.id('cat'), 'Retirar sobras', 'Limpeza do canteiro');
  perform teste.ok(s.status = 'pendente', 'período liberado pode ser solicitado novamente');
  perform teste.ok(not exists (select 1 from public.solicitacoes where status = 'recusada' and solicitante_id <> auth.uid()), 'recusadas de terceiros não aparecem');
end $$;
reset role;
select teste.entrar('sol1'); set role authenticated;
do $$ begin
  perform teste.ok((select count(*) from public.notificacoes where tipo = 'recusa') = 1, 'solicitante notificado da recusa');
  perform teste.ok((select count(*) from public.solicitacao_historico) >= 4, 'solicitante vê histórico das próprias solicitações');
end $$;
reset role;

\echo '--- 4. Aprovação, bloqueios e manutenção'
select teste.entrar('admin'); set role authenticated;
do $$ declare s public.solicitacoes; v uuid; begin
  select * into s from public.solicitacoes where data = teste.dia(1) and periodo = 'manha' and status = 'pendente';
  s := public.aprovar_solicitacao(s.id, 'alta');
  perform teste.ok(s.status = 'aprovada' and s.prioridade = 'alta', 'admin aprova com prioridade');
  perform teste.erro(format($q$insert into public.bloqueios (caminhao_id, data, periodo, motivo) values (%L, %L, 'dia', 'Feriado local')$q$,
    teste.id('cam'), teste.dia(1)), 'CONFLITO DE AGENDA', 'bloqueio impedido sobre solicitação aprovada');
  insert into public.bloqueios (caminhao_id, data, periodo, motivo) values (teste.id('cam'), teste.dia(3), 'dia', 'Feriado municipal') returning id into v;
  insert into teste.ids values ('bloq', v);
  perform teste.ok((select count(*) from public.ocupacoes where origem_id = v) = 2, 'bloqueio de dia inteiro ocupa manhã e tarde');
  perform teste.erro(format($q$insert into public.bloqueios (caminhao_id, data, periodo, motivo) values (%L, %L, 'manha', '  ')$q$,
    teste.id('cam'), teste.dia(4)), 'motivo', 'bloqueio exige motivo');
  insert into public.atividades_operacionais (caminhao_id, tipo, data, periodo, descricao, empresa)
  values (teste.id('cam'), 'manutencao_preventiva', teste.dia(4), 'manha', 'Troca de óleo', 'Oficina X') returning id into v;
  insert into teste.ids values ('ativ', v);
  perform teste.ok(exists (select 1 from public.ocupacoes where origem_id = v), 'manutenção torna o caminhão indisponível');
end $$;
reset role;
select teste.entrar('sol1'); set role authenticated;
do $$ begin
  perform teste.erro(format($q$select public.criar_solicitacao(%L, %L, %L, 'tarde', %L, 'desc', 'just')$q$,
    teste.id('cam'), teste.id('obra'), teste.dia(3), teste.id('cat')), 'bloqueio administrativo', 'não solicita em dia bloqueado');
  perform teste.erro(format($q$select public.criar_solicitacao(%L, %L, %L, 'manha', %L, 'desc', 'just')$q$,
    teste.id('cam'), teste.id('obra'), teste.dia(4), teste.id('cat')), 'manutenção', 'não solicita durante manutenção');
  perform teste.ok((select count(*) from public.notificacoes where tipo = 'bloqueio') = 1, 'bloqueio notificado aos usuários');
end $$;
reset role;
select teste.entrar('admin'); set role authenticated;
do $$ begin
  perform teste.erro($q$update public.bloqueios set ativo = false where id = teste.id('bloq')$q$, 'motivo da remoção', 'remover bloqueio exige motivo');
  update public.bloqueios set ativo = false, motivo_remocao = 'Feriado transferido' where id = teste.id('bloq');
  perform teste.ok(not exists (select 1 from public.ocupacoes where origem_id = teste.id('bloq')), 'remoção do bloqueio libera a agenda');
  update public.atividades_operacionais set status = 'cancelada' where id = teste.id('ativ');
  perform teste.ok(not exists (select 1 from public.ocupacoes where origem_id = teste.id('ativ')), 'cancelar manutenção libera a agenda');
end $$;
reset role;

\echo '--- 5. Motorista: execução, offline e conclusão administrativa'
-- simula a chegada do dia programado (move a reserva aprovada para hoje)
insert into teste.ids select 'aprov', id from public.solicitacoes where data = teste.dia(1) and periodo = 'manha' and status = 'aprovada';
update public.solicitacoes set data = current_date where id = teste.id('aprov');
select teste.entrar('mot'); set role authenticated;
do $$ declare s public.solicitacoes; begin
  select * into s from public.solicitacoes where id = teste.id('aprov');
  perform teste.ok(s.id is not null, 'motorista vê atividade aprovada');
  perform teste.ok((select count(*) from public.solicitacao_historico) = 0, 'motorista NÃO vê histórico/motivos internos');
  perform teste.ok((select count(*) from public.vw_agenda) > 0, 'motorista vê a agenda consolidada');
  perform teste.erro(format($q$select public.aprovar_solicitacao(%L)$q$, s.id), 'permissão', 'motorista NÃO aprova');
  perform teste.erro(format($q$select public.cancelar_solicitacao(%L, 'x')$q$, s.id), 'permissão', 'motorista NÃO cancela');
  perform teste.erro(format($q$select public.reabrir_solicitacao(%L, 'motivo qualquer')$q$, s.id), 'permissão', 'motorista NÃO desfaz conclusão');
  perform teste.erro(format($q$select public.criar_solicitacao(%L, %L, %L, 'tarde', %L, 'desc', 'just')$q$,
    teste.id('cam'), teste.id('obra'), teste.dia(5), teste.id('cat')), 'permissão', 'motorista NÃO solicita');
  s := public.iniciar_atendimento(s.id);
  perform teste.ok(s.execucao = 'em_atendimento', 'motorista inicia atendimento');
  s := public.finalizar_atendimento(s.id, now() - interval '10 minutes', 'Entregue', true);
  perform teste.ok(s.execucao = 'finalizada' and s.execucao_offline, 'finalização offline sincronizada');
  s := public.finalizar_atendimento(s.id, now(), null, true);
  perform teste.ok(s.execucao = 'finalizada', 'sincronização repetida é idempotente (sem duplicar)');
  perform teste.ok(exists (select 1 from public.ocupacoes where origem_id = s.id), 'finalizar NÃO libera o período sem validação do admin');
end $$;
reset role;
select teste.entrar('admin'); set role authenticated;
do $$ declare s public.solicitacoes; begin
  select * into s from public.solicitacoes where id = teste.id('aprov');
  perform teste.ok(exists (select 1 from public.notificacoes where tipo = 'atendimento_finalizado'), 'admin notificado da finalização');
  s := public.concluir_solicitacao(s.id, 'Validado');
  perform teste.ok(s.status = 'concluida' and not exists (select 1 from public.ocupacoes where origem_id = s.id), 'conclusão administrativa libera o período');
  -- desfazer conclusão (concluída por engano)
  perform teste.erro(format($q$select public.reabrir_solicitacao(%L, '')$q$, s.id), 'motivo', 'desfazer conclusão exige motivo');
  s := public.reabrir_solicitacao(s.id, 'Concluída por engano');
  perform teste.ok(s.status = 'aprovada' and exists (select 1 from public.ocupacoes where origem_id = s.id),
    'desfazer conclusão volta para aprovada e reserva o período de novo');
  perform teste.ok(s.execucao = 'finalizada', 'atendimento finalizado pelo motorista continua finalizado');
  perform teste.ok(exists (select 1 from public.solicitacao_historico where solicitacao_id = s.id and tipo = 'reabertura' and texto like '%Concluída por engano%'),
    'reabertura registrada no histórico com o motivo');
  perform teste.ok(exists (select 1 from public.auditoria where tabela = 'solicitacoes' and registro_id = s.id::text and justificativa like 'Conclusão desfeita%'),
    'reabertura registrada na auditoria');
  reset role;
  perform teste.ok(exists (select 1 from public.notificacoes where tipo = 'reabertura' and usuario_id = s.solicitante_id), 'solicitante notificado da reabertura');
  set role authenticated;
  perform teste.erro(format($q$select public.reabrir_solicitacao(%L, 'de novo')$q$, s.id), 'Somente solicitações concluídas', 'só reabre o que está concluído');
  s := public.concluir_solicitacao(s.id, 'Validado de novo');
  -- período ocupado por outro enquanto estava concluída: reabrir é recusado e nada muda
  insert into public.bloqueios (caminhao_id, data, periodo, motivo) values (s.caminhao_id, s.data, s.periodo, 'Revisão');
  perform teste.erro(format($q$select public.reabrir_solicitacao(%L, 'Concluída por engano')$q$, s.id), 'CONFLITO DE AGENDA',
    'desfazer conclusão é recusado se o período já foi ocupado');
  perform teste.ok((select status from public.solicitacoes where id = s.id) = 'concluida', 'após a recusa a solicitação continua concluída');
  -- cancelamento
  s := public.criar_solicitacao(teste.id('cam'), teste.id('obra'), teste.dia(6), 'manha', teste.id('cat'), 'Desc', 'Just');
  perform public.aprovar_solicitacao(s.id);
  perform teste.erro(format($q$select public.cancelar_solicitacao(%L, '')$q$, s.id), 'motivo', 'cancelamento exige motivo');
  s := public.cancelar_solicitacao(s.id, 'Obra adiada');
  perform teste.ok(s.status = 'cancelada' and not exists (select 1 from public.ocupacoes where origem_id = s.id), 'cancelamento libera o período');
  perform teste.ok(exists (select 1 from public.solicitacao_historico where solicitacao_id = s.id and tipo = 'cancelamento'), 'cancelamento preservado no histórico');
end $$;
reset role;

\echo '--- 6. Diário de Bordo, checklists, abastecimento e ocorrências (sem controle financeiro)'
select teste.entrar('mot'); set role authenticated;
do $$ declare v uuid := gen_random_uuid(); begin
  insert into public.expedientes (id, caminhao_id, motorista_id, inicio_em, km_inicial) values (v, teste.id('cam'), auth.uid(), now(), 1000);
  perform teste.erro(format($q$insert into public.expedientes (id, caminhao_id, motorista_id, inicio_em, km_inicial) values (%L, %L, %L, now(), 1000)$q$,
     gen_random_uuid(), teste.id('cam'), teste.id('sol1')), 'row-level security', 'motorista NÃO registra em nome de outro');
  insert into public.expedientes (id, caminhao_id, motorista_id, inicio_em, km_inicial) values (v, teste.id('cam'), auth.uid(), now(), 1000) on conflict do nothing;
  perform teste.ok((select count(*) from public.expedientes) = 1, 'reenvio offline do mesmo registro não duplica');
  insert into public.checklists (id, expediente_id, caminhao_id, motorista_id, tipo, itens, registrado_em)
  values (gen_random_uuid(), v, teste.id('cam'), auth.uid(), 'abertura',
    '[{"item":"Pneus","resultado":"conforme"},{"item":"Freios","resultado":"irregular","obs":"pedal baixo"}]', now());
  perform teste.ok((select tem_critico from public.checklists limit 1), 'freio irregular marcado como crítico pelo servidor');
  insert into public.abastecimentos (id, caminhao_id, expediente_id, motorista_id, data_hora, km, litros, valor, posto)
  values (gen_random_uuid(), teste.id('cam'), v, auth.uid(), now(), 1050, 80, 520, 'Posto A');
  insert into public.abastecimentos (id, caminhao_id, expediente_id, motorista_id, data_hora, km, litros, posto, observacoes)
  values (gen_random_uuid(), teste.id('cam'), v, auth.uid(), now(), 1060, 20, 'Posto B', 'Sem valor informado');
  perform teste.ok((select count(*) from public.abastecimentos where valor is null and observacoes is not null) = 1, 'abastecimento SEM valor é aceito (valor opcional) e guarda observações');
  perform teste.erro(format($q$insert into public.abastecimentos (id, caminhao_id, motorista_id, data_hora, km, litros) values (%L, %L, auth.uid(), now(), 1070, 5)$q$,
     gen_random_uuid(), teste.id('cam')), 'abastecimentos_posto_obrigatorio', 'novo abastecimento exige o nome do posto');
  perform teste.erro(format($q$insert into public.abastecimentos (id, caminhao_id, motorista_id, data_hora, km, litros, valor, posto) values (%L, %L, auth.uid(), now(), 1070, 5, -1, 'X Posto')$q$,
     gen_random_uuid(), teste.id('cam')), 'abastecimentos_valor_check', 'valor negativo é recusado');
  perform teste.erro($q$select count(*) from public.despesas$q$, 'permission denied', 'motorista NÃO acessa despesas (controle financeiro fica no Sienge)');
  perform teste.erro(format($q$insert into public.anexos (entidade, entidade_id, bucket, caminho, enviado_por) values ('despesa', %L, 'fotos', 'x/y.jpg', auth.uid())$q$, gen_random_uuid()),
     'row-level security', 'motorista NÃO anexa comprovante de despesa');
  insert into public.ocorrencias (id, caminhao_id, motorista_id, tipo, descricao, data_hora) values (gen_random_uuid(), teste.id('cam'), auth.uid(), 'impedimento_acesso', 'Portão fechado', now());
  update public.ocorrencias set status = 'resolvida';
  perform teste.ok((select status from public.ocorrencias limit 1) = 'aberta', 'motorista NÃO resolve ocorrência');
  update public.expedientes set km_final = 1080, fim_em = now(), local_estacionamento = 'estacionamento_masters' where id = v;
  perform teste.ok((select count(*) from public.expedientes where fim_em is not null) = 1, 'motorista encerra expediente');
  update public.expedientes set km_final = 5000 where id = v;
  perform teste.ok((select km_final from public.expedientes where id = v) = 1080, 'expediente encerrado não pode ser alterado pelo motorista');
  perform teste.ok((select count(*) from public.planos_manutencao) = 0 and (select count(*) from public.auditoria) = 0, 'motorista NÃO vê planos nem auditoria');
end $$;
reset role;
select teste.entrar('sol1'); set role authenticated;
do $$ begin
  perform teste.erro(format($q$insert into public.expedientes (id, caminhao_id, motorista_id, inicio_em, km_inicial) values (%L, %L, auth.uid(), now(), 1)$q$,
    gen_random_uuid(), teste.id('cam')), 'row-level security', 'solicitante NÃO usa Diário de Bordo');
  perform teste.erro($q$select count(*) from public.despesas$q$, 'permission denied', 'solicitante NÃO acessa despesas');
end $$;
reset role;
select teste.entrar('admin'); set role authenticated;
do $$ declare r jsonb; begin
  perform teste.ok(exists (select 1 from public.notificacoes where tipo = 'irregularidade'), 'admin alertado da irregularidade crítica');
  perform teste.ok(exists (select 1 from public.notificacoes where tipo = 'ocorrencia'), 'admin notificado da ocorrência');
  perform teste.ok((select km_atual from public.caminhoes where id = teste.id('cam')) = 1080, 'KM do caminhão atualizado');
  perform teste.ok((select count(*) from public.abastecimentos) = 2 and (select sum(valor) from public.abastecimentos) = 520,
    'admin consulta os abastecimentos com o valor registrado');
  reset role;
  perform teste.ok((select count(*) from public.despesas) = 0, 'abastecimento NÃO gera despesa (nenhum lançamento financeiro)');
  perform teste.ok(not exists (select 1 from pg_proc where proname = 'resumo_financeiro'), 'resumo financeiro / custo por km removidos');
  set role authenticated;
  perform teste.erro($q$select count(*) from public.despesas$q$, 'permission denied', 'nem o admin acessa despesas pelo sistema (dados antigos preservados no banco)');
  update public.ocorrencias set status = 'resolvida', resolucao = 'Contato com a obra';
  perform teste.ok((select resolvido_por from public.ocorrencias limit 1) = auth.uid(), 'admin resolve ocorrência (autor pela sessão)');
end $$;
reset role;

\echo '--- 7. Documentos, planos e alertas'
select teste.entrar('admin'); set role authenticated;
do $$ declare n int; v uuid; begin
  insert into public.documentos (caminhao_id, tipo, descricao, validade, visivel_motorista) values (teste.id('cam'), 'crlv', 'CRLV 2026', current_date + 10, true);
  insert into public.documentos (caminhao_id, tipo, descricao, validade) values (teste.id('cam'), 'seguro', 'Apólice', current_date + 200);
  insert into public.planos_manutencao (caminhao_id, descricao, intervalo_km, ultimo_km) values (teste.id('cam'), 'Troca de óleo', 100, 900) returning id into v;
  n := public.gerar_alertas();
  perform teste.ok(n = 2, 'alertas gerados: documento a vencer + manutenção vencida por KM');
  n := public.gerar_alertas();
  perform teste.ok((select count(*) from public.notificacoes where tipo in ('documento','manutencao') and usuario_id = auth.uid()) = 2, 'alertas não se repetem');
  insert into public.atividades_operacionais (caminhao_id, tipo, data, periodo, descricao, plano_id, km_execucao)
  values (teste.id('cam'), 'manutencao_preventiva', teste.dia(7), 'dia', 'Troca de óleo', v, 1080) returning id into v;
  update public.atividades_operacionais set status = 'concluida' where id = v;
  perform teste.ok((select ultimo_km from public.planos_manutencao limit 1) = 1080 and (select situacao from public.vw_planos_manutencao limit 1) <> 'vencida', 'concluir manutenção atualiza o plano preventivo');
end $$;
reset role;
select teste.entrar('mot'); set role authenticated;
do $$ begin
  perform teste.ok((select count(*) from public.documentos) = 1, 'motorista vê só documentos liberados');
end $$;
reset role;

\echo '--- 8. Auditoria, sessões e proteção de administradores'
select teste.entrar('admin'); set role authenticated;
do $$ begin
  perform teste.ok((select count(*) from public.auditoria where tabela = 'solicitacoes') > 0, 'auditoria registra solicitações');
  perform teste.ok(exists (select 1 from public.auditoria where tabela = 'solicitacoes' and justificativa = 'Obra adiada'), 'auditoria guarda justificativa');
  perform teste.ok(not exists (select 1 from public.auditoria where tabela = 'solicitacoes' and usuario_id is null), 'autor da auditoria vem da sessão');
  perform teste.erro($q$delete from public.auditoria$q$, 'permission denied', 'admin NÃO apaga auditoria');
  perform teste.erro($q$update public.auditoria set acao = 'x'$q$, 'permission denied', 'admin NÃO altera auditoria');
  perform teste.erro($q$update public.perfis set usuario = 'outro' where usuario = 'sol1'$q$, 'não pode ser alterado', 'nome de usuário é imutável');
  update public.perfis set ativo = false where usuario = 'admin2';
  perform teste.erro($q$update public.perfis set perfil = 'solicitante' where usuario = 'admin'$q$, 'último administrador', 'último admin ativo protegido');
  perform teste.ok(true, 'admin desativa outro usuário');
end $$;
reset role;
do $$ begin
  begin
    update public.auditoria set acao = 'x';
    raise exception 'FALHOU: auditoria alterada pelo dono do banco';
  exception when others then
    if sqlerrm like 'FALHOU%' then raise; end if;
    raise notice 'ok - auditoria imutável até para o dono do banco';
  end;
end $$;
select teste.entrar('admin2'); set role authenticated;
do $$ begin
  perform teste.ok(public.fn_meu_perfil() is null, 'usuário desativado perde acesso imediatamente');
end $$;
reset role;
-- sessão antiga após troca de senha
update public.perfis set sessoes_invalidadas_em = now() where usuario = 'sol1';
select teste.entrar('sol1', floor(extract(epoch from now() - interval '1 hour'))::bigint); set role authenticated;
do $$ begin
  perform teste.ok(public.fn_meu_perfil() is null and (select count(*) from public.obras) = 0, 'sessão anterior à recuperação de senha é invalidada');
end $$;
reset role;
select teste.entrar('sol1'); set role authenticated;
do $$ begin
  perform teste.ok(public.fn_meu_perfil() = 'solicitante', 'nova sessão funciona normalmente');
  perform teste.erro($q$update public.notificacoes set titulo = 'x'$q$, 'permission denied', 'usuário NÃO altera texto de notificação');
  perform public.marcar_notificacoes_lidas();
  perform teste.ok(not exists (select 1 from public.notificacoes where not lida), 'usuário marca notificações como lidas');
end $$;
reset role;

\echo '--- 9. Primeiro acesso e chave de recuperação (funções do servidor)'
select teste.entrar('sol1'); set role authenticated;
do $$ begin
  perform teste.erro($q$select public.svc_validar_chave_recuperacao('sol1', 'x')$q$, 'permission denied', 'navegador NÃO executa funções de servidor');
end $$;
reset role;
set role service_role;
do $$ declare v uuid; begin
  perform public.svc_definir_codigo_acesso(teste.id('sol2'), 'ABCD-2345-XY', teste.id('admin'), 'cadastro_usuario');
  perform teste.ok(public.svc_validar_codigo_acesso('sol2', 'abcd2345xy') = teste.id('sol2'), 'código de primeiro acesso válido (sem diferenciar hífens/maiúsculas)');
  perform teste.ok(public.svc_validar_codigo_acesso('sol2', 'ERRADO') is null, 'código errado recusado');
  perform teste.ok(public.svc_validar_codigo_acesso('naoexiste', 'ABCD2345XY') is null, 'usuário inexistente: mesma resposta (não revela contas)');
  perform public.svc_gravar_nova_chave(teste.id('sol2'), 'K7QX2-M9P4T-ZR8WV-3HJ6N', 'primeiro_acesso');
  perform teste.ok(public.svc_validar_codigo_acesso('sol2', 'ABCD2345XY') is null, 'código de primeiro acesso deixa de valer após uso');
  perform teste.ok(public.svc_validar_chave_recuperacao('sol2', 'k7qx2m9p4tzr8wv3hj6n') = teste.id('sol2'), 'chave de recuperação válida');
  perform public.svc_gravar_nova_chave(teste.id('sol2'), 'NOVA1-NOVA2-NOVA3-NOVA4', 'recuperacao_senha');
  perform teste.ok(public.svc_validar_chave_recuperacao('sol2', 'K7QX2-M9P4T-ZR8WV-3HJ6N') is null, 'chave anterior invalidada após recuperação');
  perform teste.ok(not exists (select 1 from public.credenciais_acesso where chave_recuperacao_hash like '%NOVA%'), 'somente o hash da chave é armazenado');
  perform teste.ok(exists (select 1 from public.auditoria where acao = 'recuperacao_senha'), 'recuperação registrada na auditoria');
  for i in 1..5 loop perform public.svc_registrar_tentativa('usuario:sol2', 'recuperacao', false); end loop;
  perform teste.ok(public.svc_limite_excedido('usuario:sol2', 'recuperacao', 5, 15), 'limite de tentativas bloqueia força bruta');
  perform public.svc_registrar_tentativa('usuario:sol2', 'recuperacao', true);
  perform teste.ok(not public.svc_limite_excedido('usuario:sol2', 'recuperacao', 5, 15), 'sucesso zera o contador');
  perform teste.erro(format($q$select public.svc_definir_codigo_acesso(%L, 'X', %L, 'redefinicao_acesso', '')$q$, teste.id('sol2'), teste.id('admin')),
     'justificativa', 'redefinição excepcional exige justificativa');
  perform public.svc_definir_codigo_acesso(teste.id('sol2'), 'RESET-1234', teste.id('admin'), 'redefinicao_acesso', 'Identidade confirmada presencialmente com crachá');
  perform teste.ok(public.svc_validar_chave_recuperacao('sol2', 'NOVA1NOVA2NOVA3NOVA4') is null, 'redefinição invalida a chave anterior');
end $$;
reset role;

\echo ''
\echo '--- 9. Importação de obras do Sienge'
select teste.entrar('sol1'); set role authenticated;
do $$ begin
  perform teste.erro($q$select public.importar_obras_sienge('a.xlsx', '[{"acao":"cadastrar","codigo":"900","nome":"Obra X"}]')$q$,
     'não tem permissão', 'solicitante NÃO importa obras do Sienge');
end $$;
reset role;
select teste.entrar('mot'); set role authenticated;
do $$ begin
  perform teste.erro($q$select public.importar_obras_sienge('a.xlsx', '[{"acao":"cadastrar","codigo":"900","nome":"Obra X"}]')$q$,
     'não tem permissão', 'motorista NÃO importa obras do Sienge');
end $$;
reset role;
set role anon;
do $$ begin
  perform teste.erro($q$select public.importar_obras_sienge('a.xlsx', '[]')$q$, 'permission denied', 'visitante NÃO importa obras do Sienge');
end $$;
reset role;
select teste.entrar('admin'); set role authenticated;
do $$
declare r jsonb; v_aud int; v_aud2 int;
begin
  insert into public.obras (nome, responsavel_nome) values ('Residencial Estoril','Engenheiro E');
  select count(*) into v_aud from public.auditoria where acao = 'importacao_obras_sienge';
  r := public.importar_obras_sienge('relacao.xlsx', jsonb_build_array(
    jsonb_build_object('acao','cadastrar','codigo','101','nome','Hospital Santa Clara','cliente','Cliente A','situacao','Em andamento','dados',jsonb_build_object('empresa','Masters','categoria','Obra')),
    jsonb_build_object('acao','cadastrar','codigo','102','nome','Galpão Norte','situacao','Concluída','ativa',false),
    jsonb_build_object('acao','cadastrar','codigo','103','nome','Residencial Estoril'),
    jsonb_build_object('acao','vincular','codigo','55','obra_id',(select id from public.obras where nome='Residencial Estoril'),'cliente','Cliente E'),
    jsonb_build_object('acao','cadastrar','codigo','12A','nome','Código ruim'),
    jsonb_build_object('acao','cadastrar','codigo','101','nome','Repetida')));
  perform teste.ok((r->>'cadastradas')::int = 2 and (r->>'vinculadas')::int = 1 and (r->>'nao_aplicadas')::int = 3,
    'importação: 2 cadastradas, 1 vinculada, 3 recusadas (nome já usado à mão, código inválido, código repetido)');
  perform teste.ok((select origem = 'sienge' and responsavel_nome is null and cliente = 'Cliente A' and ativa and dados_sienge->>'empresa' = 'Masters'
                      from public.obras where codigo_sienge = '101'), 'obra importada entra com dados do Sienge e responsável pendente');
  perform teste.ok((select not ativa from public.obras where codigo_sienge = '102'), 'obra concluída no Sienge pode entrar inativa');
  perform teste.ok((select codigo_sienge = '55' and responsavel_nome = 'Engenheiro E' and origem = 'manual' and cliente = 'Cliente E'
                      from public.obras where nome = 'Residencial Estoril'), 'vincular: obra manual recebe o código sem perder o responsável');
  perform teste.ok(((r->'resultados'->2->>'motivo') ilike '%vincule%'), 'cadastrar com nome de obra manual é recusado com orientação para vincular');
  -- atualizar: vazio nunca apaga; sem diferença é informado
  r := public.importar_obras_sienge('relacao2.xlsx', jsonb_build_array(
    jsonb_build_object('acao','atualizar','codigo','101','cliente','','situacao','Paralisada','dados',jsonb_build_object('categoria','Reforma')),
    jsonb_build_object('acao','atualizar','codigo','102','situacao','Concluída'),
    jsonb_build_object('acao','atualizar','codigo','999','situacao','X')));
  perform teste.ok((r->>'atualizadas')::int = 1, 'atualizar: só a obra com diferença é alterada');
  perform teste.ok((select cliente = 'Cliente A' and situacao_sienge = 'Paralisada' and dados_sienge->>'empresa' = 'Masters'
                      and dados_sienge->>'categoria' = 'Reforma' and ativa from public.obras where codigo_sienge = '101'),
    'atualizar: campo vazio não apaga, extras somam, status no sistema não muda');
  perform teste.ok((r->'resultados'->1->>'motivo') = 'Sem diferenças.' and (r->'resultados'->2->>'motivo') ilike '%não encontrada%',
    'atualizar informa obra sem diferença e código inexistente');
  select count(*) into v_aud2 from public.auditoria where acao = 'importacao_obras_sienge';
  perform teste.ok(v_aud2 = v_aud + 2, 'cada importação fica registrada na auditoria');
  perform teste.ok(exists (select 1 from public.auditoria where tabela = 'obras' and justificativa ilike '%Sienge%relacao.xlsx%'),
    'cada obra alterada fica na auditoria com o nome do arquivo');
  -- regras de nome e responsável
  insert into public.obras (nome, codigo_sienge, origem) values ('Galpão Norte', '104', 'sienge');
  perform teste.ok(true, 'Sienge pode ter duas obras com o mesmo nome e códigos diferentes');
  perform teste.erro($q$insert into public.obras (nome, responsavel_nome) values ('galpão norte', 'Fulano de Tal')$q$, 'Já existe uma obra',
    'obra manual NÃO repete o nome de obra do Sienge');
  perform teste.erro($q$insert into public.obras (nome) values ('Obra sem responsável')$q$, 'obras_responsavel_obrigatorio',
    'obra manual continua exigindo responsável');
  perform teste.erro($q$update public.obras set codigo_sienge = '101' where codigo_sienge = '104'$q$, 'obras_codigo_sienge_unico',
    'código do Sienge não se repete');
end $$;
reset role;

\echo ''
\echo '--- 11. Sábados e domingos'
do $$ declare v uuid; begin   -- terceiro solicitante (sol2 está com primeiro acesso pendente após a redefinição)
  insert into auth.users (email) values ('sol3@caminhaomasters.local') returning id into v;
  insert into public.perfis (id, nome_completo, usuario, perfil, primeiro_acesso_pendente, sessoes_invalidadas_em)
  values (v, 'Solicitante Três', 'sol3', 'solicitante', false, now() - interval '1 hour');
  insert into teste.ids values ('sol3', v);
end $$;
select teste.entrar('sol1'); set role authenticated;
do $$
declare s public.solicitacoes; sab date := teste.sabado() + 7;
begin
  s := public.criar_solicitacao(teste.id('cam'), teste.id('obra'), sab, 'manha', teste.id('cat'), 'Içamento no sábado', 'Obra trabalha no sábado');
  perform teste.ok(s.status = 'pendente' and extract(isodow from s.data) = 6, 'solicitação para SÁBADO aceita');
  insert into teste.ids values ('sab', s.id);
  s := public.criar_solicitacao(teste.id('cam'), teste.id('obra'), sab + 1, 'tarde', teste.id('cat'), 'Içamento no domingo', 'Obra trabalha no domingo');
  perform teste.ok(s.status = 'pendente' and extract(isodow from s.data) = 7, 'solicitação para DOMINGO aceita');
  insert into teste.ids values ('dom', s.id);
  perform teste.ok(exists (select 1 from public.ocupacoes where origem_id = s.id), 'solicitação de domingo reserva o período na agenda');
  perform teste.erro(format($q$select public.criar_solicitacao(%L, %L, %L, 'manha', %L, 'desc', 'just')$q$,
    teste.id('cam'), teste.id('obra'), sab, teste.id('cat')), 'CONFLITO DE AGENDA', 'conflito no sábado continua impedido');
end $$;
reset role;
select teste.entrar('admin'); set role authenticated;
do $$
declare v uuid; sab date := teste.sabado() + 7;
begin
  insert into public.bloqueios (caminhao_id, data, periodo, motivo) values (teste.id('cam'), sab, 'tarde', 'Sem operador no sábado à tarde') returning id into v;
  insert into teste.ids values ('bloq_sab', v);
  perform teste.ok(exists (select 1 from public.ocupacoes where origem_id = v), 'admin BLOQUEIA período de sábado');
  insert into public.bloqueios (caminhao_id, data, periodo, motivo) values (teste.id('cam'), sab + 1, 'manha', 'Domingo sem operação');
  perform teste.ok(true, 'admin bloqueia período de domingo');
  insert into public.atividades_operacionais (caminhao_id, tipo, data, periodo, descricao, empresa)
  values (teste.id('cam'), 'manutencao_preventiva', sab + 7, 'manha', 'Revisão no sábado', 'Oficina X') returning id into v;
  insert into teste.ids values ('ativ_sab', v);
  perform teste.ok(exists (select 1 from public.ocupacoes where origem_id = v), 'manutenção programada em sábado');
  perform public.aprovar_solicitacao(teste.id('sab'));
  perform teste.ok((select status from public.solicitacoes where id = teste.id('sab')) = 'aprovada', 'admin aprova solicitação de sábado');
end $$;
reset role;
select teste.entrar('sol3'); set role authenticated;
do $$ begin
  perform teste.erro(format($q$select public.criar_solicitacao(%L, %L, %L, 'tarde', %L, 'desc', 'just')$q$,
    teste.id('cam'), teste.id('obra'), teste.sabado() + 7, teste.id('cat')), 'bloqueio administrativo', 'sábado bloqueado pelo admin NÃO recebe solicitação');
end $$;
reset role;

\echo ''
\echo '--- 12. Cancelar, desfazer, reabrir e corrigir (com histórico e auditoria)'
-- permissões: solicitante e motorista não fazem reversões administrativas
select teste.entrar('sol3'); set role authenticated;
do $$ begin
  perform teste.erro(format($q$select public.cancelar_solicitacao(%L, 'Não é minha')$q$, teste.id('dom')), 'suas próprias', 'solicitante NÃO cancela solicitação de outro');
  perform teste.erro(format($q$select public.desfazer_cancelamento_solicitacao(%L, 'motivo longo')$q$, teste.id('dom')), 'permissão', 'solicitante NÃO desfaz cancelamento');
  perform teste.erro(format($q$select public.desfazer_aprovacao_solicitacao(%L, 'motivo longo')$q$, teste.id('sab')), 'permissão', 'solicitante NÃO desfaz aprovação');
  perform teste.erro(format($q$select public.restaurar_bloqueio(%L, 'motivo longo')$q$, teste.id('bloq')), 'permissão', 'solicitante NÃO restaura bloqueio');
end $$;
reset role;
select teste.entrar('sol1'); set role authenticated;
do $$ begin
  perform teste.erro(format($q$select public.cancelar_solicitacao(%L, 'Mudou o plano')$q$, teste.id('sab')), 'administrador', 'solicitante NÃO cancela solicitação já aprovada');
  perform public.cancelar_solicitacao(teste.id('dom'), 'Obra adiou o serviço');
  perform teste.ok((select status from public.solicitacoes where id = teste.id('dom')) = 'cancelada'
    and not exists (select 1 from public.ocupacoes where origem_id = teste.id('dom')), 'solicitante cancela a PRÓPRIA pendente e o período é liberado');
end $$;
reset role;
select teste.entrar('mot'); set role authenticated;
do $$ begin
  perform teste.erro(format($q$select public.corrigir_atendimento_solicitacao(%L, 'desfazer_inicio', 'motivo longo')$q$, teste.id('sab')), 'permissão', 'motorista NÃO corrige atendimento');
  perform teste.erro(format($q$select public.reabrir_atividade(%L, 'motivo longo')$q$, teste.id('ativ')), 'permissão', 'motorista NÃO reabre manutenção');
  perform teste.erro(format($q$select public.reabrir_expediente(id, 'motivo longo') from public.expedientes limit 1$q$), 'permissão', 'motorista NÃO reabre expediente');
  perform teste.erro(format($q$select public.anular_registro('abastecimentos', id, true, 'motivo longo') from public.abastecimentos limit 1$q$), 'permissão', 'motorista NÃO anula abastecimento');
  perform teste.erro(format($q$select public.reabrir_ocorrencia(id, 'motivo longo') from public.ocorrencias limit 1$q$), 'permissão', 'motorista NÃO reabre ocorrência');
end $$;
reset role;
select teste.entrar('admin'); set role authenticated;
do $$
declare s public.solicitacoes; a public.atividades_operacionais; b public.bloqueios; v uuid; n int;
begin
  -- solicitações
  perform teste.erro(format($q$select public.desfazer_aprovacao_solicitacao(%L, 'abc')$q$, teste.id('sab')), 'motivo', 'reversão exige motivo (mín. 5 caracteres)');
  s := public.desfazer_aprovacao_solicitacao(teste.id('sab'), 'Aprovada por engano');
  perform teste.ok(s.status = 'pendente' and exists (select 1 from public.ocupacoes where origem_id = s.id), 'desfazer aprovação: volta para análise e mantém o período reservado');
  s := public.aprovar_solicitacao(s.id);
  s := public.cancelar_solicitacao(s.id, 'Cancelada por engano');
  perform teste.ok(not exists (select 1 from public.ocupacoes where origem_id = s.id), 'admin cancela aprovada e libera o período');
  s := public.desfazer_cancelamento_solicitacao(s.id, 'Cancelamento indevido');
  perform teste.ok(s.status = 'aprovada' and exists (select 1 from public.ocupacoes where origem_id = s.id),
    'desfazer cancelamento: volta para APROVADA (situação anterior) e reserva o período de novo');
  s := public.desfazer_cancelamento_solicitacao(teste.id('dom'), 'Obra confirmou o serviço');
  perform teste.ok(s.status = 'pendente', 'desfazer cancelamento de pendente: volta para PENDENTE');
  -- conflito: período ocupado por outra solicitação enquanto estava cancelada
  s := public.cancelar_solicitacao(teste.id('dom'), 'Cancelada de novo');
  reset role; perform teste.entrar('sol3'); set role authenticated;
  perform public.criar_solicitacao(teste.id('cam'), teste.id('obra'), s.data, s.periodo, teste.id('cat'), 'Outro serviço', 'Outra obra');
  reset role; perform teste.entrar('admin'); set role authenticated;
  perform teste.erro(format($q$select public.desfazer_cancelamento_solicitacao(%L, 'Tentativa indevida')$q$, s.id), 'CONFLITO DE AGENDA',
    'desfazer cancelamento é recusado se outro já ocupou o período (sem liberar o caminhão por engano)');
  perform teste.ok((select status from public.solicitacoes where id = s.id) = 'cancelada', 'após o conflito continua cancelada');
  -- recusa
  select id into v from public.solicitacoes where data = s.data and periodo = s.periodo and status = 'pendente';
  s := public.recusar_solicitacao(v, 'Sem equipe');
  s := public.desfazer_recusa_solicitacao(v, 'Recusada por engano');
  perform teste.ok(s.status = 'pendente' and exists (select 1 from public.ocupacoes where origem_id = v), 'desfazer recusa: volta para análise e reserva o período');
  -- atendimento (início/fim marcados por engano)
  reset role; update public.solicitacoes set execucao = 'em_atendimento', execucao_inicio = now() where id = teste.id('sab'); set role authenticated;
  perform teste.erro(format($q$select public.desfazer_aprovacao_solicitacao(%L, 'motivo longo')$q$, teste.id('sab')), 'atendimento já foi iniciado', 'aprovação com atendimento iniciado não é desfeita');
  perform teste.erro(format($q$select public.cancelar_solicitacao(%L, 'motivo longo')$q$, teste.id('sab')), 'atendimento já foi iniciado', 'cancelar com atendimento em andamento é impedido');
  s := public.corrigir_atendimento_solicitacao(teste.id('sab'), 'desfazer_inicio', 'Iniciado por engano');
  perform teste.ok(s.execucao = 'aguardando' and s.execucao_inicio is null, 'desfazer início do atendimento');
  reset role; update public.solicitacoes set execucao = 'finalizada', execucao_inicio = now(), execucao_fim = now() where id = teste.id('sab'); set role authenticated;
  s := public.corrigir_atendimento_solicitacao(teste.id('sab'), 'reabrir', 'Finalizado antes da hora');
  perform teste.ok(s.execucao = 'em_atendimento' and s.execucao_fim is null, 'reabrir atendimento finalizado');
  -- histórico preservado
  select count(*) into n from public.solicitacao_historico where solicitacao_id = teste.id('sab');
  perform teste.ok(n >= 8, format('histórico da solicitação preservado com todos os eventos (%s registros)', n));
  perform teste.ok(exists (select 1 from public.auditoria where tabela = 'solicitacoes' and registro_id = teste.id('sab')::text
    and justificativa like 'Cancelamento desfeito:%' and usuario_id = auth.uid() and valor_anterior ->> 'status' = 'cancelada'),
    'auditoria guarda quem, quando, motivo e valor anterior da reversão');
  perform teste.erro(format($q$delete from public.solicitacao_historico where solicitacao_id = %L$q$, teste.id('sab')), '', 'histórico não pode ser apagado');

  -- manutenções / serviços
  update public.atividades_operacionais set status = 'concluida' where id = teste.id('ativ_sab');
  a := public.reabrir_atividade(teste.id('ativ_sab'), 'Concluída por engano');
  perform teste.ok(a.status = 'programada' and exists (select 1 from public.ocupacoes where origem_id = a.id), 'reabrir manutenção concluída');
  perform teste.erro(format($q$update public.atividades_operacionais set status = 'programada' where id = %L$q$, teste.id('ativ')), 'Desfazer cancelamento',
    'atividade cancelada não volta por edição direta');
  a := public.reabrir_atividade(teste.id('ativ'), 'Cancelada por engano');
  perform teste.ok(a.status = 'programada' and exists (select 1 from public.ocupacoes where origem_id = a.id), 'desfazer cancelamento de manutenção reserva a agenda de novo');
  update public.atividades_operacionais set status = 'cancelada' where id = a.id;
  insert into public.bloqueios (caminhao_id, data, periodo, motivo) values (a.caminhao_id, a.data, a.periodo, 'Outro uso');
  perform teste.erro(format($q$select public.reabrir_atividade(%L, 'Cancelada por engano')$q$, a.id), 'CONFLITO DE AGENDA', 'reabrir manutenção respeita conflitos');

  -- bloqueios
  perform teste.erro(format($q$update public.bloqueios set ativo = true where id = %L$q$, teste.id('bloq')), 'Restaurar bloqueio', 'bloqueio removido não volta por edição direta');
  b := public.restaurar_bloqueio(teste.id('bloq'), 'Removido por engano');
  perform teste.ok(b.ativo and (select count(*) from public.ocupacoes where origem_id = b.id) = 2, 'restaurar bloqueio removido ocupa a agenda de novo');
  perform teste.erro(format($q$select public.restaurar_bloqueio(%L, 'Removido por engano')$q$, teste.id('bloq')), 'já está ativo', 'não restaura bloqueio ativo');

  -- ocorrências
  perform teste.erro($q$update public.ocorrencias set status = 'aberta'$q$, 'Reabrir ocorrência', 'ocorrência resolvida não reabre sem motivo');
  select id into v from public.ocorrencias where status = 'resolvida' limit 1;
  perform public.reabrir_ocorrencia(v, 'Problema voltou a acontecer');
  perform teste.ok((select status = 'aberta' and resolvido_em is null from public.ocorrencias where id = v), 'reabrir ocorrência resolvida');

  -- Diário de Bordo: expediente, abastecimento e checklist
  select id into v from public.expedientes where fim_em is not null order by inicio_em desc limit 1;
  perform public.reabrir_expediente(v, 'Encerrado por engano');
  perform teste.ok((select fim_em is null and km_final is null from public.expedientes where id = v), 'reabrir expediente encerrado por engano');
  perform teste.erro(format($q$select public.reabrir_expediente(%L, 'Encerrado por engano')$q$, v), 'já está aberto', 'não reabre expediente aberto');
  select id into v from public.abastecimentos where valor = 520;
  perform public.corrigir_abastecimento(v, 1050, 85, 'Posto A', 530, 'Litros corrigidos', 'Digitado errado');
  perform teste.ok((select litros = 85 and valor = 530 from public.abastecimentos where id = v), 'corrigir abastecimento');
  perform teste.ok(exists (select 1 from public.auditoria where tabela = 'abastecimentos' and registro_id = v::text and (valor_anterior ->> 'litros')::numeric = 80),
    'valor anterior do abastecimento fica na auditoria');
  perform public.anular_registro('abastecimentos', v, true, 'Lançado em duplicidade');
  perform teste.ok((select anulado_em is not null and anulado_por = auth.uid() from public.abastecimentos where id = v)
    and (select count(*) from public.abastecimentos) = 2, 'anular abastecimento: marcado como anulado, NADA é apagado');
  perform teste.erro(format($q$select public.corrigir_abastecimento(%L, 1, 1, 'x', null, null, 'motivo longo')$q$, v), 'anulado', 'não corrige abastecimento anulado');
  perform public.anular_registro('abastecimentos', v, false, 'Não era duplicado');
  perform teste.ok((select anulado_em is null from public.abastecimentos where id = v), 'desfazer anulação do abastecimento');
  select id into v from public.checklists limit 1;
  perform public.anular_registro('checklists', v, true, 'Checklist do caminhão errado');
  perform teste.ok((select anulado_em is not null from public.checklists where id = v), 'anular checklist registrado por engano');
  perform teste.erro(format($q$select public.anular_registro('perfis', %L, true, 'motivo longo')$q$, v), 'inválido', 'anulação só vale para abastecimentos e checklists');
end $$;
reset role;

\echo ''
\echo '--- 13. Campos obrigatórios e edição de solicitação (só o administrador edita)'
select teste.entrar('sol3'); set role authenticated;
do $$
declare s public.solicitacoes; d date := teste.sabado() + 21;
  q text := 'select public.criar_solicitacao(%L, %L, %L, %L, %L, %L, %L)';
begin
  perform teste.erro(format(q, teste.id('cam'), null, d, 'manha', teste.id('cat'), 'Desc ok', 'Just ok'), 'Selecione a obra', 'sem OBRA: recusado com mensagem específica');
  perform teste.erro(format(q, teste.id('cam'), teste.id('obra'), null, 'manha', teste.id('cat'), 'Desc ok', 'Just ok'), 'data da atividade', 'sem DATA: recusado');
  perform teste.erro(format(q, teste.id('cam'), teste.id('obra'), d, null, teste.id('cat'), 'Desc ok', 'Just ok'), 'período', 'sem PERÍODO: recusado');
  perform teste.erro(format(q, teste.id('cam'), teste.id('obra'), d, 'noite', teste.id('cat'), 'Desc ok', 'Just ok'), 'período', 'período inválido: recusado');
  perform teste.erro(format(q, teste.id('cam'), teste.id('obra'), d, 'manha', null, 'Desc ok', 'Just ok'), 'categoria', 'sem CATEGORIA: recusado');
  perform teste.erro(format(q, teste.id('cam'), teste.id('obra'), d, 'manha', teste.id('cat'), '    ', 'Just ok'), 'Descreva a atividade', 'DESCRIÇÃO só com espaços: recusada');
  perform teste.erro(format(q, teste.id('cam'), teste.id('obra'), d, 'manha', teste.id('cat'), 'ab', 'Just ok'), 'mínimo 3', 'descrição curta demais: recusada');
  perform teste.erro(format(q, teste.id('cam'), teste.id('obra'), d, 'manha', teste.id('cat'), repeat('x', 1001), 'Just ok'), 'máximo 1000', 'descrição longa demais: recusada');
  perform teste.erro(format(q, teste.id('cam'), teste.id('obra'), d, 'manha', teste.id('cat'), 'Desc ok', '   '), 'justificativa', 'JUSTIFICATIVA só com espaços: recusada');
  perform teste.ok((select count(*) from public.solicitacoes where data = d) = 0, 'nenhuma tentativa inválida gravou solicitação');
  s := public.criar_solicitacao(teste.id('cam'), teste.id('obra'), d, 'manha', teste.id('cat'), '  Içar formas  ', ' Concretagem ', '  ', null);
  perform teste.ok(s.solicitante_id = teste.id('sol3') and s.descricao = 'Içar formas' and s.local_especifico is null,
    'solicitante = usuário da sessão; espaços removidos; opcional vazio fica nulo');
  insert into teste.ids values ('ed', s.id);
  perform teste.erro(format($x$select public.editar_solicitacao(%L, %L, %L, 'manha', %L, 'Nova desc', 'Just', null, null, 'Motivo válido')$x$,
    s.id, teste.id('obra'), d, teste.id('cat')), 'permissão', 'solicitante NÃO edita (nem a própria) pela função');
  perform teste.erro(format($x$update public.solicitacoes set descricao = 'alterada' where id = %L$x$, s.id), 'permission denied', 'solicitante NÃO edita pela tabela (requisição direta)');
end $$;
reset role;
select teste.entrar('mot'); set role authenticated;
do $$ begin
  perform teste.erro(format($x$select public.editar_solicitacao(%L, %L, %L, 'manha', %L, 'Nova desc', 'Just', null, null, 'Motivo válido')$x$,
    teste.id('ed'), teste.id('obra'), teste.sabado() + 21, teste.id('cat')), 'permissão', 'motorista NÃO edita pela função');
  perform teste.erro(format($x$update public.solicitacoes set observacoes = 'x' where id = %L$x$, teste.id('ed')), 'permission denied', 'motorista NÃO edita pela tabela');
end $$;
reset role;
select teste.entrar('admin'); set role authenticated;
do $$
declare s public.solicitacoes; s2 public.solicitacoes; d date := teste.sabado() + 21; total int; h text;
begin
  select count(*) into total from public.solicitacoes;
  perform teste.erro(format($x$select public.editar_solicitacao(%L, %L, %L, 'manha', %L, 'Içar formas', 'Concretagem', null, null, '')$x$,
    teste.id('ed'), teste.id('obra'), d, teste.id('cat')), 'motivo', 'edição exige motivo');
  perform teste.erro(format($x$select public.editar_solicitacao(%L, %L, %L, 'manha', %L, 'Içar formas', 'Concretagem', null, null, 'Sem mudança')$x$,
    teste.id('ed'), teste.id('obra'), d, teste.id('cat')), 'Nenhuma informação', 'edição sem mudança é recusada');
  perform teste.erro(format($x$select public.editar_solicitacao(%L, %L, %L, 'manha', %L, '   ', 'Concretagem', null, null, 'Motivo válido')$x$,
    teste.id('ed'), teste.id('obra'), d, teste.id('cat')), 'Descreva a atividade', 'edição não aceita descrição só com espaços');
  perform teste.erro(format($x$select public.editar_solicitacao(%L, %L, %L, 'manha', %L, 'Içar formas', 'Concretagem', null, null, 'Motivo válido')$x$,
    teste.id('ed'), teste.id('obra_inativa'), d, teste.id('cat')), 'inativa', 'edição não troca para obra inativa');
  s := public.editar_solicitacao(teste.id('ed'), teste.id('obra'), d, 'manha', teste.id('cat'), 'Içar formas e escoras', 'Concretagem',
         'Bloco C', 'Levar cintas', 'Informações esquecidas');
  perform teste.ok(s.id = teste.id('ed') and s.descricao = 'Içar formas e escoras' and s.local_especifico = 'Bloco C' and s.status = 'pendente'
    and (select count(*) from public.solicitacoes) = total, 'admin edita o MESMO registro (sem duplicar)');
  select texto into h from public.solicitacao_historico where solicitacao_id = s.id and tipo = 'edicao' order by id desc limit 1;
  perform teste.ok(h like '%Descrição:%Içar formas%Içar formas e escoras%' and h like '%Local na obra:%Bloco C%' and h like '%Motivo: Informações esquecidas%'
    and exists (select 1 from public.solicitacao_historico where solicitacao_id = s.id and tipo = 'edicao' and autor_id = auth.uid()),
    'histórico registra quem editou e o que mudou (de → para)');
  perform teste.ok(exists (select 1 from public.auditoria where tabela = 'solicitacoes' and registro_id = s.id::text and usuario_id = auth.uid()
    and valor_anterior ->> 'descricao' = 'Içar formas' and valor_novo ->> 'descricao' = 'Içar formas e escoras' and justificativa like 'Solicitação editada:%'),
    'auditoria preserva o valor anterior e o novo');
  reset role;
  perform teste.ok(exists (select 1 from public.notificacoes where usuario_id = s.solicitante_id and tipo = 'edicao'), 'solicitante notificado da edição');
  set role authenticated;
  -- aprovada: trocar o período mantendo a aprovação
  s := public.aprovar_solicitacao(s.id);
  s := public.editar_solicitacao(s.id, teste.id('obra'), d, 'tarde', teste.id('cat'), s.descricao, s.justificativa, s.local_especifico, s.observacoes, 'Obra pediu a tarde');
  perform teste.ok(s.status = 'aprovada' and exists (select 1 from public.ocupacoes where origem_id = s.id and periodo = 'tarde')
    and not exists (select 1 from public.ocupacoes where origem_id = s.id and periodo = 'manha'), 'troca de período move a reserva na agenda (aprovação mantida)');
  perform teste.ok((select texto like '%aprovação mantida%' from public.solicitacao_historico where solicitacao_id = s.id and tipo = 'edicao' order by id desc limit 1),
    'histórico informa que o administrador validou a alteração');
  -- conflito: outro pedido ocupa a manhã; voltar para a manhã é recusado e nada muda
  s2 := public.criar_solicitacao(teste.id('cam'), teste.id('obra'), d, 'manha', teste.id('cat'), 'Outro serviço', 'Outra necessidade');
  perform teste.erro(format($x$select public.editar_solicitacao(%L, %L, %L, 'manha', %L, %L, %L, null, null, 'Tentativa com conflito')$x$,
    s.id, teste.id('obra'), d, teste.id('cat'), s.descricao, s.justificativa), 'CONFLITO DE AGENDA', 'edição que causaria conflito é recusada');
  perform teste.ok((select periodo from public.solicitacoes where id = s.id) = 'tarde' and (select count(*) from public.ocupacoes where data = d) = 2,
    'após a recusa nada mudou (sem duplicidade na agenda)');
  -- aprovada com mudança de data e pedido de nova análise
  s := public.editar_solicitacao(s.id, teste.id('obra'), d + 1, 'tarde', teste.id('cat'), s.descricao, s.justificativa, s.local_especifico, s.observacoes, 'Mudança de data', true);
  perform teste.ok(s.status = 'pendente' and s.decidido_por is null and exists (select 1 from public.ocupacoes where origem_id = s.id and data = d + 1),
    'aprovada com nova data pode voltar para análise (nova validação)');
  -- concluída: textos podem ser corrigidos; data não
  s2 := public.aprovar_solicitacao(s2.id); s2 := public.concluir_solicitacao(s2.id, null);
  perform teste.erro(format($x$select public.editar_solicitacao(%L, %L, %L, 'tarde', %L, %L, %L, null, null, 'Mudar data')$x$,
    s2.id, teste.id('obra'), d + 2, teste.id('cat'), s2.descricao, s2.justificativa), 'só podem ser alterados', 'data de solicitação concluída não muda');
  s2 := public.editar_solicitacao(s2.id, teste.id('obra'), s2.data, s2.periodo, teste.id('cat'), s2.descricao, s2.justificativa, null, 'Entregue no portão 2', 'Complemento');
  perform teste.ok(s2.status = 'concluida' and s2.observacoes = 'Entregue no portão 2' and not exists (select 1 from public.ocupacoes where origem_id = s2.id),
    'concluída: observação corrigida sem voltar a ocupar a agenda');
end $$;
reset role;

\echo ''
\echo '--- 14. Última hora: mesmo dia e mesmo período (inclusive depois de começar)'
select teste.entrar('sol3'); set role authenticated;
do $$
declare s public.solicitacoes; p text; d date := public.fn_hoje_local(); feito boolean := false; agora text := to_char(now() at time zone public.fn_fuso(), 'HH24:MI');
begin
  perform teste.erro(format($q$select public.criar_solicitacao(%L, %L, %L, 'manha', %L, 'desc ok', 'just ok')$q$,
    teste.id('cam'), teste.id('obra'), d - 1, teste.id('cat')), 'já terminou', 'período de ontem: recusado (já terminou)');
  foreach p in array array['manha','tarde'] loop
    if public.fn_fim_periodo(d, p) > now() and not exists (select 1 from public.ocupacoes where caminhao_id = teste.id('cam') and data = d and periodo = p) then
      s := public.criar_solicitacao(teste.id('cam'), teste.id('obra'), d, p, teste.id('cat'), 'Demanda urgente do dia', 'Surgiu durante o expediente');
      perform teste.ok(s.status = 'pendente' and s.ultima_hora,
        format('às %s: solicitação para HOJE (%s%s) aceita, pendente e marcada como última hora', agora, p,
               case when public.fn_inicio_periodo(d, p) <= now() then ', período JÁ INICIADO' else '' end));
      insert into teste.ids values ('hoje', s.id); feito := true; exit;
    elsif public.fn_fim_periodo(d, p) <= now() then
      perform teste.erro(format($q$select public.criar_solicitacao(%L, %L, %L, %L, %L, 'desc ok', 'just ok')$q$,
        teste.id('cam'), teste.id('obra'), d, p, teste.id('cat')), 'já terminou', format('às %s: %s de hoje já terminou e é recusado', agora, p));
    end if;
  end loop;
  if not feito then perform teste.ok(true, format('às %s não há período livre em aberto hoje (caso coberto pelos testes de horário fixo)', agora)); end if;
end $$;
reset role;
select teste.entrar('admin'); set role authenticated;
do $$
declare s public.solicitacoes; v uuid := teste.id('hoje'); n int;
begin
  if v is null then perform teste.ok(true, 'sem solicitação de hoje para aprovar nesta execução'); return; end if;
  -- disponibilidade: o período de hoje está reservado; outra solicitação para ele é recusada com o conflito descrito
  select * into s from public.solicitacoes where id = v;
  perform teste.erro(format($q$select public.criar_solicitacao(%L, %L, %L, %L, %L, 'Outra urgência', 'Outro motivo')$q$,
    teste.id('cam'), teste.id('obra'), s.data, s.periodo, teste.id('cat')), 'CONFLITO DE AGENDA', 'conflito real continua identificado (mesmo dia e período)');
  s := public.aprovar_solicitacao(v);
  perform teste.ok(s.status = 'aprovada', 'administrador APROVA a solicitação de última hora (período em andamento)');
  select count(*) into n from public.ocupacoes where caminhao_id = s.caminhao_id and data = s.data and periodo = s.periodo;
  perform teste.ok(n = 1, 'uma única reserva no período (sem duplicidade nem sobreposição)');
  perform teste.ok((select count(*) from public.solicitacao_historico where solicitacao_id = v and tipo in ('criacao','aprovacao')) = 2
    and (select texto from public.solicitacao_historico where solicitacao_id = v and tipo = 'criacao') = 'Solicitação de última hora criada.',
    'histórico registra criação (última hora) e aprovação');
  reset role;
  perform teste.ok(exists (select 1 from public.notificacoes where tipo = 'programacao' and titulo like 'Atividade para HOJE%'), 'motorista avisado: atividade para HOJE');
  set role authenticated;
end $$;
reset role;

-- horários fixos (independe da hora em que o teste roda): ajusta o fuso da configuração
-- para que a hora local "agora" seja a desejada, testa e restaura o fuso original
create or replace function teste.fuso_com_hora(h_min numeric, h_max numeric) returns text language plpgsql as $$
declare o int; tz text; h numeric;
begin
  for o in -12..14 loop
    tz := case when o >= 0 then 'Etc/GMT-' || o else 'Etc/GMT+' || (-o) end;
    h := extract(hour from now() at time zone tz) + extract(minute from now() at time zone tz) / 60.0;
    if h >= h_min and h < h_max then return tz; end if;
  end loop;
  return null;
end $$;
do $$
declare
  casos text[][] := array[['8','10','manha','aceita','08h pedindo a MANHÃ do mesmo dia (período já iniciado)'],
                          ['11','12','tarde','aceita','11h pedindo a TARDE do mesmo dia'],
                          ['14','16','tarde','aceita','14h pedindo a TARDE do mesmo dia (período já iniciado)'],
                          ['12.25','12.75','manha','recusa','12h30 pedindo a MANHÃ do mesmo dia (já terminou)']];
  c text[]; tz text; fuso_orig text; d date; s public.solicitacoes; i int; cam uuid;
begin
  -- caminhão só destes casos, para a agenda do dia estar livre
  insert into public.caminhoes (nome, placa, marca_modelo, responsavel_nome) values ('Munck Teste Hora','HOR4A00','Teste','Responsável Teste') returning id into cam;
  select fuso_horario into fuso_orig from public.configuracoes where id = 1;
  for i in 1..array_length(casos, 1) loop
    c := array[casos[i][1], casos[i][2], casos[i][3], casos[i][4], casos[i][5]];
    tz := teste.fuso_com_hora(c[1]::numeric, c[2]::numeric);
    update public.configuracoes set fuso_horario = tz where id = 1;
    d := public.fn_hoje_local();
    perform set_config('request.jwt.claims', json_build_object('sub', teste.id('sol3'), 'role', 'authenticated',
      'iat', floor(extract(epoch from now()))::bigint)::text, true);
    if exists (select 1 from public.ocupacoes where caminhao_id = cam and data = d and periodo = c[3]) then
      perform teste.ok(true, 'às ' || c[5] || ': período já ocupado por outro teste (pulado)'); continue;
    end if;
    set local role authenticated;
    if c[4] = 'aceita' then
      s := public.criar_solicitacao(cam, teste.id('obra'), d, c[3], teste.id('cat'), 'Urgência ' || i, 'Demanda do dia');
      perform teste.ok(s.status = 'pendente' and s.ultima_hora, 'às ' || c[5] || ': ACEITA (pendente, última hora)');
      reset role;
      update public.solicitacoes set status = 'cancelada' where id = s.id;   -- libera o período para os próximos casos
    else
      perform teste.erro(format($q$select public.criar_solicitacao(%L, %L, %L, %L, %L, 'desc ok', 'just ok')$q$,
        cam, teste.id('obra'), d, c[3], teste.id('cat')), 'já terminou', 'às ' || c[5] || ': RECUSADA');
      reset role;
    end if;
  end loop;
  update public.configuracoes set fuso_horario = fuso_orig where id = 1;
  update public.caminhoes set ativo = false where id = cam;
end $$;
reset role;

\echo ''
\echo '--- 10. Usuários: arquivar, reativar e excluir preservando o histórico'
-- As funções svc_* são chamadas pela Edge Function "usuarios" (chave do servidor).
set role authenticated;
select teste.entrar('admin');
do $$ begin
  perform teste.erro(format($q$select public.svc_excluir_usuario(%L, %L, 'x')$q$, teste.id('sol2'), teste.id('admin')), 'permission denied',
    'navegador NÃO chama a exclusão diretamente (só o servidor)');
  perform teste.erro(format($q$select public.svc_arquivar_usuario(%L, %L, true, 'x')$q$, teste.id('sol2'), teste.id('admin')), 'permission denied',
    'navegador NÃO chama o arquivamento diretamente');
end $$;
reset role;
do $$
declare r jsonb; v_novo uuid; n_aud int;
begin
  -- usuário SEM histórico: excluído de verdade
  insert into auth.users (email) values ('temporario@caminhaomasters.local') returning id into v_novo;
  insert into public.perfis (id, nome_completo, usuario, perfil, primeiro_acesso_pendente) values (v_novo, 'Usuário Temporário', 'temporario', 'solicitante', true);
  insert into public.notificacoes (usuario_id, titulo) values (v_novo, 'Bem-vindo');
  r := public.svc_excluir_usuario(v_novo, teste.id('admin'), 'Cadastrado por engano');
  perform teste.ok(r->>'modo' = 'removido' and not exists (select 1 from public.perfis where id = v_novo),
    'excluir usuário sem histórico apaga o cadastro');
  perform teste.ok(exists (select 1 from public.auditoria where acao = 'exclusao_usuario' and registro_id = v_novo::text
      and usuario_id = teste.id('admin') and valor_novo->>'usuario' = 'temporario' and justificativa = 'Cadastrado por engano'),
    'exclusão registrada na auditoria (administrador, usuário afetado, data e hora)');
  -- usuário COM histórico (motorista tem expediente, checklist, abastecimentos, ocorrência)
  r := public.svc_excluir_usuario(teste.id('mot'), teste.id('admin'), 'Desligado da empresa');
  perform teste.ok(r->>'modo' = 'historico' and (r->'vinculos'->>'total')::int > 0, 'excluir usuário com histórico mantém o registro histórico');
  perform teste.ok((select not ativo and excluido_em is not null and arquivado_em is not null and nome_completo = 'Motorista Teste'
      and usuario_original = 'mot' and usuario like 'excluido-%' from public.perfis where id = teste.id('mot')),
    'nome preservado, acesso removido e nome de usuário liberado');
  perform teste.ok((select count(*) from public.expedientes where motorista_id = teste.id('mot')) = 1
      and (select count(*) from public.abastecimentos where motorista_id = teste.id('mot')) = 2
      and (select count(*) from public.ocorrencias where motorista_id = teste.id('mot')) = 1,
    'expedientes, abastecimentos e ocorrências do usuário excluído continuam no histórico');
  perform teste.ok((select p.nome_completo from public.abastecimentos a join public.perfis p on p.id = a.motorista_id limit 1) = 'Motorista Teste',
    'registros antigos continuam mostrando o nome do funcionário');
  perform teste.ok(not exists (select 1 from public.credenciais_acesso where usuario_id = teste.id('mot'))
      and not exists (select 1 from public.notificacoes where usuario_id = teste.id('mot')), 'senha/chave e notificações pessoais removidas');
  perform teste.erro(format($q$select public.svc_excluir_usuario(%L, %L, 'x')$q$, teste.id('mot'), teste.id('admin')), 'já foi excluído', 'não exclui duas vezes');
  perform teste.erro(format($q$select public.svc_arquivar_usuario(%L, %L, false, 'x')$q$, teste.id('mot'), teste.id('admin')), 'excluído',
    'usuário excluído NÃO pode ser reativado');
  perform teste.erro(format($q$update public.perfis set ativo = true where id = %L$q$, teste.id('mot')), 'histórico', 'registro histórico não pode ser editado');
  -- o nome de usuário antigo fica livre para um novo cadastro
  insert into auth.users (email) values ('mot2@caminhaomasters.local') returning id into v_novo;
  insert into public.perfis (id, nome_completo, usuario, perfil) values (v_novo, 'Novo Motorista', 'mot', 'motorista');
  perform teste.ok(true, 'nome de usuário do excluído pode ser reutilizado');
  -- proteções
  perform teste.erro(format($q$select public.svc_excluir_usuario(%L, %L, 'x')$q$, teste.id('admin'), teste.id('admin')), 'próprio', 'administrador NÃO exclui a si mesmo');
  update public.perfis set ativo = false where id = teste.id('admin2');
  perform teste.erro(format($q$select public.svc_excluir_usuario(%L, %L, 'x')$q$, teste.id('admin'), teste.id('admin2')), 'último administrador',
    'NÃO exclui o último administrador ativo');
  perform teste.erro(format($q$delete from public.perfis where id = %L$q$, teste.id('admin')), 'último administrador', 'banco protege o último administrador também contra exclusão direta');
  update public.perfis set ativo = true where id = teste.id('admin2');
  -- arquivar e reativar
  perform public.svc_arquivar_usuario(teste.id('sol2'), teste.id('admin'), true, 'Saiu da obra');
  perform teste.ok((select not ativo and arquivado_em is not null and arquivado_por = teste.id('admin') from public.perfis where id = teste.id('sol2')),
    'arquivar retira o acesso e marca como arquivado');
  perform teste.erro(format($q$update public.perfis set ativo = true where id = %L$q$, teste.id('sol2')), 'Reativar', 'arquivado não volta a ficar ativo sem “Reativar”');
  perform public.svc_arquivar_usuario(teste.id('sol2'), teste.id('admin'), false, null);
  perform teste.ok((select ativo and arquivado_em is null from public.perfis where id = teste.id('sol2')), 'reativar devolve o acesso e tira do arquivo');
  perform teste.erro(format($q$select public.svc_arquivar_usuario(%L, %L, true, 'x')$q$, teste.id('admin'), teste.id('admin')), 'próprio', 'administrador NÃO arquiva a si mesmo');
  select count(*) into n_aud from public.auditoria where acao in ('arquivamento_usuario','reativacao_usuario');
  perform teste.ok(n_aud = 2, 'arquivar e reativar ficam na auditoria');
end $$;

\echo ''
\echo '=== TODOS OS TESTES DO BANCO PASSARAM ==='
