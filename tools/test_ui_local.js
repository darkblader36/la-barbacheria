// Prueba las pantallas reales contra un Postgres local con el esquema del repo (sin internet ni Supabase).
// Uso: LB_UI=1 tools/test_server.sh      (LB_SHOTS=/carpeta guarda capturas)
// Sustituye vendor/supabase.js por un cliente mínimo que ejecuta las funciones con psql.
const {chromium}=require('playwright'),{execFile}=require('child_process'),fs=require('fs'),path=require('path'),crypto=require('crypto');
const ROOT=path.join(__dirname,'..'),BASE='http://lb.test/';
const PG=['-h',process.env.LB_PG_DIR,'-p',process.env.LB_PG_PORT,'-U','postgres','-d','postgres','-X','-q','-t','-A','-v','ON_ERROR_STOP=1'];
const sql=q=>new Promise((ok,no)=>{const c=execFile('psql',PG,{maxBuffer:1e8},(e,out,err)=>e?no(new Error((err.match(/ERROR:\s+(.*)/)||[0,err])[1])):ok(out.trim()));c.stdin.end(q)});
const lit=v=>v===null||v===undefined?'null':"'"+(typeof v==='object'?JSON.stringify(v):String(v)).replace(/'/g,"''")+"'";
async function pgRpc(uid,fn,args){
  if(!/^[a-z_]+$/.test(fn))throw new Error(fn);
  try{const out=await sql(`select set_config('test.uid','${uid}',false) \\g /dev/null\nset role authenticated;\nselect to_jsonb(public.${fn}(${Object.entries(args||{}).map(([k,v])=>`${k} => ${lit(v)}`).join(',')}));`);
    return {data:out?JSON.parse(out):null,error:null}}catch(e){return {data:null,error:{message:e.message,code:'P0001'}}}
}
const FAKE=`window.supabase={createClient(){const uid=localStorage.uid||(localStorage.uid=crypto.randomUUID?crypto.randomUUID():'');let ses=!!localStorage.ses;let tm;
  return {auth:{getSession:async()=>({data:{session:ses?{}:null}}),signInAnonymously:async()=>{await pgUser(uid);ses=true;localStorage.ses=1;return{}}},
  rpc:(f,a)=>window.OFFLINE?Promise.reject(new TypeError('Failed to fetch')):pgRpc(uid,f,a),realtime:{setAuth(){}},removeChannel(){clearInterval(tm)},
  channel(){const c={on(e,o,cb){c.cb=cb;return c},subscribe(f){f('SUBSCRIBED');tm=setInterval(()=>c.cb(),400);return c}};return c}}}};`;
let N=0;const ok=(c,m)=>{if(!c)throw new Error('FALLÓ: '+m);N++;console.log('  ok ',m)};
const wait=(p,f,a)=>p.waitForFunction(f,a,{timeout:12000,polling:100});
const errs=[];
async function device(b,name,vp,mode='servidor'){
  const ctx=await b.newContext({viewport:vp,deviceScaleFactor:2});const p=await ctx.newPage();
  await p.exposeFunction('pgRpc',pgRpc);await p.exposeFunction('pgUser',u=>sql(`insert into auth.users values ('${u}') on conflict do nothing`));
  await ctx.route(BASE+'**',r=>{const u=new URL(r.request().url()).pathname.slice(1)||'index.html';
    if(u==='vendor/supabase.js')return r.fulfill({contentType:'text/javascript',body:FAKE.replace("crypto.randomUUID?crypto.randomUUID():''",`'${crypto.randomUUID()}'`)});
    const f=path.join(ROOT,u);return fs.existsSync(f)?r.fulfill({path:f}):r.fulfill({status:404})});
  await p.addInitScript(m=>{if(!localStorage.lb_mode)localStorage.lb_mode=m},mode);
  p.on('pageerror',e=>errs.push(name+': '+e.message));
  p.on('console',m=>{if(m.type()==='error'&&!/Failed to load resource/.test(m.text()))errs.push(name+': '+m.text())});
  await p.goto(BASE+'index.html');return p;
}
const shot=async(p,n)=>{if(process.env.LB_SHOTS){await p.waitForTimeout(350);await p.screenshot({path:path.join(process.env.LB_SHOTS,n+'.png')})}};
const login=(p,role,pin,branch=0)=>p.evaluate(async([role,pin,branch])=>{L.branch=branch;const r=await srvCheckPin(role,pin);if(r!==true)throw new Error(r);startRole(role==='dueno'?'owner':'staff')},[role,pin,branch]);
const tab=(p,t)=>p.click(`#sTabs .tab:has-text("${t}")`);
const adv=async(p,h,labels)=>{for(const l of labels)await p.click(`.ticket:has-text("${h}") >> text=${l}`)};
const PHONE={width:430,height:800};

// Flujo común: el mismo en demo y en servidor. m = quien captura, c = quien cobra (en demo es el mismo dispositivo).
async function flow(m,c,tag){
  // --- abrir caja
  await tab(c,'Caja');await c.click('#sBody >> text=Abrir caja');await c.click('#cfGo');await c.waitForSelector('.toast:has-text("Escribe el fondo")');
  await c.fill('#cfA','1,000');await c.click('#cfGo');await wait(c,()=>S.cash[0].open&&S.cash[0].open.opening===1000);ok(true,tag+': se abre la caja con fondo de $1,000');
  // --- mesa sin tablet
  await tab(m,'Mesas');await shot(m,tag+'-1-mesas');await m.click('.tcard:has-text("Mesa 7")');await m.click('#modalRoot .btn:has-text("Tomar pedido")');
  ok(await m.locator('#cpTitle').innerText()==='Pedido de la mesa 7',tag+': se abre la captura de la mesa 7');
  await m.click('[data-p=d1]');await m.click('[data-p=d1]');
  await m.click('[data-p=b1]');await m.click('.choice:has-text("Búfalo")');await m.fill('#itNote','salsa aparte');await m.click('#addBtn');
  ok(await m.locator('#cpT').innerText()==='$237'&&await m.locator('#cpN').innerText()==='3',tag+': carrito 2 refrescos + boneless = $237');
  await m.fill('#cpQ','brownie');ok(await m.locator('.cap-it').count()===1,tag+': el buscador filtra');await m.click('[data-p=s1]');
  await m.click('#cpCats >> text=Todo');await shot(m,tag+'-2-captura');
  await m.reload();await wait(m,()=>L.cap&&!document.querySelector('#capture').classList.contains('hide'));
  ok(await m.locator('#cpN').innerText()==='4',tag+': al recargar no se pierde lo capturado');
  await m.click('#cpBar');await shot(m,tag+'-3-revisar');
  if(tag==='servidor'){
    await m.evaluate(()=>{window.OFFLINE=true});await m.click('#capGo');await m.waitForSelector('.toast:has-text("vuelve a intentar")');
    ok(await m.evaluate(()=>L.cap.cart.length)===3,'sin internet: avisa y conserva el pedido');await m.evaluate(()=>{window.OFFLINE=false});
  }
  await m.click('#capGo');await wait(m,()=>!L.cap&&S.branches[0][7].orders.length===1);
  await wait(c,()=>S.branches[0][7].status==='ocupada'&&S.branches[0][7].orders.length===1);ok(true,tag+': el pedido entra a la cuenta de la mesa 7');
  await tab(m,'Pedidos');ok(await m.locator('.ticket:has-text("Mesa 7"):has-text("Lo capturó el personal"):has-text("salsa aparte")').count()===1,tag+': cocina lo ve con su nota y quién lo capturó');
  await adv(m,'Mesa 7',['Empezar a preparar','Marcar listo','Entregado a la mesa']);
  await wait(c,()=>S.branches[0][7].orders[0].status==='entregado');
  await tab(c,'Mesas');await c.click('.tcard:has-text("Mesa 7")');await c.click('text=💰 Cobrar');
  ok(await c.locator('#chGo').isDisabled()&&await c.evaluate(()=>CH.tip)===0,tag+': para cobrar hay que elegir forma de pago; propina empieza en 0');
  await c.click('.choice:has-text("Mixto")');await c.click('.tips >> text=10%');
  await c.fill('[data-pay=Efectivo]','200');ok(await c.locator('#chGo').isDisabled()&&/Falta asignar \$169\.6/.test(await c.locator('#chLeft').innerText()),tag+': mixto pide cuánto con cada forma');
  await c.click('.split:has-text("Tarjeta") >> text=Resto');await shot(c,tag+'-4-cobrar');
  ok(/\$369\.6/.test(await c.locator('.tot.big').innerText()),tag+': total $336 + 10%');
  await c.click('#chGo');await c.waitForSelector('.closecode');
  await c.click('#modalRoot .btn:has-text("Liberar")');await c.click('text=Sí, continuar');await wait(c,()=>S.branches[0][7].status==='libre');ok(true,tag+': mesa cobrada y liberada desde el panel');
  // --- teléfono / mensaje
  await tab(m,'Teléfono');await m.click('#sBody >> text=➕ Nuevo pedido');await m.click('text=Elegir productos');
  await m.waitForSelector('.toast:has-text("nombre del cliente")');ok(true,tag+': exige el nombre');
  await m.click('.choice:has-text("Mensaje")');await m.fill('[data-f=name]','Ana <b>"O\'Neil"</b>');await m.fill('[data-f=phone]','899 000 0000');
  await m.click('.choice:has-text("A domicilio")');ok(await m.inputValue('[data-f=name]')==='Ana <b>"O\'Neil"</b>',tag+': cambiar opciones no borra lo escrito');
  await m.click('text=Elegir productos');await m.waitForSelector('.toast:has-text("dirección")');
  await m.fill('[data-f=address]','Av. Hidalgo 100, Centro');await shot(m,tag+'-5-datos');await m.click('text=Elegir productos');
  await m.click('[data-p=e1]');await m.click('#cpBar');await m.click('#capGo');
  await wait(c,()=>extActive().length===1);ok(await c.evaluate(()=>{const x=extActive()[0];return x.folio===1&&x.delivery==='domicilio'&&x.channel==='mensaje'}),tag+': pedido #1 por mensaje, a domicilio');
  await wait(m,()=>extActive().length===1);
  ok(await m.locator('.xcard b >> nth=0').innerText()==='#1 · Ana <b>"O\'Neil"</b>',tag+': el nombre se muestra como texto');
  await shot(m,tag+'-6-telefono');await m.click('.xcard');await m.click('#modalRoot .btn:has-text("Agregar")');await m.click('[data-p=d2]');await m.click('#cpBar');await m.click('#capGo');
  await wait(m,()=>extActive()[0].orders.length===2);ok(true,tag+': se le agregan productos');
  await tab(m,'Teléfono');await m.click('.xcard');await m.click('#modalRoot >> text=✏️ Datos');await m.fill('[data-f=name]','Ana Ruiz');await m.click('.mf >> text=Guardar');
  await wait(m,()=>extActive()[0].name==='Ana Ruiz');await m.waitForSelector('.modal h3:has-text("Ana Ruiz")');await shot(m,tag+'-7-detalle');await m.evaluate(()=>closeModal());ok(true,tag+': se corrigen los datos');
  await wait(c,()=>extActive()[0].name==='Ana Ruiz'&&extActive()[0].orders.length===2);
  await tab(c,'Teléfono');await c.click('.xcard');await c.click('text=💰 Cobrar');await c.click('.choice:has-text("Efectivo")');await c.click('#chGo');
  await wait(c,()=>extActive()[0].paidAt);ok(true,tag+': se cobra antes de entregar y sigue activo');
  await wait(m,()=>extActive()[0].paidAt);await tab(m,'Pedidos');await shot(m,tag+'-8-cocina');
  for(let i=0;i<2;i++){for(const l of ['Empezar a preparar','Marcar listo','Salió a entrega']){await m.click(`.ticket:has-text("Ana Ruiz") >> text=${l}`);await m.waitForTimeout(700)}}
  await wait(c,()=>extActive().length===0&&extArr()[0].closedAt);ok(true,tag+': pagado y entregado, se cierra solo');
  // cancelar
  await m.evaluate(()=>capNew({kind:'ext',info:{channel:'telefono',delivery:'recoger',name:'Beto',phone:'',address:'',note:''}}));
  await m.click('[data-p=d6]');await m.click('#cpBar');await m.click('#capGo');await wait(c,()=>extActive().length===1&&extActive()[0].folio===2);
  await tab(c,'Teléfono');await c.click('.xcard:has-text("Beto")');await c.click('#modalRoot .btn:has-text("Cancelar")');await c.click('text=Sí, continuar');
  await wait(c,()=>extActive().length===0&&extArr()[1].cancelled);ok(true,tag+': se cancela uno sin pagar');
  // cancelar cuando cocina ya empezó: motivo, PIN de gerente y merma
  await m.evaluate(()=>capNew({kind:'ext',info:{channel:'telefono',delivery:'recoger',name:'Eva',phone:'',address:'',note:''}}));
  await m.click('[data-p=d1]');await m.click('#cpBar');await m.click('#capGo');await wait(m,()=>extActive().length===1);
  await tab(m,'Pedidos');await m.click('.ticket:has-text("Eva") >> text=Empezar a preparar');await wait(c,()=>extActive().length===1&&extActive()[0].orders[0].status==='preparando');
  await tab(c,'Teléfono');await c.click('.xcard:has-text("Eva")');await c.click('#modalRoot .btn:has-text("Cancelar")');
  ok(await c.locator('.mf .btn:has-text("Elige el motivo")').isDisabled()&&await c.locator('text=No se encontró el domicilio').count()===0,tag+': ya empezado, exige motivo (solo los que aplican)');
  await c.click('.choice:has-text("Otro motivo")');await c.click('text=Pedir PIN del gerente');await c.waitForSelector('.toast:has-text("Explica el motivo")');
  await c.fill('#cxNote','se fue');await c.click('.choice:has-text("No pasó por él")');ok(await c.inputValue('#cxNote')==='se fue',tag+': cambiar motivo no borra el comentario');await shot(c,tag+'-11-motivo');
  await c.click('text=Pedir PIN del gerente');const pin=async v=>{for(const d of v)await c.click(`#pinBox [data-k="${d}"]`);if(tag==='servidor')await c.click('#pinBox [data-k="✓"]')};
  await pin('2222');await c.waitForSelector('.toast:has-text("PIN incorrecto"), .shake');await c.waitForFunction(()=>!document.querySelector('.shake'));ok(await c.evaluate(()=>extActive().length)===1,tag+': con PIN incorrecto no se cancela');
  await pin(tag==='servidor'?'3333':'1234');await wait(c,()=>extActive().length===0&&extArr()[2].lost===39);ok(true,tag+': con PIN del gerente se cancela y guarda la merma');
  await c.click('.xcard:has-text("Eva")');ok(/No pasó por él · se fue[\s\S]*Merma: \$39/.test(await c.locator('.modal').innerText()),tag+': el detalle muestra motivo y merma');await c.evaluate(()=>closeModal());
  await shot(c,tag+'-9-terminados');
  await wait(c,()=>S.sales[0].tickets===2);
  ok(await c.evaluate(()=>S.sales[0].total===336+69+49&&S.sales[0].extTotal===118&&S.sales[0].extTickets===1),tag+': las ventas del día suman mesa y teléfono, sin el cancelado');
  // --- corte de caja: fondo 1000 + 200 (mixto) + 118 (teléfono) + 50 entrada - 80 salida = 1288
  await tab(c,'Caja');
  if(tag==='servidor')ok(!/debe haber\s*\$/.test(await c.locator('#sBody').innerText())&&/después de contar/.test(await c.locator('#sBody').innerText()),'cajero no ve cuánto debe haber antes de contar');
  await c.click('text=➕ Entrada');await c.fill('#cfA','50');await c.click('.choice:has-text("Cambio")');ok(await c.inputValue('#cfA')==='50',tag+': elegir concepto no borra la cantidad');await c.click('#cfGo');await wait(c,()=>S.cash[0].open.moves.length===1);
  await c.click('text=➖ Salida');await c.fill('#cfA','80');await c.click('.choice:has-text("Compra o gasto")');await c.fill('#cfN','hielo');await shot(c,tag+'-12-salida');await c.click('#cfGo');await c.waitForSelector('#pinBox');
  await pin(tag==='servidor'?'3333':'1234');await wait(c,()=>S.cash[0].open.moves.length===2);ok(true,tag+': la salida pide PIN del gerente');await shot(c,tag+'-13-caja');
  await c.click('text=Hacer corte y cerrar');await c.click('summary');await c.fill('[data-b="1000"]','1');await c.fill('[data-b="200"]','1');await c.fill('[data-b="20"]','3');ok(await c.inputValue('#cfA')==='1260',tag+': cuenta por billetes');await shot(c,tag+'-14-contar');
  await c.click('#cfGo');await c.click('text=Sí, continuar');await c.waitForSelector('.cash-res:has-text("Faltan $28")');ok(/debe haber\s*\$1,288/.test(await c.locator('.modal').innerText()),tag+': el corte da faltante de $28 sobre $1,288');await shot(c,tag+'-15-corte');
  await c.click('text=📝 Explicar');await c.fill('#cfN','cambio mal dado');await c.click('#cfGo');await c.waitForSelector('.modal >> text=cambio mal dado');ok(true,tag+': se explica la diferencia');await c.evaluate(()=>closeModal());await shot(c,tag+'-16-cortes');
  await tab(c,'Resumen');ok(/Merma[\s\S]*\$39[\s\S]*1 · No pasó por él/.test(await c.locator('#sBody').innerText()),tag+': el resumen muestra la merma del día');await shot(c,tag+'-10-resumen');
}
(async()=>{
  await sql("select private.admin_set_pin(0::smallint,'mesero','1111'),private.admin_set_pin(0::smallint,'cajero','2222'),private.admin_set_pin(0::smallint,'gerente','3333'),private.admin_set_pin(null,'dueno','9090')");
  const b=await chromium.launch();
  try{
    const demo=(async()=>{const X=await device(b,'demo',PHONE,'demo');await X.evaluate(()=>{L.branch=0;L.demo=false;startRole('staff')});await flow(X,X,'demo');})();demo.catch(()=>{});   // a la par del flujo con servidor
    const M=await device(b,'mesero',PHONE),C=await device(b,'cajero',{width:1100,height:800}),A=await device(b,'tablet',{width:1100,height:800});
    await login(M,'mesero','1111');await login(C,'cajero','2222');await wait(M,()=>S.extOn&&SRV.role==='mesero');await wait(C,()=>S.extOn&&SRV.role==='cajero');
    await flow(M,C,'servidor');
    // permisos del mesero
    await M.evaluate(()=>capNew({kind:'ext',info:{channel:'telefono',delivery:'recoger',name:'Caro',phone:'',address:'',note:''}}));await M.click('[data-p=d6]');await M.click('#cpBar');await M.click('#capGo');
    await wait(M,()=>extActive().length===1);await tab(M,'Teléfono');await M.click('.xcard');
    ok(await M.locator('#modalRoot >> text=💰 Cobrar').count()===0&&await M.locator('#modalRoot .btn:has-text("Cancelar")').count()===0,'mesero no ve cobrar ni cancelar');await M.evaluate(()=>closeModal());
    // la tablet de una mesa se entera de lo que captura el personal
    await A.evaluate(async()=>{L.branch=0;const r=await srvPairTry(5,'3333');if(r!==true)throw new Error(r);L.table=5;pairDone()});await wait(A,()=>SRV.role==='mesa'&&rfLoaded);await A.waitForTimeout(600);
    const cap=async()=>{await tab(M,'Mesas');await M.click('.tcard:has-text("Mesa 5")');await M.click('#modalRoot .btn:has-text("pedido")');await M.click('[data-p=d6]');await M.click('#cpBar');await M.click('#capGo')};
    await cap();await A.waitForSelector('text=Aquí está tu cuenta');ok(true,'la tablet de la mesa muestra el pedido que capturó el personal');await A.evaluate(()=>closeModal());
    await wait(M,()=>S.branches[0][5].orders.length===1);await cap();await A.waitForSelector('.toast:has-text("El personal agregó un pedido")');ok(true,'y avisa cuando le agregan otro');
    ok(await A.evaluate(()=>!extActive().length&&!S.extOn),'la tablet no recibe pedidos por teléfono');
    // dueño
    const D=await device(b,'dueño',PHONE);await login(D,'dueno','9090');await wait(D,()=>SRV.role==='dueno'&&S.sales[0].tickets===2);
    ok(/Por teléfono, cobrado\s*\$118/.test(await D.locator('.o-card >> nth=0').innerText()),'el dueño ve lo cobrado por teléfono');ok(/Merma[\s\S]*\$39/.test(await D.locator('.o-card >> nth=0').innerText()),'el dueño ve la merma');ok(/Faltan \$28/.test(await D.locator('.o-card >> nth=0').innerText()),'el dueño ve el corte y el faltante');await D.click('.o-card >> text=Faltan $28');ok(await D.locator('.modal >> text=cambio mal dado').count()===1&&await D.locator('.modal >> text=Corregir').count()===0,'y abre el detalle');await shot(D,'dueno-corte');await D.evaluate(()=>closeModal());await shot(D,'dueno');
    // gerente: corrige el conteo; cobrar con la caja cerrada avisa
    const G=await device(b,'gerente',PHONE);await login(G,'gerente','3333');await wait(G,()=>SRV.role==='gerente'&&S.cash[0]&&S.cash[0].closed.length===1);
    await tab(G,'Caja');await G.click('.xcard');await G.click('text=Corregir conteo');await G.fill('#cfA','1288');await G.fill('#cfN','billete atorado');await G.click('#cfGo');await G.waitForSelector('.cash-res:has-text("Cuadra")');ok(true,'el gerente corrige el conteo');await G.evaluate(()=>closeModal());
    await tab(G,'Mesas');await G.click('.tcard:has-text("Mesa 5")');await G.click('text=💰 Cobrar');ok(await G.locator('.modal >> text=La caja está cerrada').count()===1,'avisa si se va a cobrar con la caja cerrada');await G.evaluate(()=>closeModal());
    // servidor sin la actualización 006: el panel sigue como antes
    await M.evaluate(()=>{const o=rpc;rpc=async(f,a)=>{const r=await o(f,a);if(f==='get_state')delete r.ext;return r}});await wait(M,()=>!S.extOn);
    ok(await M.locator('#sTabs >> text=Teléfono').count()===0&&await M.evaluate(()=>{tableDetail(5);return document.querySelector('#modalRoot').innerText.includes('Agregar al pedido')}),'sin la actualización 006 se oculta Teléfono y sí se puede tomar pedido en mesa');
    await demo;
    ok(errs.length===0,'sin errores de JavaScript '+errs.join(' | '));
    console.log(`  PANTALLAS: ${N} VERIFICACIONES PASARON`);
  }catch(e){for(const c of b.contexts())for(const p of c.pages())if(process.env.LB_SHOTS)await p.screenshot({path:path.join(process.env.LB_SHOTS,'fallo-'+Math.random().toString(36).slice(2,6)+'.png')}).catch(()=>{});throw e}
  finally{await b.close()}
})().catch(e=>{console.error(e.message.split('\n').slice(0,4).join('\n'),(e.stack.match(/test_ui_local.js:\d+/)||[''])[0],errs.join(' | '));process.exit(1)});
