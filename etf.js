/* etf.js — cálculos dos ETFs partilhados pelas páginas (menu e As minhas contas).
   Vendas pelo método FIFO: os vendidos são os adquiridos há mais tempo
   (art. 43.º, n.º 8, alínea d) do Código do IRS). */
(function(){
  var N=function(v){var n=Number(v);return isFinite(n)?n:0};
  var EPS=1e-9;
  var ord=function(a,b){return String(a.data).localeCompare(String(b.data))||String(a.criado_em||"").localeCompare(String(b.criado_em||""))};

  // compras e vendas de UM ETF. ate (opcional, "AAAA-MM-DD"): só conta movimentos até essa data.
  // Devolve {q, custo, lotes, realizados, falta}
  //   q: unidades em carteira; custo: custo das unidades em carteira (preço + comissões de compra)
  //   realizados: uma linha por lote de compra consumido por cada venda (formato do anexo J / G)
  //   falta: unidades vendidas sem compra correspondente (dados incompletos)
  function posicao(compras,vendas,ate){
    var C=(compras||[]).filter(function(c){return !ate||c.data<=ate}).slice().sort(ord);
    var V=(vendas||[]).filter(function(v){return !ate||v.data<=ate}).slice().sort(ord);
    var lotes=C.filter(function(c){return N(c.quantidade)>0}).map(function(c){
      var q=N(c.quantidade);
      return{id:c.id,data:c.data,q:q,q0:q,precoUn:N(c.preco),comUn:N(c.comissao)/q};
    });
    var realizados=[],falta=0,i=0;
    V.forEach(function(v){
      var qv=N(v.quantidade),r=qv,comV=N(v.comissao),pv=N(v.preco);
      while(r>EPS&&i<lotes.length){
        var l=lotes[i],q=Math.min(r,l.q);
        realizados.push({
          venda_id:v.id,etf_id:v.etf_id,data_venda:v.data,data_compra:l.data,q:q,
          realizacao:q*pv,aquisicao:q*l.precoUn,
          despesas:q*l.comUn+(qv>0?comV*q/qv:0),
          dias:Math.round((new Date(v.data+"T00:00:00")-new Date(l.data+"T00:00:00"))/864e5)
        });
        l.q-=q;r-=q;if(l.q<=EPS)i++;
      }
      if(r>EPS)falta+=r;
    });
    var resto=lotes.slice(i).filter(function(l){return l.q>EPS});
    var q=resto.reduce(function(n,l){return n+l.q},0);
    var custo=resto.reduce(function(n,l){return n+l.q*(l.precoUn+l.comUn)},0);
    return{q:q,custo:custo,lotes:resto,realizados:realizados,falta:falta};
  }
  function ganho(r){return r.realizacao-r.aquisicao-r.despesas}

  var REGIOES=[["global","Global"],["eua","EUA"],["europa","Europa"],["emergentes","Mercados emergentes"],["asia","Ásia-Pacífico"],["portugal","Portugal"],["outra","Outra"]];
  var CLASSES=[["acoes","Ações"],["obrigacoes","Obrigações"],["imobiliario","Imobiliário"],["materias","Matérias-primas e ouro"],["monetario","Monetário"],["misto","Misto"],["outra","Outra"]];
  var nome=function(L,k){var x=L.filter(function(r){return r[0]===k})[0];return x?x[1]:null};

  window.ETF={posicao:posicao,ganho:ganho,REGIOES:REGIOES,CLASSES:CLASSES,
    regiao:function(k){return nome(REGIOES,k)},classe:function(k){return nome(CLASSES,k)}};
})();
