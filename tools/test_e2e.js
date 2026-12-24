const {chromium}=require('playwright');
// Prueba de punta a punta contra Supabase en la sucursal de pruebas (9), con tres dispositivos simulados.
// Uso: servir el repo (python3 -m http.server 8765) y luego
//   LB_TEST_PINS=/ruta/pins.json node tools/test_e2e.js
// pins.json = {"mesero":"…","cajero":"…","gerente":"…"} de la sucursal 9. NUNCA subir ese archivo al repositorio.
const PINS=JSON.parse(require('fs').readFileSync(process.env.LB_TEST_PINS,'utf8'));
const URL='http://localhost:8765/index.html';
const ok=(c,m)=>{if(!c)throw new Error('FALLÓ: '+m);console.log('ok ',m)};
const wait=(page,fn,arg,ms=10000)=>page.waitForFunction(fn,arg,{timeout:ms,polling:200});
async function device(b,name){
  const ctx=await b.newContext({viewport:{width:1100,height:800}});const p=await ctx.newPage();p.errs=[];
  p.on('pageerror',e=>p.errs.push(name+': '+e.message));
  p.on('console',m=>{if(m.type()==='error'&&!/Failed to load resource/.test(m.text()))p.errs.push(name+': '+m.text())});
  await p.goto(URL);await p.evaluate(()=>{BRANCHES[9]="Sucursal Pruebas"});
  await p.click('text=🌐 Restaurante (servidor)');return p;
}
async function pin(p,v){for(const d of v)await p.click(`#pinBox .keypad button[data-k="${d}"]`);await p.click('#pinBox .keypad button[data-k="✓"]')}
(async()=>{
  const b=await chromium.launch();
  // tablet de mesa
  const A=await device(b,'mesa');
  ok(await A.locator('text=PIN de demo').count()===0,'modo servidor oculta los PIN de demo');
  await A.click('text=Tablet de mesa');await A.evaluate(()=>suBranch(9));await A.click('.tbtn >> nth=0');
  await pin(A,'000000');await A.waitForSelector('.toast:has-text("PIN incorrecto")');ok(true,'PIN incorrecto rechazado por el servidor');
  await pin(A,PINS.gerente);
  await wait(A,()=>L.role==='mesa'||document.querySelector('#modalRoot').innerText.includes('ya tiene una tablet'));
  if(await A.evaluate(()=>L.role!=='mesa')){await A.evaluate(()=>{closeModal();pairForce()});ok(true,'mesa 1 ya tenía tablet (prueba anterior): se reemplaza con confirmación')}
  await wait(A,()=>L.role==='mesa'&&SRV.role==='mesa');ok(true,'tablet vinculada a Pruebas mesa 1 con PIN de gerente');
  // mesero y cajero
  const B=await device(b,'mesero');await B.click('text=Panel del restaurante');await B.evaluate(()=>suBranch(9));
  await B.click('text=Mesero');await pin(B,PINS.mesero);await wait(B,()=>SRV.role==='mesero'&&SRV.ch);ok(true,'mesero entra con su PIN');
  const C=await device(b,'cajero');await C.click('text=Panel del restaurante');await C.evaluate(()=>suBranch(9));
  await C.click('text=Cajero');await pin(C,PINS.cajero);await wait(C,()=>SRV.role==='cajero'&&SRV.ch);ok(true,'cajero entra con su PIN');
  // mesas de pruebas limpias (solo sucursal 9)
  for(const n of [1,2])await C.evaluate(n=>rpc('release_table',{p_branch:9,p_table:n}),n);
  await wait(A,()=>T().status==='libre'&&T().orders.length===0);ok(true,'mesas de pruebas limpias; la tablet lo ve en vivo');
  await B.waitForTimeout(1000);
  // pedido en tiempo real
  await A.evaluate(()=>{openSession();quickAdd('h1');quickAdd('d1')});await A.waitForTimeout(800);
  const t0=Date.now();await A.evaluate(()=>sendOrder(true));
  await wait(B,()=>tablesArr().some(x=>x.n===1&&x.t.orders.some(o=>o.status==='nuevo')));
  ok(true,`el mesero ve el pedido nuevo en ${((Date.now()-t0)/1000).toFixed(1)} s`);
  ok(await B.evaluate(()=>S.branches[9][1].orders[0].items.reduce((a,i)=>a+(i.price+i.extra)*i.qty,0))===149+39,'precios del servidor correctos');
  for(const lab of ['Empezar a preparar','Marcar listo','Entregado a la mesa']){await B.click(`.ticket:has-text("Mesa 1") >> text=${lab}`);await B.waitForTimeout(700)}
  await wait(A,()=>T().orders.length===1&&T().orders[0].status==='entregado');ok(true,'la tablet ve el pedido entregado');
  // llamado al mesero
  await A.evaluate(()=>sendCall('Más servilletas'));
  await wait(B,()=>alertsArr().some(a=>a.type==='call'&&a.c.reason==='Más servilletas'));ok(true,'el mesero recibe el llamado');
  await B.evaluate(()=>{const a=alertsArr().find(a=>a.type==='call');attendCall(a.n,a.c.id)});
  // propina y cuenta
  await A.evaluate(()=>setTip(15));await A.waitForTimeout(800);await A.evaluate(()=>{closeModal();confirmBill('Tarjeta')});
  await wait(C,()=>alertsArr().some(a=>a.type==='bill'&&a.n===1));ok(true,'el cajero ve que la mesa pide la cuenta');
  // el mesero no puede cobrar
  ok(await B.evaluate(()=>{tableDetail(1);return !document.querySelector('#modalRoot').innerHTML.includes('Confirmar pago')}),'el mesero no ve el botón de cobro');
  await B.evaluate(()=>closeModal());
  const r=await B.evaluate(()=>rpc('confirm_paid',{p_branch:9,p_table:1}).then(()=>'cobró',e=>e.message));ok(r.includes('sin_permiso'),'el servidor rechaza el cobro del mesero');
  // cobro del cajero
  await C.evaluate(()=>tableDetail(1));await C.click('text=Confirmar pago completo');if(await C.evaluate(()=>S.ver>=8))await C.click('#chGo');
  await C.waitForSelector('.closecode');const code=(await C.locator('.closecode').innerText()).trim();
  ok(/^\d{4}$/.test(code),'el cajero ve el código de cierre');
  const tot=await C.evaluate(()=>{const s=S.sales[9];return s&&s.total});
  ok(await A.evaluate(()=>T().closeCode)===null,'la tablet nunca recibe el código');
  await wait(A,()=>T().status==='pagada');ok(true,'la tablet muestra pago confirmado');
  // recarga: la tablet sigue vinculada
  await A.reload();await A.evaluate(()=>{BRANCHES[9]="Sucursal Pruebas"});
  await wait(A,()=>L.role==='mesa'&&T().status==='pagada');ok(true,'tras recargar, la tablet sigue vinculada y en su estado');
  // cierre con código
  const wrong=code==='1111'?'2222':'1111';
  for(const d of wrong)await A.click(`#ccPad button[data-k="${d}"]`);
  await A.waitForSelector('.toast:has-text("Código incorrecto")');ok(true,'código incorrecto rechazado');
  await A.waitForTimeout(700);for(const d of code)await A.click(`#ccPad button[data-k="${d}"]`);
  await wait(A,()=>T().status==='libre'&&T().orders.length===0);ok(true,'código correcto libera la mesa');
  await wait(C,()=>S.branches[9][1].status==='libre');ok(true,'el panel ve la mesa libre');
  ok(await A.evaluate(()=>getComputedStyle(document.querySelector('#mLogo img')).pointerEvents==='none'&&getComputedStyle(document.querySelector('#mLogo img')).webkitTouchCallout!=='default'),'el logo no abre el menú de la imagen al mantenerlo presionado');
  // el mesero captura el pedido de una mesa sin tablet
  await B.evaluate(()=>{capTable(2);capTap('d1');capTap('d1');return capSend()});
  await wait(C,()=>S.branches[9][2].orders.length===1&&S.branches[9][2].orders[0].src==='personal');ok(true,'el mesero captura un pedido en la mesa 2 y el cajero lo ve en vivo');
  // pedido por teléfono (requiere la actualización 006)
  if(await C.evaluate(()=>S.extOn)){
    ok(await C.evaluate(()=>act('charge_visit',{p_visit_id:S.branches[9][2].visitId,p_method:'Transferencia',p_tip_pct:0}).then(r=>+r.total))===78,'el cajero cobra la mesa 2 desde el panel');
    await B.evaluate(()=>{capNew({kind:'ext',info:{channel:'telefono',delivery:'recoger',name:'Prueba',phone:'',address:'',note:''}});capTap('d1');return capSend()});
    await wait(C,()=>extActive().some(x=>x.name==='Prueba'));ok(true,'pedido por teléfono: el cajero lo ve en vivo');
    ok(await A.evaluate(()=>rpc('get_state').then(s=>s.ext))===null,'la tablet no recibe los datos de pedidos por teléfono');
    const pv=await C.evaluate(()=>extActive().find(x=>x.name==='Prueba').visitId);
    await C.evaluate(v=>act('charge_visit',{p_visit_id:v,p_method:'Efectivo',p_tip_pct:0}),pv);
    await B.evaluate(v=>srvRefresh().then(()=>{const o=extArr().find(x=>x.visitId===v).orders[0];return act('set_order_status',{p_order_id:o.id,p_status:'entregado'})}),pv);
    await wait(C,v=>extArr().find(x=>x.visitId===v).closedAt,pv);ok(true,'pagado y entregado: se cierra solo');
    // cancelar cuando cocina ya empezó (requiere la actualización 007)
    if(await C.evaluate(()=>S.ver>=7)){
      await B.evaluate(()=>{capNew({kind:'ext',info:{channel:'telefono',delivery:'recoger',name:'Cancelada',phone:'',address:'',note:''}});capTap('d1');return capSend()});
      await wait(C,()=>extActive().some(x=>x.name==='Cancelada'));
      const cv=await C.evaluate(()=>extActive().find(x=>x.name==='Cancelada').visitId);
      await B.evaluate(v=>srvRefresh().then(()=>act('set_order_status',{p_order_id:extArr().find(x=>x.visitId===v).orders[0].id,p_status:'preparando'})),cv);
      ok(await C.evaluate(v=>rpc('cancel_ext',{p_visit_id:v,p_reason:'cliente'}).then(r=>r.error),cv)==='pide_pin','cancelar un pedido ya empezado pide PIN del gerente');
      ok(await C.evaluate(([v,p])=>rpc('cancel_ext',{p_visit_id:v,p_reason:'cliente',p_pin:p}).then(r=>+r.lost),[cv,PINS.gerente])===39,'con PIN del gerente se cancela y registra la merma');
    }else console.log('--  el servidor aún no tiene la actualización 007: se omite cancelar con PIN');
  }else console.log('--  el servidor aún no tiene la actualización 006: se omite teléfono');
  // corte de caja (requiere la actualización 008)
  if(await C.evaluate(()=>S.ver>=8)){
    await C.evaluate(async()=>{const o=S.cash[9].open;if(o)await act('close_cash',{p_cash:o.id,p_counted:0})}); // turno que haya dejado una prueba interrumpida
    await C.evaluate(()=>act('open_cash',{p_branch:9,p_opening:100}));
    await B.evaluate(()=>{capNew({kind:'ext',info:{channel:'telefono',delivery:'recoger',name:'Corte',phone:'',address:'',note:''}});capTap('d1');return capSend()});
    await wait(C,()=>extActive().some(x=>x.name==='Corte'));
    await C.evaluate(()=>act('charge_visit',{p_visit_id:extActive().find(x=>x.name==='Corte').visitId,p_method:'Mixto',p_tip_pct:0,p_split:[{method:'Efectivo',amount:30},{method:'Tarjeta',amount:9}]}));
    const m=(a)=>C.evaluate(a=>rpc('move_cash',{p_id:uuid(),p_cash:S.cash[9].open.id,p_kind:'salida',p_amount:10,p_concept:'Prueba',...a}),a);
    ok((await m({})).error==='pin','una salida de efectivo pide PIN del gerente');ok((await m({p_pin:PINS.gerente})).ok,'con PIN se registra la salida');
    ok(await C.evaluate(()=>S.cash[9].open.sum)===null,'el cajero no ve lo esperado antes de contar');
    ok(await C.evaluate(async()=>{const id=S.cash[9].open.id;await act('close_cash',{p_cash:id,p_counted:115});const x=S.cash[9].closed.find(c=>c.id===id);return x.sum.expected+'/'+diffOf(x)+'/'+x.sum.tarjeta})==='120/-5/9','el corte cuadra: 100 + 30 - 10 = 120, faltan 5, tarjeta aparte');
    await B.evaluate(()=>srvRefresh().then(()=>{const x=extActive().find(x=>x.name==='Corte');return act('set_order_status',{p_order_id:x.orders[0].id,p_status:'entregado'})}));
  }else console.log('--  el servidor aún no tiene la actualización 008: se omite corte de caja');
  await C.evaluate(()=>rpc('release_table',{p_branch:9,p_table:2}));await wait(C,()=>S.branches[9][2].status==='libre');
  // una sola tablet por mesa
  const D=await device(b,'tablet2');await D.click('text=Tablet de mesa');await D.evaluate(()=>suBranch(9));
  await wait(D,()=>(document.querySelector('.tbtn[data-n="1"] small')||{}).textContent==='Ya vinculada');ok(true,'otra tablet ve la mesa 1 como "Ya vinculada"');
  ok(await D.evaluate(v=>srvPairTry(1,v),PINS.gerente)==='vinculada','el servidor no deja vincular una segunda tablet a la mesa 1');
  // menú secreto: PIN del gerente verificado por el servidor
  ok(await A.evaluate(()=>srvCheckManager('000000'))!==true,'menú secreto rechaza un PIN incorrecto');
  ok(await A.evaluate(v=>srvCheckManager(v),PINS.gerente)===true,'menú secreto acepta el PIN del gerente');
  // cambiar la tablet de mesa: la cuenta abierta se va con ella
  await A.evaluate(()=>{openSession();quickAdd('d1')});await A.waitForTimeout(800);await A.evaluate(()=>sendOrder(true));
  await wait(C,()=>S.branches[9][1].orders.length===1);
  ok(await A.evaluate(v=>srvPairTry(2,v),PINS.gerente)===true,'la tablet se cambia a la mesa 2');
  await wait(C,()=>S.branches[9][2].orders.length===1&&S.branches[9][1].status==='libre');ok(true,'la cuenta abierta pasó con la tablet a la mesa 2');
  await A.evaluate(()=>{L.table=2;saveL()});await wait(A,()=>T().orders.length===1);ok(true,'la tablet ve su cuenta en la mesa 2');
  // mover mesa desde el panel: cajero sí, mesero no
  const vid=await C.evaluate(()=>S.branches[9][2].visitId);
  const rm=await B.evaluate(v=>rpc('correct_visit',{p_visit_id:v,p_branch:9,p_table:1,p_owner_pin:null}).then(()=>'movió',e=>e.message),vid);
  ok(rm.includes('sin_permiso'),'el servidor no deja al mesero mover la cuenta');
  await C.evaluate(()=>moveTable(2));await C.waitForSelector('#modalRoot .tbtn[onclick*="moveTo"]');
  ok(await C.evaluate(()=>[...document.querySelectorAll('#modalRoot .tbtn')].find(b=>b.querySelector('b').textContent==='1').innerText.includes('sin tablet')),'al mover, el panel muestra qué mesas no tienen tablet');
  await C.evaluate(()=>closeModal());
  // otra tablet queda en la mesa 1 (libre) para recibir la cuenta
  ok(await D.evaluate(v=>{L.branch=9;return srvPairTry(1,v)},PINS.gerente)===true,'segunda tablet vinculada a la mesa 1 (libre)');
  await D.evaluate(()=>{L.table=1;pairDone()});await wait(D,()=>L.role==='mesa'&&SRV.role==='mesa'&&T().status==='libre');await D.waitForTimeout(1500);
  await D.evaluate(()=>openSession());await wait(C,()=>S.branches[9][1].status==='ocupada');ok(true,'la mesa 1 se abre en su tablet sin pedir nada');await D.waitForTimeout(1000);
  ok(await C.evaluate(v=>doCorrect(v,9,1),vid)===true,'el cajero mueve la cuenta de la mesa 2 a la 1');
  await wait(D,()=>T().orders.length===1&&document.querySelector('#modalRoot').innerText.includes('Aquí está tu cuenta'));ok(true,'la tablet de la mesa 1 recibe la cuenta y lo avisa');
  await wait(A,()=>document.querySelector('#modalRoot').innerText.includes('Tu cuenta pasó a la mesa 1'));ok(true,'la tablet de la mesa 2 avisa a qué mesa pasó la cuenta');
  ok(await A.evaluate(()=>L.table===2&&T().status==='libre'),'la tablet de la mesa 2 sigue en su mesa, lista para nuevos clientes');
  await wait(B,()=>S.branches[9][1].orders.length===1&&S.branches[9][2].status==='libre');ok(true,'el mesero ve el cambio de mesa en vivo');
  // la tablet de la mesa 1 pasa la cuenta a la mesa 2 desde el menú del gerente
  await A.evaluate(()=>closeModal());await D.evaluate(()=>closeModal());
  ok(await D.evaluate(v=>srvCheckManager(v),PINS.gerente)===true,'mesa 1 abre el menú del gerente');
  await A.evaluate(()=>openSession());await wait(C,()=>S.branches[9][2].status==='ocupada');await A.waitForTimeout(1000);
  await D.evaluate(()=>showSecretMenu());await D.click('text=Pasar la cuenta a otra mesa');
  await D.waitForSelector('#modalRoot .tbtn[onclick*="sendVisitAsk(2"]');await D.click('#modalRoot .tbtn[onclick*="sendVisitAsk(2"]');
  await D.click('text=Sí, continuar');
  await wait(D,()=>T().status==='libre');ok(true,'la tablet de la mesa 1 pasó su cuenta y quedó libre');
  await wait(A,()=>T().orders.length===1&&document.querySelector('#modalRoot').innerText.includes('Aquí está tu cuenta'));ok(true,'la tablet de la mesa 2 recibe la cuenta y lo avisa');
  // limpieza: mesas libres y tablets de prueba desvinculadas
  for(const n of [1,2])await C.evaluate(n=>rpc('release_table',{p_branch:9,p_table:n}),n);
  for(const P of [A,D])await P.evaluate(()=>rpc('logout').catch(()=>0));
  ok(await A.evaluate(()=>localStorage.getItem('lb_demo_v1'))===null,'el modo servidor no escribió datos de demo');
  const errs=[...A.errs,...B.errs,...C.errs,...D.errs];ok(errs.length===0,'sin errores de JavaScript '+errs.join(' | '));
  await b.close();
})().catch(e=>{console.error(e.message);process.exit(1)});
