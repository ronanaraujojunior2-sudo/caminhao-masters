// SOLICITAÇÕES — lista (admin: todas; solicitante: as próprias) e detalhe com aprovação
import { sb, estado, q, ehAdmin, msgErro, offsetFuso } from '../api.js';
import { esc, fmtData, fmtPeriodo, fmtDataHora, badgeStatus, badgePrioridade, badgeUltimaHora, opcoes, carregando, vazio, aviso,
  janela, pedirTexto, ocupado, telLink, mapaLink, baixarArquivo, marcarErros, limparErroAoEditar } from '../ui.js';
import { paginar, paginacaoHTML } from '../ui.js';
import { STATUS_SOLICITACAO, PRIORIDADES, PERIODOS, validarCamposSolicitacao, validarAgendamento, hojeNoFuso } from '../lib/regras.js';
import { criarXLSX } from '../lib/xlsx.js';
import { aoMudarAgenda } from '../sync.js';
import { atualizarPendentes } from '../app.js';
import { ativarBuscaObra } from '../busca-obra.js';

export async function render(el, params) {
  if (params.id) return detalhe(el, params.id);
  return lista(el, params);
}

async function lista(el, params) {
  const admin = ehAdmin();
  const obras = await q(sb.from('obras').select('id, nome, codigo_sienge, cliente, endereco, ativa').order('nome'));
  const st = { aba: params.aba || (admin ? 'analise' : 'todas'), obra: '', de: '', ate: '', texto: '' };
  el.innerHTML = `
    <div class="cabecalho"><h1>${admin ? 'Solicitações' : 'Minhas solicitações'}</h1>
      <div class="acoes"><a class="btn btn-dest" href="#/solicitar">+ Nova solicitação</a>
      ${admin ? '<button class="btn btn-sec" id="exportar">Exportar Excel</button>' : ''}</div></div>
    <div class="abas" role="tablist">${[
      ...(admin ? [['analise', 'Aguardando análise']] : []),
      ['esclarecimento', 'Esclarecimentos'], ['aprovada', 'Aprovadas'], ['encerradas', 'Encerradas'], ['todas', 'Todas'],
    ].map(([k, t]) => `<button role="tab" data-aba="${k}" class="${st.aba === k ? 'ativa' : ''}">${t}</button>`).join('')}</div>
    <div class="filtros">
      <label class="campo"><span>Obra</span><select id="f-obra">${opcoes(obras.map((o) => [o.id, (o.codigo_sienge ? o.codigo_sienge + ' · ' : '') + o.nome]), '', 'Todas')}</select></label>
      <label class="campo"><span>De</span><input type="date" id="f-de"></label>
      <label class="campo"><span>Até</span><input type="date" id="f-ate"></label>
      <label class="campo"><span>Buscar</span><input id="f-texto" placeholder="Nº, descrição..."></label>
    </div>
    <div id="lista">${carregando()}</div>`;

  let dados = [];
  let pagina = 0;
  async function carregar(manter) {
    if (!manter) pagina = 0;
    let c = sb.from('solicitacoes').select('*, obras(nome), perfis!solicitacoes_solicitante_id_fkey(nome_completo)')
      .order('data', { ascending: st.aba !== 'encerradas' && st.aba !== 'todas' }).order('periodo').limit(500);
    if (!admin) c = c.eq('solicitante_id', estado.usuario.id);
    if (st.aba === 'analise') c = c.eq('status', 'pendente');
    else if (st.aba === 'encerradas') c = c.in('status', ['recusada', 'cancelada', 'concluida']);
    else if (st.aba !== 'todas') c = c.eq('status', st.aba);
    if (st.obra) c = c.eq('obra_id', st.obra);
    if (st.de) c = c.gte('data', st.de);
    if (st.ate) c = c.lte('data', st.ate);
    dados = await q(c);
    const t = st.texto.toLowerCase();
    const filtrados = t ? dados.filter((s) => `${s.numero} ${s.descricao} ${s.obras?.nome} ${s.categoria_nome} ${s.perfis?.nome_completo}`.toLowerCase().includes(t)) : dados;
    const alvo = el.querySelector('#lista');
    let pg;
    if (!filtrados.length) { alvo.innerHTML = vazio('Nenhuma solicitação encontrada.'); return; }
    alvo.innerHTML = `<div class="tabela-rolagem"><table class="tabela responsiva"><thead><tr><th>Nº</th><th>Data</th><th>Período</th><th>Obra</th>
      <th>Categoria</th>${admin ? '<th>Solicitante</th>' : ''}<th>Situação</th></tr></thead><tbody>${(pg = paginar(filtrados, pagina)).itens.map((s) => `
      <tr class="clicavel" data-id="${s.id}" tabindex="0"><td data-r="Nº"><b>${s.numero}</b></td><td data-r="Data">${fmtData(s.data)}</td>
      <td data-r="Período">${s.periodo === 'manha' ? 'Manhã' : 'Tarde'}</td><td data-r="Obra">${esc(s.obras?.nome)}</td>
      <td data-r="Categoria">${esc(s.categoria_nome)}</td>${admin ? `<td data-r="Solicitante">${esc(s.perfis?.nome_completo)}</td>` : ''}
      <td data-r="Situação">${badgeStatus(s.status)} ${badgeUltimaHora(s)} ${badgePrioridade(s.prioridade)}${s.execucao === 'finalizada' && s.status === 'aprovada' ? ' <span class="badge sit-finalizado">Finalizada pelo motorista</span>' : ''}</td></tr>`).join('')}
      </tbody></table></div>${paginacaoHTML(pg)}`;
  }

  el.addEventListener('click', (e) => {
    const a = e.target.closest('[data-aba]');
    if (a) { st.aba = a.dataset.aba; el.querySelectorAll('[data-aba]').forEach((b) => b.classList.toggle('ativa', b === a)); carregar(); return; }
    const pb = e.target.closest('[data-pagina]');
    if (pb) { pagina = Number(pb.dataset.pagina); carregar(true); return; }
    const tr = e.target.closest('tr[data-id]');
    if (tr) location.hash = `#/solicitacoes/${tr.dataset.id}`;
    if (e.target.id === 'exportar') {
      const linhas = [['Nº', 'Data', 'Período', 'Obra', 'Categoria', 'Descrição', 'Solicitante', 'Situação', 'Prioridade', 'Execução', 'Criada em']]
        .concat(dados.map((s) => [s.numero, fmtData(s.data), s.periodo === 'manha' ? 'Manhã' : 'Tarde', s.obras?.nome, s.categoria_nome,
          s.descricao, s.perfis?.nome_completo, STATUS_SOLICITACAO[s.status], PRIORIDADES[s.prioridade], s.execucao, fmtDataHora(s.criado_em)]));
      baixarArquivo(`solicitacoes-${new Date().toISOString().slice(0, 10)}.xlsx`, criarXLSX([{ nome: 'Solicitações', linhas, larguras: [7, 11, 8, 28, 26, 45, 24, 22, 11, 14, 17] }]),
        'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet');
    }
  });
  el.addEventListener('keydown', (e) => { if (e.key === 'Enter' && e.target.matches('tr[data-id]')) e.target.click(); });
  el.querySelector('#f-obra').onchange = (e) => { st.obra = e.target.value; carregar(); };
  ativarBuscaObra(el.querySelector('#f-obra'), obras, { placeholder: 'Todas — digite para pesquisar' });
  el.querySelector('#f-de').onchange = (e) => { st.de = e.target.value; carregar(); };
  el.querySelector('#f-ate').onchange = (e) => { st.ate = e.target.value; carregar(); };
  let t; el.querySelector('#f-texto').oninput = (e) => { clearTimeout(t); t = setTimeout(() => { st.texto = e.target.value; carregar(); }, 300); };
  aoMudarAgenda(() => carregar(true));
  await carregar();
}

const ROTULO_HIST = {
  edicao: 'Editada pelo administrador',
  criacao: 'Solicitação criada', aprovacao: 'Aprovada', recusa: 'Recusada', esclarecimento_pedido: 'Esclarecimento solicitado',
  esclarecimento_resposta: 'Resposta do solicitante', cancelamento: 'Cancelada', conclusao: 'Concluída', prioridade: 'Prioridade',
  inicio_atendimento: 'Atendimento iniciado', fim_atendimento: 'Atendimento finalizado', comentario: 'Comentário',
  reabertura: 'Ação desfeita / reaberta', correcao: 'Correção do atendimento',
};

async function detalhe(el, id) {
  const admin = ehAdmin();
  let atual = null;
  async function desenhar() {
    const s = await q(sb.from('solicitacoes')
      .select('*, obras(*), caminhoes(nome, placa), solicitante:perfis!solicitacoes_solicitante_id_fkey(nome_completo), motorista:perfis!solicitacoes_execucao_motorista_id_fkey(nome_completo), decisor:perfis!solicitacoes_decidido_por_fkey(nome_completo)')
      .eq('id', id).maybeSingle());
    if (!s) { el.innerHTML = vazio('Solicitação não encontrada ou sem permissão de acesso.'); return; }
    atual = s;
    const hist = await q(sb.from('solicitacao_historico').select('*, perfis(nome_completo)').eq('solicitacao_id', id).order('criado_em'));
    const dono = s.solicitante_id === estado.usuario.id;
    const o = s.obras;
    const acoes = [];
    if (admin && ['pendente', 'esclarecimento'].includes(s.status)) {
      acoes.push(['aprovar', 'Aprovar', 'btn-pri'], ['recusar', 'Recusar', 'btn-perigo']);
      if (s.status === 'pendente') acoes.push(['esclarecer', 'Solicitar esclarecimentos', 'btn-sec']);
    }
    if (admin && s.status === 'aprovada') acoes.push(['concluir', s.execucao === 'finalizada' ? 'Validar e concluir (libera o período)' : 'Concluir e liberar período', 'btn-pri']);
    if (admin && ['pendente', 'esclarecimento', 'aprovada'].includes(s.status) && s.execucao !== 'em_atendimento') acoes.push(['cancelar', 'Cancelar solicitação', 'btn-perigo']);
    if (admin && ['pendente', 'esclarecimento', 'aprovada'].includes(s.status)) acoes.push(['prioridade', 'Definir prioridade', 'btn-sec']);
    if (admin) acoes.push(['editar', 'Editar solicitação', 'btn-sec']);
    if (admin && s.status === 'concluida') acoes.push(['reabrir', 'Desfazer conclusão', 'btn-sec']);
    if (admin && s.status === 'aprovada' && s.execucao === 'aguardando') acoes.push(['desf_aprov', 'Desfazer aprovação', 'btn-sec']);
    if (admin && s.status === 'aprovada' && s.execucao === 'em_atendimento') acoes.push(['desf_inicio', 'Desfazer início do atendimento', 'btn-sec']);
    if (admin && s.status === 'aprovada' && s.execucao === 'finalizada') acoes.push(['reabrir_atd', 'Reabrir atendimento', 'btn-sec']);
    if (admin && s.status === 'cancelada') acoes.push(['desf_cancel', 'Desfazer cancelamento', 'btn-sec']);
    if (admin && s.status === 'recusada') acoes.push(['desf_recusa', 'Desfazer recusa', 'btn-sec']);
    if (!admin && dono && ['pendente', 'esclarecimento'].includes(s.status)) acoes.push(['cancelar', 'Cancelar minha solicitação', 'btn-perigo']);
    if (dono && s.status === 'esclarecimento') acoes.unshift(['responder', 'Responder esclarecimento', 'btn-dest']);

    const ultimoPedido = [...hist].reverse().find((h) => h.tipo === 'esclarecimento_pedido');
    el.innerHTML = `
      <div class="cabecalho"><h1>Solicitação nº ${s.numero}</h1><div class="acoes"><a class="btn btn-sec" href="#/solicitacoes">Voltar à lista</a><a class="btn btn-sec" href="#/agenda?data=${s.data}">Ver na agenda</a></div></div>
      <p>${badgeStatus(s.status)} ${badgeUltimaHora(s)} ${badgePrioridade(s.prioridade)}
        ${s.execucao === 'em_atendimento' ? '<span class="badge sit-atendimento">Em atendimento</span>' : ''}
        ${s.execucao === 'finalizada' && s.status === 'aprovada' ? '<span class="badge sit-finalizado">Finalizada pelo motorista — aguardando validação</span>' : ''}</p>
      ${s.status === 'esclarecimento' && ultimoPedido && (dono || admin) ? `<div class="alerta alerta-aviso"><b>Esclarecimento solicitado:</b> ${esc(ultimoPedido.texto)}<br>
        <small>Enquanto aguarda a resposta, o período continua reservado.</small></div>` : ''}
      ${acoes.length ? `<div class="barra-acoes">${acoes.map(([a, t, c]) => `<button class="btn ${c}" data-acao="${a}">${esc(t)}</button>`).join('')}</div>` : ''}
      <div class="grade grade-2">
        <section class="cartao"><h2>Atividade</h2><dl class="detalhes">
          <div><dt>Data</dt><dd>${fmtData(s.data)}</dd></div>
          <div><dt>Período</dt><dd>${esc(fmtPeriodo(s.periodo))}</dd></div>
          <div><dt>Caminhão</dt><dd>${esc(s.caminhoes?.nome)} · ${esc(s.caminhoes?.placa)}</dd></div>
          <div><dt>Categoria</dt><dd>${esc(s.categoria_nome)}</dd></div>
          <div><dt>Descrição</dt><dd>${esc(s.descricao)}</dd></div>
          <div><dt>Justificativa</dt><dd>${esc(s.justificativa)}</dd></div>
          <div><dt>Local na obra</dt><dd>${esc(s.local_especifico || '—')}</dd></div>
          <div><dt>Observações</dt><dd>${esc(s.observacoes || '—')}</dd></div>
          <div><dt>Solicitante</dt><dd>${esc(s.solicitante?.nome_completo)}</dd></div>
          <div><dt>Criada em</dt><dd>${fmtDataHora(s.criado_em)}</dd></div>
          ${s.decisor ? `<div><dt>Analisada por</dt><dd>${esc(s.decisor.nome_completo)} em ${fmtDataHora(s.decidido_em)}</dd></div>` : ''}
          ${s.execucao_inicio ? `<div><dt>Atendimento</dt><dd>${fmtDataHora(s.execucao_inicio)} → ${fmtDataHora(s.execucao_fim)}${s.motorista ? `<br>Motorista: ${esc(s.motorista.nome_completo)}` : ''}${s.execucao_offline ? '<br><small>Registrado sem conexão e sincronizado</small>' : ''}</dd></div>` : ''}
        </dl></section>
        <section class="cartao"><h2>Obra</h2><dl class="detalhes">
          <div><dt>Obra</dt><dd>${o.codigo_sienge ? esc(o.codigo_sienge) + ' · ' : ''}${esc(o.nome)}${o.ativa ? '' : ' (inativa)'}</dd></div>
          <div><dt>Endereço</dt><dd>${mapaLink(o.endereco)}</dd></div>
          <div><dt>Responsável principal</dt><dd>${o.responsavel_nome ? `${esc(o.responsavel_nome)} · ${telLink(o.responsavel_telefone)}` : 'Não informado (obra importada do Sienge — o administrador ainda vai completar)'}</dd></div>
          ${o.contato1_nome ? `<div><dt>Contato adicional</dt><dd>${esc(o.contato1_nome)} · ${telLink(o.contato1_telefone)}</dd></div>` : ''}
          ${o.contato2_nome ? `<div><dt>Contato adicional</dt><dd>${esc(o.contato2_nome)} · ${telLink(o.contato2_telefone)}</dd></div>` : ''}
        </dl></section>
      </div>
      <section class="cartao"><h2>Histórico e comunicação</h2>
        ${hist.length ? `<ol class="historico">${hist.map((h) => `<li class="h-${h.tipo}"><div class="quando">${fmtDataHora(h.criado_em)} · ${esc(h.perfis?.nome_completo || 'Sistema')} · <b>${esc(ROTULO_HIST[h.tipo] || h.tipo)}</b></div>
          ${h.texto ? `<div class="texto">${esc(h.texto)}</div>` : ''}</li>`).join('')}</ol>` : '<p class="muted">Histórico disponível para o solicitante e o administrador.</p>'}
      </section>`;
  }

  el.addEventListener('click', async (e) => {
    const b = e.target.closest('[data-acao]');
    if (!b) return;
    const acao = b.dataset.acao;
    const exec = (fn, args, msg) => ocupado(b, async () => {
      try { await q(sb.rpc(fn, args)); aviso(msg); await desenhar(); atualizarPendentes(); } catch (ex) { aviso(msgErro(ex), 'erro'); }
    });
    if (acao === 'aprovar') {
      const r = await janela({
        titulo: 'Aprovar solicitação',
        corpo: `<form><label class="campo"><span>Prioridade</span><select name="prioridade">${opcoes(Object.entries(PRIORIDADES), 'normal')}</select></label>
          <label class="campo"><span>Comentário (opcional)</span><textarea name="comentario" rows="2"></textarea></label></form>`,
        botoes: [{ texto: 'Cancelar', valor: null, classe: 'btn-sec' }, { texto: 'Aprovar', valor: 'ok' }],
      });
      if (r) exec('aprovar_solicitacao', { p_id: id, p_prioridade: r.dados.prioridade, p_comentario: r.dados.comentario || null }, 'Solicitação aprovada. Solicitante e motorista notificados.');
    } else if (acao === 'recusar') {
      const t = await pedirTexto({ titulo: 'Recusar solicitação', rotulo: 'Justificativa da recusa', ajuda: 'O solicitante verá esta justificativa. O período será liberado.', textoOk: 'Recusar', perigo: true,
        nota: 'Se recusar por engano, use “Desfazer recusa” (volta para análise se o período ainda estiver livre).' });
      if (t) exec('recusar_solicitacao', { p_id: id, p_motivo: t }, 'Solicitação recusada e período liberado.');
    } else if (acao === 'esclarecer') {
      const t = await pedirTexto({ titulo: 'Solicitar esclarecimentos', rotulo: 'O que precisa ser esclarecido?', ajuda: 'O período continua reservado até a resposta.', textoOk: 'Enviar pedido' });
      if (t) exec('pedir_esclarecimento', { p_id: id, p_texto: t }, 'Pedido de esclarecimento enviado ao solicitante.');
    } else if (acao === 'responder') {
      const t = await pedirTexto({ titulo: 'Responder esclarecimento', rotulo: 'Sua resposta', ajuda: 'Após enviar, a solicitação volta para análise do administrador.', textoOk: 'Enviar resposta' });
      if (t) exec('responder_esclarecimento', { p_id: id, p_texto: t }, 'Resposta enviada. A solicitação voltou para análise.');
    } else if (acao === 'cancelar') {
      const t = await pedirTexto({ titulo: 'Cancelar solicitação', rotulo: 'Motivo do cancelamento', textoOk: 'Cancelar solicitação', perigo: true, textoVoltar: 'Manter solicitação',
        ajuda: admin ? 'O solicitante será notificado e o período será liberado. O histórico é preservado.' : 'O administrador será notificado e o período será liberado.',
        nota: admin ? 'Se cancelar por engano, use “Desfazer cancelamento”: a solicitação volta à situação anterior, se o período ainda estiver livre.'
          : 'Depois de cancelada, só o administrador pode desfazer o cancelamento.' });
      if (t) exec('cancelar_solicitacao', { p_id: id, p_motivo: t }, 'Solicitação cancelada e período liberado.');
    } else if (acao === 'concluir') {
      const t = await pedirTexto({ titulo: 'Concluir solicitação', rotulo: 'Observação (opcional)', obrigatorio: false, ajuda: 'A conclusão encerra a solicitação e libera o período na agenda.', textoOk: 'Concluir',
        nota: 'Se concluir por engano, use “Desfazer conclusão” (volta para Aprovada se o período ainda estiver livre).' });
      if (t !== null) exec('concluir_solicitacao', { p_id: id, p_observacao: t || null }, 'Solicitação concluída. Período liberado.');
    } else if (acao === 'reabrir') {
      const t = await pedirTexto({ titulo: 'Desfazer conclusão', rotulo: 'Motivo', textoOk: 'Desfazer conclusão', minimo: 5,
        ajuda: 'A solicitação volta para “Aprovada” e o período volta a ser reservado na agenda. Se o período já estiver ocupado por outra solicitação ou bloqueio, a ação é recusada e nada muda. Depois, se quiser, você pode cancelá-la. O solicitante será notificado.' });
      if (t) exec('reabrir_solicitacao', { p_id: id, p_motivo: t }, 'Conclusão desfeita. A solicitação voltou para Aprovada.');
    } else if (['desf_aprov', 'desf_inicio', 'reabrir_atd', 'desf_cancel', 'desf_recusa'].includes(acao)) {
      const cfg = {
        desf_aprov: ['Desfazer aprovação', 'A solicitação volta para análise (pendente). O período continua reservado. O motorista será avisado.',
          'desfazer_aprovacao_solicitacao', {}, 'Aprovação desfeita. A solicitação voltou para análise.'],
        desf_inicio: ['Desfazer início do atendimento', 'O atendimento volta para “aguardando” (use quando o motorista iniciou por engano). A solicitação continua aprovada.',
          'corrigir_atendimento_solicitacao', { p_acao: 'desfazer_inicio' }, 'Início do atendimento desfeito.'],
        reabrir_atd: ['Reabrir atendimento', 'O atendimento volta para “em atendimento” (use quando o motorista finalizou antes da hora).',
          'corrigir_atendimento_solicitacao', { p_acao: 'reabrir' }, 'Atendimento reaberto.'],
        desf_cancel: ['Desfazer cancelamento', 'A solicitação volta à situação que tinha antes do cancelamento e o período volta a ser reservado. Se o período já estiver ocupado, ou (para voltar à análise) já tiver começado, nada muda.',
          'desfazer_cancelamento_solicitacao', {}, 'Cancelamento desfeito. A solicitação voltou à situação anterior.'],
        desf_recusa: ['Desfazer recusa', 'A solicitação volta para análise (pendente) e o período volta a ser reservado. Se o período já estiver ocupado ou já tiver começado, nada muda.',
          'desfazer_recusa_solicitacao', {}, 'Recusa desfeita. A solicitação voltou para análise.'],
      }[acao];
      const t = await pedirTexto({ titulo: cfg[0], rotulo: 'Motivo', minimo: 5, textoOk: cfg[0], nota: cfg[1] + ' Tudo fica registrado no histórico e na auditoria.' });
      if (t) exec(cfg[2], { p_id: id, ...cfg[3], p_motivo: t }, cfg[4]);
    } else if (acao === 'editar' && admin) {
      await editarSolicitacao(atual, () => desenhar());
    } else if (acao === 'prioridade') {
      const r = await janela({
        titulo: 'Definir prioridade', corpo: `<form><label class="campo"><span>Prioridade</span><select name="p">${opcoes(Object.entries(PRIORIDADES), 'normal')}</select></label></form>`,
        botoes: [{ texto: 'Cancelar', valor: null, classe: 'btn-sec' }, { texto: 'Salvar', valor: 'ok' }],
      });
      if (r) exec('definir_prioridade', { p_id: id, p_prioridade: r.dados.p }, 'Prioridade atualizada.');
    }
  });
  aoMudarAgenda(desenhar);
  el.innerHTML = carregando();
  await desenhar();
}

// ---------- EDIÇÃO (somente administrador; a permissão é conferida também no banco) ----------
const CAMPOS_EDICAO = [['obra_id', 'Obra'], ['data', 'Data'], ['periodo', 'Período'], ['categoria_id', 'Categoria'], ['descricao', 'Descrição'],
  ['justificativa', 'Justificativa'], ['local_especifico', 'Local na obra'], ['observacoes', 'Observações']];

async function editarSolicitacao(s, aoSalvar) {
  if (!s) return;
  const [obras, cats] = await Promise.all([
    q(sb.from('obras').select('id, nome, codigo_sienge, cliente, endereco, ativa').or(`ativa.eq.true,id.eq.${s.obra_id}`).order('nome')),
    q(sb.from('categorias').select('id, nome, ativa').or(`ativa.eq.true,id.eq.${s.categoria_id}`).order('ordem')),
  ]);
  const podeMudarData = ['pendente', 'esclarecimento', 'aprovada'].includes(s.status) && s.execucao === 'aguardando';
  const orig = { obra_id: s.obra_id, data: s.data, periodo: s.periodo, categoria_id: s.categoria_id, descricao: s.descricao || '',
    justificativa: s.justificativa || '', local_especifico: s.local_especifico || '', observacoes: s.observacoes || '' };
  const nomeObra = (v) => obras.find((o) => o.id === v)?.nome || s.obras?.nome || '—';
  const nomeCat = (v) => (v === s.categoria_id ? s.categoria_nome : cats.find((c) => c.id === v)?.nome || '—');
  const mostrar = { obra_id: nomeObra, data: fmtData, periodo: (v) => PERIODOS[v]?.rotulo || v, categoria_id: nomeCat };
  const txt = (k, v) => (mostrar[k] ? mostrar[k](v) : (v || '(vazio)'));
  let val = { ...orig, motivo: '', reanalisar: false };

  for (;;) {
    const r = await janela({
      titulo: `Editar solicitação nº ${s.numero}`, largura: 'larga',
      corpo: `<form novalidate>
        <p class="muted">Solicitante: <b>${esc(s.solicitante?.nome_completo || '—')}</b> (não pode ser alterado). Situação: ${esc(STATUS_SOLICITACAO[s.status] || s.status)}.</p>
        <div class="linha-campos">
          <label class="campo"><span>Obra <b class="obr">*</b></span><select name="obra_id" required>${opcoes(obras.map((o) => [o.id, (o.codigo_sienge ? o.codigo_sienge + ' · ' : '') + o.nome + (o.ativa ? '' : ' (inativa)')]), val.obra_id, 'Selecione a obra')}</select></label>
          <label class="campo"><span>Categoria do serviço <b class="obr">*</b></span><select name="categoria_id" required>${opcoes(cats.map((c) => [c.id, c.id === s.categoria_id ? s.categoria_nome : c.nome]), val.categoria_id, 'Selecione a categoria')}</select></label>
        </div>
        <div class="linha-campos">
          <label class="campo"><span>Data <b class="obr">*</b></span><input type="date" name="data" required value="${esc(val.data)}" ${podeMudarData ? `min="${hojeNoFuso(Date.now(), offsetFuso())}"` : 'disabled'}></label>
          <label class="campo"><span>Período <b class="obr">*</b></span><select name="periodo" required ${podeMudarData ? '' : 'disabled'}>${opcoes(Object.entries(PERIODOS).map(([k, p]) => [k, `${p.rotulo} (${p.horario})`]), val.periodo)}</select></label>
        </div>
        ${podeMudarData ? '' : '<p class="muted"><small>Data e período não podem ser alterados: a solicitação não está ativa ou o atendimento já começou.</small></p>'}
        <label class="campo"><span>Descrição da atividade <b class="obr">*</b></span><textarea name="descricao" rows="3" required maxlength="1000">${esc(val.descricao)}</textarea></label>
        <label class="campo"><span>Justificativa <b class="obr">*</b></span><textarea name="justificativa" rows="2" required maxlength="1000">${esc(val.justificativa)}</textarea></label>
        <div class="linha-campos">
          <label class="campo"><span>Local específico dentro da obra</span><input name="local_especifico" maxlength="200" value="${esc(val.local_especifico)}"></label>
          <label class="campo"><span>Observações</span><input name="observacoes" maxlength="500" value="${esc(val.observacoes)}"></label>
        </div>
        ${s.status === 'aprovada' ? `<label class="check"><input type="checkbox" name="reanalisar" ${val.reanalisar ? 'checked' : ''}> Exigir nova aprovação se mudar obra, data, período ou categoria (a solicitação volta para análise)</label>
          <p class="muted"><small>Sem marcar, a alteração fica registrada como validada por você e a solicitação continua aprovada.</small></p>` : ''}
        <label class="campo"><span>Motivo da edição <b class="obr">*</b></span><textarea name="motivo" rows="2" required maxlength="500" placeholder="Ex.: correção de informação preenchida errada">${esc(val.motivo)}</textarea></label>
        <p class="nota-reversao">A edição altera esta mesma solicitação (não cria outra). O histórico registra quem editou, quando e o que mudou; os valores anteriores ficam na auditoria. Se o novo período estiver ocupado, nada é alterado.</p>
      </form>`,
      aoAbrir: (fundo) => { const f = fundo.querySelector('form'); limparErroAoEditar(f); ativarBuscaObra(f.querySelector('[name=obra_id]'), obras); },
      botoes: [{ texto: 'Cancelar', valor: null, classe: 'btn-sec' }, { texto: 'Revisar alterações', valor: 'ok' }],
      validar: (d, form) => {
        if (!podeMudarData) { d.data = orig.data; d.periodo = orig.periodo; }
        const erros = validarCamposSolicitacao(d);
        if (!erros.data && !erros.periodo && (d.data !== orig.data || d.periodo !== orig.periodo)) {
          const e = validarAgendamento({ data: d.data, periodo: d.periodo, offsetMinutos: offsetFuso() });
          if (e) erros.data = e;
        }
        if ((d.motivo || '').trim().length < 5) erros.motivo = 'Informe o motivo da edição (mínimo 5 caracteres).';
        if (marcarErros(form, erros)) return Object.values(erros)[0];
        if (!CAMPOS_EDICAO.some(([k]) => String(d[k] ?? '').trim() !== String(orig[k] ?? '').trim())) return 'Nenhuma informação foi alterada.';
        return null;
      },
    });
    if (!r) return;
    const d = r.dados;
    if (!podeMudarData) { d.data = orig.data; d.periodo = orig.periodo; }
    val = { ...d, reanalisar: !!d.reanalisar };
    const mudancas = CAMPOS_EDICAO.filter(([k]) => String(d[k] ?? '').trim() !== String(orig[k] ?? '').trim());
    const chave = mudancas.some(([k]) => ['obra_id', 'data', 'periodo', 'categoria_id'].includes(k));
    const efeito = s.status === 'aprovada' && chave
      ? (val.reanalisar ? 'A solicitação voltará para <b>análise</b> (precisará de nova aprovação).' : 'A solicitação continuará <b>aprovada</b> (alteração validada por você).') : '';
    const c = await janela({
      titulo: 'Confirmar alterações',
      corpo: `<p>Solicitação nº ${s.numero}. Confira o que será alterado:</p>
        <ul class="lista-mudancas">${mudancas.map(([k, rot]) => `<li><b>${rot}:</b> ${esc(txt(k, orig[k]))} → <b>${esc(txt(k, String(d[k] ?? '').trim()))}</b></li>`).join('')}</ul>
        ${efeito ? `<p>${efeito}</p>` : ''}<p class="muted"><small>Motivo: ${esc(d.motivo.trim())}</small></p>`,
      botoes: [{ texto: 'Voltar e ajustar', valor: null, classe: 'btn-sec' }, { texto: 'Salvar alterações', valor: 'ok' }],
    });
    if (!c) continue;
    try {
      await q(sb.rpc('editar_solicitacao', { p_id: s.id, p_obra_id: d.obra_id, p_data: d.data, p_periodo: d.periodo, p_categoria_id: d.categoria_id,
        p_descricao: d.descricao, p_justificativa: d.justificativa, p_local_especifico: d.local_especifico || null, p_observacoes: d.observacoes || null,
        p_motivo: d.motivo, p_reanalisar: val.reanalisar }));
      aviso('Solicitação atualizada. As alterações foram registradas no histórico.');
      atualizarPendentes(); return aoSalvar?.();
    } catch (ex) { aviso(msgErro(ex), 'erro'); }
  }
}
