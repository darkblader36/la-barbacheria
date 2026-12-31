// cortes de la voz (en silencio) y pausa extra en cada uno; lead = silencio inicial
const LEAD=.7,CUTS=[[6.7,.6],[11.2,.5],[18.8,.6],[24.7,.8],[30.1,.6],[35.0,.7],[44.6,.6]],END=48.2,TAIL=2.2;
const T=a=>LEAD+a+CUTS.reduce((s,[c,g])=>s+(a>c?g:0),0),DUR=T(END)+TAIL;
const CAPS=[[.24,1.96,"¡Bienvenidos a La Barbacheria!"],[2.16,4.64,"Pedir desde tu mesa es muy fácil."],[4.72,6.3,"Toca la pantalla para empezar."],
[7.4,8.7,"Elige una categoría,"],[8.76,10.8,"y toca el platillo que se te antoje."],[11.87,13.6,"Escoge tu salsa y tu dip."],[13.84,15.15,"Si quieres algo especial,"],[15.24,16.56,"escríbelo en las notas."],[16.72,18.4,"Luego toca “Agregar”."],
[19.38,20.3,"¿Ya tienes todo?"],[20.56,22.2,"Toca “Ver mi pedido”,"],[22.28,24.3,"revísalo, y envíalo a cocina."],[25.4,27.75,"En “Mi cuenta” ves cómo va tu pedido."],[27.84,29.8,"Y puedes seguir pidiendo cuando quieras."],
[30.6,31.8,"¿Necesitas ayuda?"],[32,34.6,"Toca “Mesero”, y elige lo que te hace falta."],[35.58,36.9,"Cuando te entreguen todo,"],[36.96,39.3,"abre “Mi cuenta” y elige tu propina."],[39.52,40.75,"Toca “Pedir la cuenta”,"],[40.8,42.45,"y dinos cómo vas a pagar."],[42.6,44.4,"Tu mesero llega a cobrarte."],
[45.1,47.15,"¡Listo! Así de fácil."],[47.2,48.4,"¡Buen provecho!"]].map(([a,b,t])=>[T(a)-.05,T(b)+.15,t]);
CAPS.forEach((c,i)=>{if(CAPS[i+1])c[1]=Math.min(Math.max(c[1],c[0]+1.1),CAPS[i+1][0]);if(CAPS[i+1]&&CAPS[i+1][0]-c[1]<.35)c[1]=CAPS[i+1][0]});
const STEPS=[[4.6,"Toca para empezar"],[7.2,"Elige tu platillo"],[11.7,"Hazlo a tu gusto"],[19.2,"Envíalo a cocina"],[25.2,"Mira cómo va"],[30.5,"Pide ayuda"],[35.4,"Pide la cuenta"]].map(([a,t])=>[T(a)-.2,t]);
module.exports={T,DUR,CAPS,STEPS,LEAD,CUTS,END,FPS:30};
