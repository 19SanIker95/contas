/* partilha.js — partilha familiar.
   Um membro (ex.: a mulher) tem acesso só a algumas áreas dos dados do dono:
   'calendario' (Calendário familiar) e 'compras' (Lista de compras).
   Partilha.info(sb,user) → {membro:false, dono:user.id, areas:[...todas]}  para o dono
                          → {membro:true,  dono:<id do dono>, areas:[...]}  para um membro */
(function(){
  var TODAS=["calendario","compras"];
  async function info(sb,user){
    var r=await sb.from("partilhas").select("dono_id,areas,membro_email");
    if(r.error)return{membro:false,dono:user.id,areas:TODAS,minhas:[]};
    var L=r.data||[],m=L.filter(function(p){return p.dono_id!==user.id});
    if(!m.length)return{membro:false,dono:user.id,areas:TODAS,minhas:L};
    var areas=[];m.forEach(function(p){(p.areas||[]).forEach(function(a){if(areas.indexOf(a)<0)areas.push(a)})});
    return{membro:true,dono:m[0].dono_id,areas:areas,minhas:[]};
  }
  // Nas páginas que um membro não pode ver: volta ao menu. area=null → página só do dono.
  async function guarda(sb,user,area){
    var i=await info(sb,user);
    if(i.membro&&(!area||i.areas.indexOf(area)<0)){location.replace("index.html");return null}
    return i;
  }
  window.Partilha={info:info,guarda:guarda,AREAS:TODAS};
})();
