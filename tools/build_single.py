"""Genera dist/la-barbacheria-demo.html: un solo archivo con logo y fotos incluidas (para abrir en el celular)."""
import base64,glob,os
root=os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
b64=lambda f:"data:image/jpeg;base64,"+base64.b64encode(open(f,"rb").read()).decode()
html=open(f"{root}/index.html").read().replace('src="logo.jpg"','src="%s"'%b64(f"{root}/logo.jpg"))
imgs={os.path.basename(f)[:-4]:b64(f) for f in sorted(glob.glob(f"{root}/img/*.jpg"))}
import json
html=html.replace("<script>\n","<script>window.IMG=%s;\n"%json.dumps(imgs),1)
# librería del servidor incluida en el mismo archivo (funciona sin descargar nada más)
tag='<script src="vendor/supabase.js"></script>'
assert tag in html
html=html.replace(tag,"<script>"+open(f"{root}/vendor/supabase.js").read()+"</script>")
open(f"{root}/dist/la-barbacheria-demo.html","w").write(html)
print("ok",round(len(html)/1e6,1),"MB")
