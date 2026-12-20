# Proyecto: Menú digital en tablets – La Barbacheria (demo)

## Preferencias del usuario
- Responder siempre en español.
- Trabaja desde iPhone 15 Pro Max por ahora: entregar un archivo que se abra directo en el móvil (`dist/la-barbacheria-demo.html`).
- Ahorrar créditos sin sacrificar calidad: respuestas concisas, sin subagentes salvo que se pidan,
  y recomendar el modelo/esfuerzo adecuado (Haiku=cambios de texto/precios, Sonnet=funciones, Opus=arquitectura/backend).

## Proyecto
- `index.html`: app completa (tablet de mesa + panel del restaurante), sin dependencias. Usa `logo.jpg` e `img/*.jpg`.
- `tools/build_single.py` → `dist/la-barbacheria-demo.html` (un solo archivo con fotos incrustadas). Correr tras cada cambio.
- Estado compartido en localStorage (demo en un solo dispositivo). Producción: backend en tiempo real (Supabase/Firebase).
- Sucursales: Hidalgo, Morelos, Fuentes (12 mesas c/u). PIN demo: personal 1234, dueño 9999.
- Reglas: "Pedir la cuenta" sólo cuando todos los pedidos están entregados; al pedirla la propina queda fija (tipLocked).
- Roles: tablet de mesa, panel del restaurante, vista del dueño (ventas por sucursal). Tiempo real entre dispositivos pendiente (backend).
- Demo en vivo: https://darkblader36.github.io/la-barbacheria/ (GitHub Pages desde main, repo público).
- PIN anterior: personal 1234. Precios y menú son ilustrativos hasta recibir el menú real.
- Estilo visual: claro, tipo Rappi/DiDi Food (tarjetas con foto, chips de categoría, barra de carrito).
- Fotos: Unsplash (ver `img/CREDITS.md`), son de demostración; reemplazar por fotos propias del restaurante.
- Entorno: sólo se pueden descargar fotos de images.unsplash.com por ID (la búsqueda de Unsplash está bloqueada).
