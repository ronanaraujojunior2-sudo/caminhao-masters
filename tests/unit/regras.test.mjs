import { test } from 'node:test';
import assert from 'node:assert/strict';
import * as R from '../../web/js/lib/regras.js';

// Agora fixo: quarta-feira 19/11/2026 08:00 em Manaus (12:00 UTC)
const AGORA = Date.UTC(2026, 10, 19, 12, 0, 0);
const cfg = (modo, horas = 24) => ({ antecedencia_modo: modo, antecedencia_horas: horas });

test('todos os dias são agendáveis (inclusive sábado e domingo)', () => {
  assert.equal(R.ehDiaUtil('2026-11-21'), true);  // sábado
  assert.equal(R.ehDiaUtil('2026-11-22'), true);  // domingo
  assert.equal(R.ehFimDeSemana('2026-11-21'), true);
  assert.equal(R.ehFimDeSemana('2026-11-23'), false);
  assert.equal(R.proximoDiaUtil('2026-11-20'), '2026-11-21'); // sexta -> sábado
});

test('semana tem 7 dias, de DOMINGO a SÁBADO', () => {
  const sem = ['2026-11-15','2026-11-16','2026-11-17','2026-11-18','2026-11-19','2026-11-20','2026-11-21'];
  assert.deepEqual(R.diasDaSemana('2026-11-15'), sem);   // domingo é o primeiro dia
  assert.deepEqual(R.diasDaSemana('2026-11-19'), sem);
  assert.deepEqual(R.diasDaSemana('2026-11-21'), sem);   // sábado é o último dia
  assert.equal(R.inicioDaSemana('2026-11-22'), '2026-11-22'); // o domingo seguinte já é outra semana
  assert.equal(R.diaSemana(R.inicioDaSemana('2026-12-03')), 0);
});

test('mês mostra todos os dias, inclusive fins de semana', () => {
  const sem = R.semanasDoMes('2026-11-10');
  const dias = sem.flat().filter((d) => !d.foraDoMes).map((d) => d.data);
  assert.equal(dias.length, 30);
  assert.equal(dias[0], '2026-11-01');
  assert.equal(dias.at(-1), '2026-11-30');
  assert.ok(sem.every((s) => s.length === 7 && R.diaSemana(s[0].data) === 0 && R.diaSemana(s[6].data) === 6));
  assert.equal(sem[0][0].data, '2026-11-01');   // 01/11/2026 é domingo: primeira coluna
});

test('início do período no fuso de Manaus', () => {
  assert.equal(R.inicioPeriodoMs('2026-11-20', 'manha'), Date.UTC(2026, 10, 20, 11, 0));
  assert.equal(R.inicioPeriodoMs('2026-11-20', 'tarde'), Date.UTC(2026, 10, 20, 17, 0));
  assert.equal(R.hojeNoFuso(Date.UTC(2026, 10, 20, 2, 0)), '2026-11-19'); // 22h do dia 19 em Manaus
});

// hora local de Manaus (UTC-4) em 19/11/2026
const H = (h, m = 0) => Date.UTC(2026, 10, 19, h + 4, m);

test('última hora: mesmo dia e mesmo período são ACEITOS até o fim do período', () => {
  const c = cfg('proximo_dia_util');
  assert.equal(R.validarAgendamento({ data: '2026-11-19', periodo: 'manha', config: c, agoraMs: H(8) }), null);   // 8h → manhã (já iniciada)
  assert.equal(R.validarAgendamento({ data: '2026-11-19', periodo: 'tarde', config: c, agoraMs: H(11) }), null);  // 11h → tarde
  assert.equal(R.validarAgendamento({ data: '2026-11-19', periodo: 'tarde', config: c, agoraMs: H(14) }), null);  // 14h → tarde (já iniciada)
  assert.equal(R.validarAgendamento({ data: '2026-11-19', periodo: 'manha', config: c, agoraMs: H(11, 59) }), null);
  assert.match(R.validarAgendamento({ data: '2026-11-19', periodo: 'manha', config: c, agoraMs: H(12) }), /já terminou/);   // manhã acabou
  assert.match(R.validarAgendamento({ data: '2026-11-19', periodo: 'tarde', config: c, agoraMs: H(17) }), /já terminou/);
  assert.match(R.validarAgendamento({ data: '2026-11-18', periodo: 'tarde', config: c, agoraMs: H(8) }), /já terminou/);
  for (const modo of ['24h', '48h', 'personalizado']) {   // a antecedência configurada não impede mais
    assert.equal(R.validarAgendamento({ data: '2026-11-19', periodo: 'tarde', config: cfg(modo, 720), agoraMs: H(14) }), null);
  }
  assert.ok(R.periodoEmAndamento('2026-11-19', 'manha', H(8)) && !R.periodoEmAndamento('2026-11-19', 'tarde', H(8)));
});

test('marca de última hora segue o prazo recomendado', () => {
  assert.equal(R.ehUltimaHora({ data: '2026-11-19', periodo: 'manha', config: cfg('proximo_dia_util'), agoraMs: H(8) }), true);
  assert.equal(R.ehUltimaHora({ data: '2026-11-20', periodo: 'manha', config: cfg('proximo_dia_util'), agoraMs: H(8) }), false);
  assert.equal(R.ehUltimaHora({ data: '2026-11-20', periodo: 'manha', config: cfg('24h'), agoraMs: H(8) }), true);    // faltam 23 h
  assert.equal(R.ehUltimaHora({ data: '2026-11-20', periodo: 'tarde', config: cfg('24h'), agoraMs: H(8) }), false);   // faltam 29 h
  assert.equal(R.ehUltimaHora({ data: '2026-11-21', periodo: 'manha', config: cfg('personalizado', 72), agoraMs: H(8) }), true);   // faltam 71 h
  assert.equal(R.ehUltimaHora({ data: '2026-11-23', periodo: 'manha', config: cfg('personalizado', 72), agoraMs: H(8) }), false);  // faltam 95 h
});

test('primeira data permitida: hoje enquanto a tarde não terminou', () => {
  assert.equal(R.primeiraDataPermitida({ agoraMs: H(8) }), '2026-11-19');
  assert.equal(R.primeiraDataPermitida({ agoraMs: H(16, 59) }), '2026-11-19');
  assert.equal(R.primeiraDataPermitida({ agoraMs: H(17) }), '2026-11-20');
});

test('grade e filtros da agenda', () => {
  const itens = [
    { data: '2026-11-20', periodo: 'manha', situacao: 'agendado', obra_id: 'A', categoria: 'Outros' },
    { data: '2026-11-20', periodo: 'tarde', situacao: 'bloqueado' },
  ];
  const g = R.montarGrade(['2026-11-20', '2026-11-23'], itens);
  assert.equal(g['2026-11-20'].manha.situacao, 'agendado');
  assert.equal(g['2026-11-23'].tarde, null);
  assert.equal(R.filtrarItens(itens, { obra: 'A' }).length, 1);
  assert.equal(R.filtrarItens(itens, { situacao: 'bloqueado' }).length, 1);
  assert.equal(R.filtrarItens(itens, { periodo: 'tarde', situacao: 'agendado' }).length, 0);
});

test('divergência de materiais e situação de documentos', () => {
  assert.equal(R.diferencaMateriais(10, 8.5), -1.5);
  assert.equal(R.diferencaMateriais('', 3), null);
  assert.equal(R.situacaoDocumento('2026-11-01', '2026-11-19').codigo, 'vencido');
  assert.equal(R.situacaoDocumento('2026-12-01', '2026-11-19').rotulo, 'Vence em 12 dia(s)');
  assert.equal(R.situacaoDocumento('2027-06-01', '2026-11-19').codigo, 'valido');
});

test('validação de senha e de nome de usuário', () => {
  assert.ok(R.validarSenha('abc'));
  assert.ok(R.validarSenha('abcdefgh'));
  assert.equal(R.validarSenha('caminhao2026'), null);
  assert.equal(R.validarUsuario('joao.silva'), null);
  assert.ok(R.validarUsuario('João Silva'));
  assert.ok(R.validarUsuario('ab'));
});

test('paginação padrão das tabelas', async () => {
  const { paginar, paginacaoHTML } = await import('../../web/js/ui.js');
  const lista = Array.from({ length: 60 }, (_, i) => i);
  const p0 = paginar(lista, 0);
  assert.equal(p0.itens.length, 25); assert.equal(p0.paginas, 3); assert.equal(p0.inicio, 1); assert.equal(p0.fim, 25);
  const p2 = paginar(lista, 2);
  assert.deepEqual([p2.itens[0], p2.itens.length, p2.desloc], [50, 10, 50]);
  assert.equal(paginar(lista, 99).pagina, 2);          // página além do fim volta para a última
  assert.equal(paginar([], 0).total, 0);
  assert.match(paginacaoHTML(p0), /Página 1 de 3/);
  assert.match(paginacaoHTML(p0), /data-pagina="-1" disabled/);
  assert.equal(paginacaoHTML(paginar([1, 2], 0)), '<p class="pag-info">2 registro(s)</p>');
});

test('campos obrigatórios da solicitação (espaços não contam)', () => {
  const ok = { obra_id: 'o1', data: '2026-12-10', periodo: 'manha', categoria_id: 'c1', descricao: 'Içar formas', justificativa: 'Concretagem' };
  assert.deepEqual(R.validarCamposSolicitacao(ok), {});
  for (const campo of ['obra_id', 'data', 'periodo', 'categoria_id', 'descricao', 'justificativa']) {
    const e = R.validarCamposSolicitacao({ ...ok, [campo]: '   ' });
    assert.deepEqual(Object.keys(e), [campo], `campo ${campo} vazio deveria ser apontado`);
  }
  assert.match(R.validarCamposSolicitacao({ ...ok, periodo: 'noite' }).periodo, /manhã ou tarde/);
  assert.match(R.validarCamposSolicitacao({ ...ok, descricao: 'ab' }).descricao, /mínimo 3/);
  assert.match(R.validarCamposSolicitacao({ ...ok, justificativa: 'x'.repeat(1001) }).justificativa, /máximo 1000/);
  assert.match(R.validarCamposSolicitacao({ ...ok, local_especifico: 'x'.repeat(201) }).local_especifico, /200/);
  assert.equal(Object.keys(R.validarCamposSolicitacao({})).length, 6);
});
