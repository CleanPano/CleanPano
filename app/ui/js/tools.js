/* ============================================================
   CleanPano · ferramentas (1.22): projetos de dev, instaladores esquecidos, analisador de disco,
   desinstalar com sobras e histórico. Uma janela só (#m6) que muda de modo.
   A lista vem do motor; para apagar, a tela manda só os números dos itens marcados.
   ============================================================ */
const TL={mode:null,res:{},sel:{},q:'',prog:null,drives:null,apps:null,leftName:''};
const TK={purge:['purgescan','purgerun'],inst:['instscan','instdel'],disk:['diskscan','diskdel'],left:[null,'leftdel'],apps:[null,'uninstall']};
const ago=d=>d<1?t('tl_today'):t('tl_days',d);
const szTxt=(s,p)=>fmt(s)+(p?'+':'');
const tlBusy=()=>S.busy&&Object.values(TK).some(k=>k.includes(S.task));

function toolOpen(mode){
  TL.mode=mode;TL.q='';TL.prog=null;$('#m6').classList.add('on');
  if(mode==='hist'){loadHist();return toolPaint()}
  if(mode==='apps'){toolPaint();return loadApps()}
  if(mode==='disk'&&!TL.drives)loadDrives();
  if(!TL.res[mode]&&!S.busy)return toolScan();
  toolPaint();
}
function toolScan(){
  const m=TL.mode;if(S.busy)return;TL.prog=null;
  if(m==='disk'){const r=TL.res.disk;return run('diskscan',{Nav:r?'refresh':'drive:C'}).then(toolPaint)}
  TL.res[m]=null;run(TK[m][0]).then(toolPaint);toolPaint();
}
async function loadDrives(){try{TL.drives=arr((await api('/api/drives')).items)}catch(e){TL.drives=[]}if(TL.mode==='disk')toolPaint()}
async function loadApps(){TL.apps=null;toolPaint();try{TL.apps=arr((await api('/api/apps')).items)}catch(e){TL.apps=[]}if(TL.mode==='apps')toolPaint()}
async function loadHist(){try{TL.hist=await api('/api/history');S.histTotal=+TL.hist.total||0}catch(e){TL.hist=null}if(TL.mode==='hist')toolPaint();refreshAll()}

function toolProg(key,p){
  if(!TL.mode||!Object.values(TK).some(k=>k.includes(key)))return;
  TL.prog=p;const w=$('#tlProgW');if(!w)return;w.style.display='';$('#tlProg').style.width=Math.max(3,+p.pct||0)+'%';
  $('#tlSum').textContent=`${t('task_'+key)} · ${t('st_'+(p.stage||'scan'))} · ${p.pct||0}%`;
  if(TL.mode==='apps'&&key==='uninstall')$('#tlSub').textContent=t(p.stage==='left'?'st_left':'ap_wait');
}
const ck=(on,dis,ix)=>`<button class="tck${on?' on':''}" data-ix="${ix}" ${dis?'disabled':''}>${svg('check')}</button>`;
function selList(m){return Object.keys(TL.sel[m]||{}).filter(k=>TL.sel[m][k]).map(Number)}
function initSel(m,items,f){TL.sel[m]={};items.forEach((x,i)=>{if(f(x))TL.sel[m][i]=true})}

function toolPaint(){
  const m=TL.mode;if(!m)return;TL.sel[m]=TL.sel[m]||{};
  const T_=$('#tlT'),B=$('#tlBar'),Sub=$('#tlSub'),L=$('#tlList'),Sum=$('#tlSum'),Go=$('#tlGo');
  const busy=tlBusy();$('#tlProgW').style.display=busy?'':'none';if(!busy){Sum.textContent='';$('#tlProg').style.width='0%'}
  Go.style.display='none';Go.disabled=busy;B.innerHTML='';let h='';
  const r=TL.res[m];
  if(m==='hist'){
    T_.innerHTML=svg('clock')+esc(t('ti_hist'));Sub.textContent=t('td_hist');
    const H=TL.hist;if(!H){L.innerHTML=`<div class="empty">${t('tl_wait')}</div>`;return}
    const it=arr(H.items).slice().reverse();
    h=`<div class="hstat"><div><span>${t('hs_total')}</span><b>${fmt(H.total)}</b></div><div><span>${t('hs_runs')}</span><b>${H.runs||0}</b></div><div><span>${t('hs_since')}</span><b>${H.since?new Date(+H.since).toLocaleDateString(LOC()):'—'}</b></div></div>`;
    const days=[...Array(14)].map((_,i)=>{const d=new Date();d.setHours(0,0,0,0);d.setDate(d.getDate()-13+i);return d});
    const per=days.map(d=>arr(H.items).filter(x=>{const z=new Date(+x.t);z.setHours(0,0,0,0);return z.getTime()===d.getTime()}).reduce((a,x)=>a+(+x.f||0),0));
    const mx=Math.max(1,...per);
    h+=`<div class="sect">${t('hs_days')}</div><div class="hchart">${per.map((v,i)=>`<div title="${fmt(v)}"><b style="height:${v?Math.max(4,v/mx*100):0}%"></b><span>${days[i].getDate()}</span></div>`).join('')}</div>`;
    h+=it.length?it.map(x=>`<div class="tr hrow"><span></span><div class="nm"><b>${esc(t('hk_'+x.k))}</b><small>${new Date(+x.t).toLocaleString(LOC(),{day:'2-digit',month:'2-digit',hour:'2-digit',minute:'2-digit'})}${x.n?' · '+t('hs_items',x.n):''}</small></div><span></span><span class="sz">${fmt(x.f)}</span></div>`).join(''):`<div class="empty">${t('hs_none')}</div>`;
    L.innerHTML=h;return;
  }
  if(m==='apps'){
    T_.innerHTML=svg('trash')+esc(t('ti_uninst'));if(!busy)Sub.textContent=t('ap_sub');
    B.innerHTML=`<input class="tin" id="tlQ" placeholder="${esc(t('ap_find'))}" value="${esc(TL.q)}">`;
    $('#tlQ').oninput=e=>{TL.q=e.target.value;paintApps()};
    paintApps();return;
  }
  if(m==='left'){
    const name=r?r.name:TL.leftName;T_.innerHTML=svg('trash')+esc(t('lf_title',name));
    B.innerHTML=`<button class="link" id="tlBack">${t('lf_back')}</button>`;$('#tlBack').onclick=()=>{TL.mode='apps';loadApps()};
    if(!r){L.innerHTML=`<div class="empty">${t('tl_wait')}</div>`;return}
    if(!r.ok){Sub.textContent='';L.innerHTML=`<div class="empty">${esc(t(r.why==='open'?'ap_open':'ap_cancel',name))}</div>`;return}
    const it=arr(r.items);Sub.textContent=it.length?t('lf_sub',name):'';
    if(!it.length){L.innerHTML=`<div class="empty">${esc(t('lf_none',name))}</div>`;return}
    L.innerHTML=it.map((x,i)=>`<div class="tr">${ck(TL.sel.left[i],false,i)}<div class="nm"><b>${esc(x.path)}</b></div><span class="tags"><i class="tg${x.kind==='pub'?' w':''}">${t('lk_'+x.kind)}</i></span><span class="sz">${x.kind==='task'?'—':fmt(x.size)}</span></div>`).join('');
    bindCk('left',it);goBtn('left',it,'lf_go');return;
  }
  if(m==='disk'){
    T_.innerHTML=svg('pie')+esc(t('ti_disk'));
    B.innerHTML=arr(TL.drives).map(d=>`<button class="chipb${r&&String(r.path).toUpperCase().startsWith(d.l.toUpperCase()+':')?' on':''}" data-d="${esc(d.l)}">${esc(d.l)}:${d.label?' '+esc(d.label):''}</button>`).join('')+(r?`<button class="link" id="tlUp" ${r.up?'':'disabled'}>${svg('up')}${t('dk_up')}</button><button class="link" id="tlRe">${t('dk_ref')}</button>`:'');
    B.querySelectorAll('[data-d]').forEach(b=>b.onclick=()=>{if(!S.busy)run('diskscan',{Nav:'drive:'+b.dataset.d}).then(toolPaint)});
    if(r){$('#tlUp').onclick=()=>{if(!S.busy&&r.up)run('diskscan',{Nav:'up'}).then(toolPaint)};$('#tlRe').onclick=()=>{if(!S.busy)run('diskscan',{Nav:'refresh'}).then(toolPaint)}}
    if(!r){Sub.textContent=t('dk_pick');L.innerHTML=`<div class="empty">${t(busy?'tl_wait':'dk_pick')}</div>`;return}
    Sub.innerHTML=`<b>${esc(r.path)}</b> · ${esc(t('dk_free',fmt(r.free),fmt(r.size)))}${r.status==='partial'?' · <span class="er">'+esc(t('tl_partial'))+'</span>':''}`;
    const it=arr(r.items),mx=Math.max(1,...it.map(x=>+x.s||0));
    L.innerHTML=(it.length?it.map((x,i)=>`<div class="tr dk${x.prot?' dis':''}">${ck(TL.sel.disk[i],x.prot,i)}<div class="nm">${x.d?`<a data-open="${i}"><b>${svg('folder','fi')}${esc(x.n)}</b></a>`:`<b>${esc(x.n)}</b>`}<small>${x.d?t('dk_files',Number(x.f||0).toLocaleString(LOC())):''}${x.prot?(x.d?' · ':'')+t('dk_prot'):''}</small></div><span class="tbarv"><i style="width:${(+x.s||0)/mx*100}%"></i></span><span class="sz">${szTxt(x.s,x.p)}</span></div>`).join(''):`<div class="empty">${t('tl_none')}</div>`)
      +(r.restN?`<div class="empty" style="padding:10px 2px">${esc(t('dk_rest',r.restN,fmt(r.restS)))}</div>`:'')+(r.status==='partial'?`<p class="unote">${t('dk_partial')}</p>`:'');
    L.querySelectorAll('[data-open]').forEach(a=>a.onclick=()=>{if(!S.busy)run('diskscan',{Nav:'child:'+a.dataset.open}).then(toolPaint)});
    bindCk('disk',it,x=>x.prot);goBtn('disk',it,'in_go',x=>x.s);return;
  }
  // purge / inst
  const isP=m==='purge';
  T_.innerHTML=svg(isP?'code':'package')+esc(t(isP?'ti_purge':'ti_inst'));Sub.textContent=t(isP?'pg_sub':'in_sub');
  B.innerHTML=`<button class="link" id="tlRe" data-task>${t('tl_scan')}</button>${r&&arr(r.items).length?`<button class="link" id="tlAll">${t('tl_all')}</button>`:''}`;
  $('#tlRe').onclick=toolScan;
  if(!r){L.innerHTML=`<div class="empty">${t('tl_wait')}</div>`;return}
  const it=arr(r.items);
  if($('#tlAll'))$('#tlAll').onclick=()=>{const all=it.every((_,i)=>TL.sel[m][i]);it.forEach((_,i)=>TL.sel[m][i]=!all);toolPaint()};
  if(!it.length){L.innerHTML=`<div class="empty">${t('tl_none')}</div>`+(isP&&r.git===false?`<p class="unote">${t('pg_nogit')}</p>`:'');return}
  if(isP){let last='';h='';
    it.forEach((x,i)=>{if(x.dir!==last){last=x.dir;h+=`<div class="tgrp">${esc(x.proj)}<small>${esc(x.dir)}</small></div>`}
      h+=`<div class="tr">${ck(TL.sel.purge[i],false,i)}<div class="nm"><b>${esc(x.name)}</b><small>${ago(x.days)}</small></div><span class="tags"><i class="tg">${esc(x.kind)}</i>${x.recent?`<i class="tg w">${t('tl_recent')}</i>`:''}</span><span class="sz">${szTxt(x.size,x.partial)}</span></div>`});
    L.innerHTML=h+(r.partial?`<p class="unote">${t('dk_partial')}</p>`:'')+(r.git===false?`<p class="unote">${t('pg_nogit')}</p>`:'');
  }else L.innerHTML=it.map((x,i)=>`<div class="tr">${ck(TL.sel.inst[i],false,i)}<div class="nm"><b>${esc(x.name)}</b><small>${esc(x.where)} · ${ago(x.days)}</small></div><span class="tags"><i class="tg">${t('k_'+x.kind)}</i></span><span class="sz">${fmt(x.size)}</span></div>`).join('');
  bindCk(m,it);goBtn(m,it,isP?'pg_go':'in_go');
}
function paintApps(){
  const L=$('#tlList');if(!TL.apps){L.innerHTML=`<div class="empty">${t('tl_wait')}</div>`;return}
  const q=TL.q.trim().toLowerCase(),busy=tlBusy();
  const rows=TL.apps.map((x,i)=>[x,i]).filter(([x])=>!q||(x.name+' '+x.pub).toLowerCase().includes(q));
  L.innerHTML=rows.length?rows.map(([x,i])=>`<div class="tr ap"><span class="ic">${svg('package')}</span><div class="nm"><b>${esc(x.name)}</b><small>${esc([x.pub,x.ver,x.date].filter(Boolean).join(' · '))}</small></div><span class="sz">${x.size?fmt(x.size):''}</span><button class="btn ghost sm" data-u="${i}" ${busy?'disabled':''}>${t('ap_go')}</button></div>`).join(''):`<div class="empty">${t('tl_none')}</div>`;
  L.querySelectorAll('[data-u]').forEach(b=>b.onclick=async()=>{const x=TL.apps[+b.dataset.u];if(!x||S.busy)return;
    if(!await ask(t('ap_q',x.name),t('ap_m'),t('ap_go')))return;
    TL.leftName=x.name;if(await run('uninstall',{Idx:String(b.dataset.u)})){$('#tlSub').textContent=t('ap_wait');paintApps()}});
}
function bindCk(m,it,dis){
  $('#tlList').querySelectorAll('.tck').forEach(b=>b.onclick=()=>{const i=+b.dataset.ix;if(dis&&dis(it[i]))return;TL.sel[m][i]=!TL.sel[m][i];toolPaint()});
}
function goBtn(m,it,label,sizeOf){
  sizeOf=sizeOf||(x=>x.size);const ids=selList(m).filter(i=>i<it.length),tot=ids.reduce((a,i)=>a+(+sizeOf(it[i])||0),0);
  const Go=$('#tlGo');Go.style.display='';Go.textContent=t(label);Go.disabled=!ids.length||S.busy;
  if(!tlBusy())$('#tlSum').textContent=ids.length?t('tl_sel',ids.length,fmt(tot)):'';
  Go.onclick=async()=>{if(!ids.length||S.busy)return;
    const q={purge:['pg_q','pg_m'],inst:['in_q','in_m'],disk:['dk_q','dk_m'],left:['in_q','in_m']}[m];
    if(!await ask(t(q[0],ids.length),t(q[1],fmt(tot)),t(label)))return;
    if(await run(TK[m][1],{Ids:ids}))toolPaint()};
}
/* respostas do motor */
Object.assign(DONE,{
  purgescan:r=>{TL.res.purge=r||{items:[]};initSel('purge',arr(TL.res.purge.items),x=>x.sel);toolPaint()},
  instscan:r=>{TL.res.inst=r||{items:[]};initSel('inst',arr(TL.res.inst.items),x=>x.sel);toolPaint()},
  diskscan:r=>{if(r){TL.res.disk=r;TL.sel.disk={}}toolPaint()},
  uninstall:r=>{TL.res.left=r||{ok:false,items:[]};TL.mode='left';initSel('left',arr(TL.res.left.items),x=>x.sel);toolPaint()},
  purgerun:()=>{loadInfo();loadHist();TL.res.purge=null;run('purgescan').then(toolPaint)},
  instdel:()=>{loadInfo();loadHist();TL.res.inst=null;run('instscan').then(toolPaint)},
  diskdel:()=>{loadInfo();loadHist();run('diskscan',{Nav:'refresh'}).then(toolPaint)},
  leftdel:()=>{loadInfo();loadHist();TL.res.left=null;TL.mode='apps';loadApps()}
});
{const m=$('#m6');
 $('#tlX').onclick=()=>{m.classList.remove('on');TL.mode=null};
 m.onclick=e=>{if(e.target===m){m.classList.remove('on');TL.mode=null}};
 document.addEventListener('keydown',e=>{if(e.key==='Escape'&&m.classList.contains('on')&&!$('#m1').classList.contains('on')){m.classList.remove('on');TL.mode=null}});
 /* ao terminar qualquer tarefa da janela, repinta (libera os botões) */
 setInterval(()=>{if(TL.mode&&!S.busy&&$('#tlProgW').style.display!=='none')toolPaint()},800);
}
/* total do histórico no cartão "Última otimização" */
api('/api/history').then(h=>{S.histTotal=+h.total||0;refreshAll()}).catch(()=>{});
{const o=DONE.optimize,c=DONE.clean;DONE.optimize=r=>{o(r);setTimeout(()=>api('/api/history').then(h=>{S.histTotal=+h.total||0;refreshAll()}).catch(()=>{}),600)};DONE.clean=r=>{c(r);setTimeout(()=>api('/api/history').then(h=>{S.histTotal=+h.total||0;refreshAll()}).catch(()=>{}),600)}}
