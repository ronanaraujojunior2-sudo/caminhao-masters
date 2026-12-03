// BLOQUEIOS DE AGENDA (manhã, tarde ou dia inteiro; sempre com motivo)
import { sb, q, estado, caminhaoAtual, msgErro, offsetFuso } from '../api.js';
import { esc, fmtData, fmtPeriodo, fmtDataHora, opcoes, vazio, carregando, janela, aviso, pedirTexto, camposHTML } from '../ui.js';
import { paginar, paginacaoHTML } from '../ui.js';
import { hojeNoFuso, somarDias, diaSemana } from '../lib/regras.js';

const DIAS = [[1, 'Seg'], [2, 'Ter'], [3, 'Qua'], [4, 'Qui'], [5, 'Sex'], [6, 'Sáb'], [0, 'Dom']];
import { aoMudarAgenda } from '../sync.js';

export async function render(el) {
  const cam = caminhaoAtual();
  if (!cam) { el.innerHTML = `<h1>Bloqueios</h1>${vazio('Cadastre um caminhão primeiro.')}`; return; }
  let verAntigos = false;
  el.innerHTML = `<div class="cabecalho"><h1>Bloqueios da agenda</h1><div class="acoes"><button class="btn btn-pri" id="novo">+ Novo bloqueio</button></div></div>
    <div class="alerta alerta-info">Use para dias em que o caminhão não poderá atender (feriado, fim de semana sem operação, uso interno etc.).
    Sábados e domingos ficam disponíveis para solicitação, a não ser que sejam bloqueados aqui. Não é possível bloquear um período
    com solicitação pendente ou aprovada — resolva o conflito antes. Para manutenção, lavagem e serviços, use <a href="#/manutencoes">Manutenções</a>.</div>
    <label class="check"><input type="checkbox" id="antigos"> Mostrar bloqueios passados e removidos</label>
    <div id="lista">${carregando()}</div>`;
  let pagina = 0;
  async function carregar(manter) {
    if (!manter) pagina = 0;
    let c = sb.from('bloqueios').select('*, autor:perfis!bloqueios_criado_por_fkey(nome_completo)').eq('caminhao_id', cam.id).order('data', { ascending: !verAntigos });
    if (!verAntigos) c = c.eq('ativo', true).gte('data', hojeNoFuso(Date.now(), offsetFuso()));
    const dados = await q(c.limit(1000));
    const pg = paginar(dados, pagina);
    el.querySelector('#lista').innerHTML = dados.length ? `<div class="tabela-rolagem"><table class="tabela responsiva"><thead><tr><th>Data</th><th>Período</th><th>Motivo</th><th>Criado por</th><th>Situação</th><th></th></tr></thead><tbody>
      ${pg.itens.map((b) => `<tr><td data-r="Data">${fmtData(b.data)}</td><td data-r="Período">${esc(fmtPeriodo(b.periodo))}</td><td data-r="Motivo">${esc(b.motivo)}</td>
      <td data-r="Criado por">${esc(b.autor?.nome_completo || '—')}<br><small>${fmtDataHora(b.criado_em)}</small></td>
      <td data-r="Situação">${b.ativo ? '<span class="badge sit-bloqueado">Ativo</span>' : `<span class="badge st-cancelada">Removido</span><br><small>${esc(b.motivo_remocao || '')}</small>`}</td>
      <td>${b.ativo ? `<button class="btn btn-sm btn-sec" data-remover="${b.id}">Remover</button>`
        : b.data >= hojeNoFuso(Date.now(), offsetFuso()) ? `<button class="btn btn-sm btn-sec" data-restaurar="${b.id}">Restaurar bloqueio</button>` : ''}</td></tr>`).join('')}</tbody></table></div>${paginacaoHTML(pg)}` : vazio('Nenhum bloqueio ativo.');
  }
  el.querySelector('#antigos').onchange = (e) => { verAntigos = e.target.checked; carregar(); };
  el.addEventListener('click', async (e) => {
    const pb = e.target.closest('[data-pagina]');
    if (pb) { pagina = Number(pb.dataset.pagina); return carregar(true); }
    if (e.target.id === 'novo') {
      const hoje = hojeNoFuso(Date.now(), offsetFuso());
      const r = await janela({
        titulo: 'Novo bloqueio',
        corpo: `<form>${camposHTML([
          { n: 'data', t: 'Data (ou primeiro dia)', tipo: 'date', obr: true, attrs: `min="${hoje}"` },
          { n: 'ate', t: 'Repetir até (opcional)', tipo: 'date', attrs: `min="${hoje}"`, ajuda: 'Preencha para bloquear vários dias de uma vez, por exemplo todos os sábados e domingos de um mês.' },
        ])}<div class="campo"><span>Dias da semana (quando repetir)</span><div class="dias-semana">
          ${DIAS.map(([n, t]) => `<label class="check"><input type="checkbox" name="d${n}" checked> ${t}</label>`).join('')}</div></div>${camposHTML([
          { n: 'periodo', t: 'Período', tipo: 'select', obr: true, opcoes: [['manha', 'Manhã (07h–12h)'], ['tarde', 'Tarde (13h–17h)'], ['dia', 'Dia inteiro']] },
          { n: 'motivo', t: 'Motivo', tipo: 'textarea', obr: true, linhas: 2 },
        ])}</form>`,
        botoes: [{ texto: 'Cancelar', valor: null, classe: 'btn-sec' }, { texto: 'Bloquear', valor: 'ok' }],
        validar: (d) => (!d.data ? 'Informe a data.' : d.ate && d.ate < d.data ? '“Repetir até” deve ser depois da primeira data.'
          : d.ate && d.ate > somarDias(d.data, 366) ? 'Repita por no máximo 1 ano.' : !DIAS.some(([n]) => d['d' + n]) && d.ate ? 'Marque pelo menos um dia da semana.'
          : (d.motivo || '').length < 3 ? 'Informe o motivo.' : null),
      });
      if (!r) return;
      const d = r.dados;
      const datas = [];
      if (!d.ate) datas.push(d.data);
      else for (let x = d.data; x <= d.ate; x = somarDias(x, 1)) if (d['d' + diaSemana(x)]) datas.push(x);
      if (!datas.length) return aviso('Nenhum dia corresponde aos dias da semana marcados.', 'erro');
      let ok = 0; const falhas = [];
      for (const x of datas) {
        try { await q(sb.from('bloqueios').insert({ caminhao_id: cam.id, data: x, periodo: d.periodo, motivo: d.motivo, criado_por: estado.usuario.id })); ok++; }
        catch (ex) { falhas.push(`${fmtData(x)}: ${msgErro(ex)}`); }
      }
      carregar();
      if (!falhas.length) aviso(ok === 1 ? 'Período bloqueado. Os usuários foram notificados.' : `${ok} dias bloqueados. Os usuários foram notificados.`);
      else await janela({ titulo: 'Bloqueio parcial', corpo: `<p>${ok} dia(s) bloqueado(s). ${falhas.length} não puderam ser bloqueados (nada foi alterado neles):</p>
        <ul>${falhas.map((f) => `<li>${esc(f)}</li>`).join('')}</ul>`, botoes: [{ texto: 'Entendi', valor: 'ok' }] });
      return;
    }
    if (e.target.dataset.restaurar) {
      const t = await pedirTexto({ titulo: 'Restaurar bloqueio', rotulo: 'Motivo da restauração', minimo: 5, textoOk: 'Restaurar bloqueio',
        nota: 'O período voltará a ficar bloqueado na agenda. Se ele já tiver sido ocupado por outra solicitação ou manutenção, a restauração será recusada.' });
      if (!t) return;
      try { await q(sb.rpc('restaurar_bloqueio', { p_id: e.target.dataset.restaurar, p_motivo: t })); aviso('Bloqueio restaurado. O período voltou a ficar bloqueado.'); carregar(true); }
      catch (ex) { aviso(msgErro(ex), 'erro'); }
      return;
    }
    const id = e.target.dataset.remover;
    if (id) {
      const t = await pedirTexto({ titulo: 'Remover bloqueio', rotulo: 'Motivo da remoção', textoOk: 'Remover bloqueio', perigo: true,
        nota: 'O período ficará livre para solicitações. Se for engano, use “Restaurar bloqueio” na lista de removidos (marque “Mostrar bloqueios passados e removidos”).' });
      if (!t) return;
      try { await q(sb.from('bloqueios').update({ ativo: false, motivo_remocao: t }).eq('id', id)); aviso('Bloqueio removido. Período liberado.'); carregar(); }
      catch (ex) { aviso(msgErro(ex), 'erro'); }
    }
  });
  aoMudarAgenda(() => carregar(true));
  await carregar();
}
