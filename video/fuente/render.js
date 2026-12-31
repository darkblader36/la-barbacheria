const {chromium}=require('playwright'),fs=require('fs'),C=require('./common.js');
const [,,mode,wi,wn]=process.argv;const N=Math.round(C.DUR*C.FPS);
(async()=>{const b=await chromium.launch(),ctx=await b.newContext({viewport:{width:1920,height:1080},locale:'es-MX',timezoneId:'America/Matamoros'}),p=await ctx.newPage();
 await ctx.route('**/stage.html',r=>r.fulfill({contentType:'text/html',body:fs.readFileSync(__dirname+'/stage.html','utf8')}));
 p.on('pageerror',e=>console.log('ERR',e.message));
 await p.clock.install({time:new Date('2026-12-30T14:05:00-06:00')});
 await p.goto('http://localhost:8765/stage.html');await p.clock.runFor(500);
 await p.evaluate(({c,k})=>{delete W().Element.prototype.requestFullscreen;delete W().Element.prototype.webkitRequestFullscreen;init(c);const T=a=>k.LEAD+a+k.CUTS.reduce((s,[q,g])=>s+(a>q?g:0),0);build(T);W().eval('L.branch=0;L.table=5;L.demo=false;startRole("mesa")')},{c:{CAPS:C.CAPS,STEPS:C.STEPS,DUR:C.DUR,ENDT:C.T(45.95)},k:{LEAD:C.LEAD,CUTS:C.CUTS}});
 await p.evaluate(async()=>{await Promise.all([1,2].map(i=>Promise.all(W().eval('MENU.map(m=>imgUrl("img/"+m.id+".jpg")).concat(SLIDES.map(s=>imgUrl(s.img)))').map(u=>{const i=new (W().Image)();i.src=u;return i.decode().catch(()=>{})}))));await document.fonts.ready});
 const stills=mode==='stills'?new Set(process.argv[3].split(',').map(x=>Math.round(x*C.FPS))):null;
 const lo=stills?0:Math.floor(N*wi/wn),hi=stills?Math.max(...stills)+1:Math.floor(N*(+wi+1)/wn);let acc=0;
 for(let f=0;f<hi;f++){const t=f/C.FPS,ms=Math.round(t*1000);await p.clock.runFor(ms-acc);acc=ms;
  const shoot=stills?stills.has(f):f>=lo;
  await p.evaluate(t=>step(t),t);
  if(shoot)await p.screenshot({path:`${stills?'st':'fr'}/${String(f).padStart(5,'0')}.jpg`,type:'jpeg',quality:93})}
 await b.close()})().catch(e=>{console.error(e.message);process.exit(1)});
