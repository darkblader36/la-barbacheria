# La Barbacheria – Sistema de pedidos en mesa

Documento de arranque para cualquier chat que trabaje en este proyecto. Léelo completo antes de tocar código.

## Preferencias y forma de trabajo
- Responder siempre en español. La persona usuaria trabaja desde iPhone 15 Pro Max.
- Ahorrar créditos sin sacrificar calidad: respuestas concisas, sin subagentes salvo que se pidan.
- Modelo recomendado por tipo de tarea:
  - **Haiku 5.5, esfuerzo bajo:** textos, precios, colores, ajustes chicos.
  - **Sonnet 5.5, esfuerzo medio:** funciones de tamaño medio (pantallas, reglas de negocio).
  - **Opus 5.5, esfuerzo medio:** tiempo real, backend, seguridad, facturación.
- **Copias de seguridad:** cada avance se guarda con commit y push a GitHub. Antes de un cambio grande, avisar.
- **Ramas:** cada módulo se trabaja en su rama `feature/<modulo>` y se integra a `main` cuando funciona y se probó.
- Antes de cerrar un cambio: ejecutar `python3 tools/build_single.py`, probar el flujo afectado y actualizar las secciones "Terminado" y "Pendiente" de este archivo.

## Stack actual
- **Frontend:** HTML, CSS y JavaScript sin frameworks, en un solo archivo `index.html`. Sin paso de compilación.
- **Estado:** `localStorage` (clave `lb_demo_v1`), con sincronización solo dentro del mismo navegador (`BroadcastChannel` y evento `storage`).
- **Empaquetado:** `tools/build_single.py` genera `dist/la-barbacheria-demo.html`, un solo archivo con logo y fotos incrustados, para abrir en el celular.
- **Demo publicada:** GitHub Pages desde `main`: https://darkblader36.github.io/la-barbacheria/ (repositorio público).
- **Servidor (integrado a `main`; desarrollo en `feature/servidor`):** Supabase (Postgres + Realtime + RLS), proyecto `La Barbacheria` en us-east-1. Librería `vendor/supabase.js` incluida en el repositorio. Esquema en `supabase/schema.sql`; ver `supabase/README.md`. Elegido sobre Firebase por ser relacional (reportes, corte de caja, facturas, auditoría), costo predecible y código abierto.
- **Por definir:** impresión de tickets, PAC para facturación.
- **Requisito fundamental:** el sistema debe funcionar sin internet (ver pendientes). Nunca guardar claves secretas en este repositorio, que es público.

## Estructura de carpetas
```
index.html                 app completa: tablet de mesa, panel del restaurante y vista del dueño
logo.jpg                   logo oficial
img/                       fotos de demostración (Unsplash) y img/CREDITS.md con sus créditos
dist/                      versión de un solo archivo para el celular (generada)
video/                     tutorial para clientes (mp4 y srt); video/fuente/ para rehacerlo
tools/build_single.py      genera dist/
tools/gen_menu_seed.py     genera supabase/seed_menu.sql desde MENU de index.html
tools/test_server.sh       prueba el esquema en un Postgres local (165 pruebas; LB_BASE=<commit> prueba las migraciones; LB_UI=1 prueba las pantallas; LB_PORT=<puerto> permite correr varias a la vez)
tools/test_ui_local.js     pantallas reales contra el Postgres local, sin Supabase (78 verificaciones; la llama LB_UI=1 tools/test_server.sh)
tools/test_e2e.js          prueba de punta a punta contra Supabase (sucursal de pruebas)
vendor/supabase.js         librería oficial supabase-js (MIT), incluida para no depender de otro sitio
supabase/schema.sql        tablas, RLS, funciones del negocio y tiempo real
supabase/seed_menu.sql     menú y precios para el servidor (generado)
supabase/migrations/       cambios cortos para una base ya instalada (pegar en SQL Editor)
supabase/README.md         instalación en Supabase y permisos por rol
supabase/tests/            simulación mínima de Supabase y prueba del flujo
CLAUDE.md                  este archivo
```

## Modelo de datos

### Actual (demo, en localStorage)
Sin base de datos todavía. Forma del objeto guardado en `lb_demo_v1`:
```
{
  branches: { "0".."2": { "1".."12": Mesa } },   // 0 Hidalgo, 1 Morelos, 2 Fuentes
  off:      { [productId]: true },               // productos agotados
  sales:    { "0".."2": { total, tickets, tips, desserts, extTotal, extTickets } },
  ext:      { "0".."2": [ PedidoTel ] }            // teléfono o mensaje
  cash:     { "0".."2": { open: Turno | null, loose, looseAt, closed: [Corte] } }   // caja; loose = cobrado con la caja cerrada
}

PedidoTel = { visitId, folio, channel, delivery, name, phone, address, note, openedAt, paidAt, closedAt, cancelled, method, tipPct, orders, reason, reasonNote, lost }   // lost: merma, null si cocina no había empezado

Mesa = {
  status: "libre" | "ocupada" | "cuenta" | "pagada",
  orders: [ { id, time, status: "nuevo" | "preparando" | "listo" | "entregado", items: [Item] } ],
  calls:  [ { id, time, reason } ],            // llamados al mesero
  tipPct, tipLocked, method, billAt, paidAt, closeCode, openedAt
}

Item = { pid, name, price, extra, qty, opts: [], note, cat }
```
El menú (`MENU`), las categorías (`CATS`) y las promociones (`SLIDES`) están como constantes en `index.html`.

### Servidor (`supabase/schema.sql`)
- Tablas: `branches`, `tables` (estado actual), `visits` (de abrir a liberar la mesa: propina, método, totales), `orders`, `order_items`, `calls`, `payments`, `visit_secrets` (código de cierre, solo personal), `menu_items`, `menu_extras`, `sold_out` (por sucursal), `role_pins` (hash), `sessions` (dispositivo → rol), `pin_attempts`, `audit_log`.
- `ext_orders`: datos del cliente de pedidos por teléfono o mensaje. Cada uno es una `visit` con `table_no = 0` (sin fila en `tables`), así entra solo en las ventas del día. Se cierra cuando está pagado y entregado.
- `cash_sessions` (turnos de caja, uno abierto por sucursal) y `cash_moves` (entradas y salidas). Un trigger liga cada fila de `payments` al turno abierto (`cash_id`); si no hay, queda sin ligar y se avisa. Nadie lee estas tablas directo: solo por `get_state().cash`. Al cobrar mixto o dividido se guarda una fila de `payments` por forma de pago.
- Roles: `mesa` (tablet vinculada), `mesero`, `cajero`, `gerente`, `dueno`. PIN por rol y sucursal; el del dueño es global.
- Las tablas solo se leen (RLS por rol y sucursal). Todo cambio pasa por funciones RPC que validan, calculan precios y totales, y escriben en `audit_log`.
- `get_state()` devuelve todo lo visible para el dispositivo, con forma parecida al estado de la demo.
- Pedidos y llamados usan uuid generado en el dispositivo: reenvíos sin duplicar (base para la cola sin internet).
- Planeado después: `menu_categories`, `menu_options`, `staff` por empleado, `cash_sessions`, `invoices`.

## Terminado y funcional (demo)
- Asistente de inicio por pasos: rol, sucursal y mesa. PIN del personal `1234` y PIN del dueño `9999`.
- Menú por categorías con buscador, promociones con foto y productos agotados.
- Personalización: salsas (hasta 2), dip, extras de hamburguesa y notas para cocina.
- Carrito, envío a cocina y sugerencias de bebida y postre.
- Cuenta del cliente con estado de cada pedido, subtotal, propina (0, 10, 15, 20 o una cantidad libre) y total.
- "Pedir la cuenta" solo aparece cuando todos los pedidos están entregados. Al pedirla, la propina queda fija.
- Forma de pago: efectivo, tarjeta, mixto o dividir cuenta.
- Panel del restaurante: pedidos en tres columnas (nuevos, en preparación, listos), alertas con sonido, mapa de mesas, cobro, agotados y resumen.
- Cierre de mesa con código de 4 dígitos.
- Modo kiosco: la tablet no sale del menú. Menú secreto: mantener el logo 5 segundos + PIN del gerente (pasar la cuenta a otra mesa, cambiar la tablet de mesa o sucursal, recargar, desvincular).
- Personal captura pedidos: en Mesas → mesa → "✍️ Tomar pedido" (cliente que no usa la tablet), y en la pestaña "📞 Teléfono" (llamadas y mensajes: nombre, teléfono, para recoger o a domicilio, nota; folio del día). Captura: mesero o más. Cobrar (con forma de pago y propina) y cancelar: cajero o más. Si cocina ya empezó, cancelar pide motivo y PIN del gerente, y se registra como merma del día (Resumen y dueño); un pedido pagado no se cancela.
- Corte de caja (pestaña "💵 Caja", cajero o más): abrir con fondo, entradas, salidas (PIN del gerente), corte con conteo a ciegas (el cajero ve lo esperado hasta cerrar; el gerente siempre), faltante o sobrante, comentario, y corrección del conteo por gerente. Cobrar con la caja cerrada se permite pero avisa. El dueño ve la caja y los últimos cortes de cada sucursal.
- Vista del dueño: recaudado del día por sucursal, mesas abiertas, propinas y ticket promedio (solo dentro del mismo dispositivo).
- Firma "**Salinas** Systems Works" (blanca, discreta) en la portada de la tablet de mesa, abajo a la derecha.
- Video tutorial para clientes de mesa (`video/tutorial-clientes.mp4`: 55 s, 1920×1080, voz de ElevenLabs "Diana", subtítulos incrustados). Si cambian las pantallas de la tablet, rehacerlo con `video/fuente/`. Se ve desde el botón "❓ ¿Cómo funciona?" del menú, junto a "Mesero" (`openHow`; en celular solo el ícono): requiere internet y al terminar regresa solo al menú.
- Diálogos propios (no los del navegador) y funcionamiento aunque el navegador bloquee el almacenamiento.
- Servidor (integrado a `main`): Supabase instalado; cada dispositivo elige Demo o Restaurante (servidor); la app funciona en modo servidor con PIN por rol, vinculación de tablets y tiempo real entre dispositivos, probado con tres dispositivos simulados.

## Servidor: avances (rama `feature/servidor`)
- [x] **Avance 1:** esquema, reglas de seguridad, funciones y prueba local (`tools/test_server.sh`, hoy 165 pruebas: permisos por rol y sucursal, precios del servidor, pedidos sin duplicar, propina fija, cobro, cierre con código, bloqueo de PIN).
- [x] **Avance 2:** modo por dispositivo en `index.html`: "Demo" (localStorage, igual que antes) o "Restaurante (servidor)". En modo servidor no se escribe `lb_demo_v1`.
- [x] **Avance 3:** acceso con PIN verificado por el servidor (mesero, cajero, gerente por sucursal; dueño global) y vinculación de tablets con PIN de gerente. El rol lo dicta el servidor y sobrevive a recargas. Salir pide PIN.
- [x] **Avance 4:** tiempo real por sucursal (Supabase Realtime, aviso en ~1 s) con lectura de respaldo cada 20 s; indicador "En línea / Sin conexión"; bandeja de pedidos por enviar que se reintenta sin duplicar.
- [x] Integrado a `main` (publicado en GitHub Pages); la demo sigue siendo el modo por defecto.
- [x] **Ajustes tras la prueba real:** estado del pedido en vivo en la cuenta y aviso "¡Tu pedido está listo!"; una sola tablet por mesa (avisa "Ya vinculada" y permite reemplazar con PIN); al cambiar de mesa la cuenta abierta se mueve con la tablet (otra sucursal pide PIN del dueño); botón ↔️ Mover mesa (cajero o más) y pestaña 🛠️ Correcciones (gerente o más) para corregir cuentas del día, todo en `audit_log`. Aplicado en Supabase con `supabase/migrations/002_menu_gerente.sql` y probado; integrado a `main`.
- [x] **Mover mesa, corrección tras la prueba real:** al mover una cuenta, la tablet de la mesa de origen avisa "Tu cuenta pasó a la mesa N" y queda lista para nuevos clientes; la cuenta se ve en la tablet de la mesa destino; el panel marca las mesas "sin tablet" y pide confirmar. Aplicado en Supabase (`supabase/migrations/003_aviso_mover.sql`), probado e integrado a `main`.
- [x] **Cambio de lugar de clientes y logo:** la tablet de la mesa destino avisa "Aquí está tu cuenta" con botón para verla; el logo ya no abre el menú de imagen (descargar / abrir en pestaña) al mantenerlo presionado en iPhone ni Android.
- [x] **Pasar la cuenta desde la tablet:** el menú del gerente de la tablet tiene "📤 Pasar la cuenta a otra mesa" (clientes que se cambian de mesa; la tablet se queda) además de "🔁 Cambiar esta tablet de mesa o sucursal" (la tablet se mueve con su cuenta). Aplicado en Supabase (`supabase/migrations/004_pasar_cuenta.sql`), probado e integrado a `main`.
- [x] **Mesa abierta sin pedidos:** al tocar la bienvenida la tablet abre la mesa; si no tiene pedidos, llamados ni pagos, cuenta como libre al pasar o mover una cuenta (la apertura vacía se cancela y queda en `audit_log` como `cancelar_mesa_vacia`). Aplicado en Supabase (`supabase/migrations/005_mesa_vacia.sql`), probado e integrado a `main`.
- [x] **Pedidos capturados por el personal:** tomar pedido en mesa, pestaña 📞 Teléfono (llamadas y mensajes) y cobro desde el panel con forma de pago y propina. Aplicado en Supabase (`supabase/migrations/006_pedidos_personal.sql`), probado e integrado a `main`.
- [x] **Cancelar por teléfono con motivo, PIN y merma:** aplicado en Supabase (`supabase/migrations/007_cancelar_con_pin.sql`), probado e integrado a `main`. `get_state().ver` indica la última actualización aplicada (007 = 7).
- [x] **Avance 5:** la persona usuaria probó con varios dispositivos reales y reportó que todo funciona.
- [x] **Corte de caja:** aplicado en Supabase (`supabase/migrations/008_corte_caja.sql`), probado e integrado a `main` (`get_state().ver` = 8). Confirmado: cada sucursal tiene una sola caja y 2 turnos al día (un corte por turno; ya soportado).
- Proyecto Supabase `La Barbacheria` (us-east-1): esquema, menú, PIN de las 3 sucursales y acceso anónimo listos. La URL y la clave *publishable* están en `index.html` (son públicas).
- Sucursal de pruebas `9 · Pruebas (no usar)` con 2 mesas y PIN aleatorios fuera del repositorio; la app no la muestra ni la suma. Prueba: `tools/test_e2e.js` (53 verificaciones con cuatro dispositivos simulados: vinculación, una tablet por mesa, menú secreto, cambio de mesa con su cuenta, mover mesa por cajero con aviso en la tablet de origen y en la de destino, pasar la cuenta desde el menú del gerente, PIN, pedido en vivo, precios del servidor, cocina, llamado, cuenta, permisos de cobro, código de cierre, recarga).
- Pendiente: probar la vista del dueño con su PIN real; revocar el token de la API de Supabase.

## Pendiente, en orden
1. **Servidor en tiempo real**: base de datos, sincronización entre tablets, panel y dueño, y acceso por PIN y rol. *Opus, esfuerzo medio. Prerrequisito de todo lo siguiente. En curso (ver avances arriba).*
2. **Funcionamiento sin internet**: PWA con service worker y cola local de pedidos que se sincroniza al volver la conexión. *Opus, esfuerzo medio. Requiere el punto 1.* **Decisión tomada:** en cada sucursal, router con respaldo automático 4G/5G (unos 1,000 a 1,500 MXN más plan de datos), porque mantiene a tablets, panel y dueño conectados en tiempo real desde cualquier lugar. Revisar antes la señal celular de cada local. Una mini PC local queda como opción futura solo si se necesita operar sin internet ni red celular.
3. ~~**Admin con pedidos de mesa**~~: hecho (ver avances).
4. **Registro de cambios y permisos por empleado**: quién modificó o canceló cada pedido, y qué puede hacer cada rol (mesero, cajero, gerente). *Sonnet, esfuerzo medio.*
5. ~~**Corte de caja**~~: hecho (ver avances).
6. **Tickets**: ticket de cuenta con código QR de autofactura, y comanda para cocina. Impresión desde el navegador en 58 u 80 mm. *Sonnet, esfuerzo medio.*
7. **Autofactura**: el cliente escanea el QR, captura sus datos fiscales y el sistema timbra la factura mediante un PAC. *Opus, esfuerzo medio. Revisada por contador.*
8. **Descuentos y cortesías** con autorización de gerente. *Sonnet, esfuerzo bajo a medio.*
9. **Cambiar, unir y dividir mesas** desde el panel. *Sonnet, esfuerzo medio.*
10. **Reportes** por producto, hora y sucursal, y vista del dueño en tiempo real desde su celular. *Sonnet, esfuerzo medio. Depende del punto 1.*
11. **Pedidos para llevar**: los de teléfono y mensaje ya están. *Por decidir por la persona usuaria: costo de envío a domicilio; por ahora no se cobra.*
12. **Menú real**: nombres, descripciones, precios, salsas y fotos propias. *Haiku, esfuerzo bajo. Puede hacerse en cualquier momento.*

## Datos que faltan del restaurante
- Menú real con precios y salsas, y fotos propias de los platillos.
- Modelo de impresora de tickets (y si es térmica directa o por navegador).
- Si ya trabajan con contador y con un PAC.
- Si hoy usan algún sistema de caja o punto de venta.
- Número de mesas por sucursal, si no son 12.

## Reglas para cada chat
- Al empezar: leer este archivo, revisar `git log` y crear o retomar la rama del módulo.
- Al terminar: build, prueba del flujo, actualizar "Terminado" y "Pendiente", commit y push.
- Si se cambia `supabase/schema.sql` o el menú: `python3 tools/gen_menu_seed.py` y `tools/test_server.sh` (requiere `apt-get install postgresql`). Si la base de Supabase ya está instalada, agregar además un archivo corto en `supabase/migrations/` (pegar el esquema completo desde el iPhone se corta) y probarlo con `LB_BASE=<commit aplicado> tools/test_server.sh`.
- Nunca borrar datos de la demo (`lb_demo_v1`) ni del servidor salvo que sea indispensable y la persona usuaria lo apruebe.
