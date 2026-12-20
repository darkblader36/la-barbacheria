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
- **Servidor (en construcción, rama `feature/servidor`):** Supabase (Postgres + Realtime + RLS). Esquema en `supabase/schema.sql`; ver `supabase/README.md`. Elegido sobre Firebase por ser relacional (reportes, corte de caja, facturas, auditoría), costo predecible y código abierto.
- **Por definir:** impresión de tickets, PAC para facturación.
- **Requisito fundamental:** el sistema debe funcionar sin internet (ver pendientes). Nunca guardar claves secretas en este repositorio, que es público.

## Estructura de carpetas
```
index.html                 app completa: tablet de mesa, panel del restaurante y vista del dueño
logo.jpg                   logo oficial
img/                       fotos de demostración (Unsplash) y img/CREDITS.md con sus créditos
dist/                      versión de un solo archivo para el celular (generada)
tools/build_single.py      genera dist/
tools/gen_menu_seed.py     genera supabase/seed_menu.sql desde MENU de index.html
tools/test_server.sh       prueba el esquema en un Postgres local (48 pruebas)
supabase/schema.sql        tablas, RLS, funciones del negocio y tiempo real
supabase/seed_menu.sql     menú y precios para el servidor (generado)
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
  sales:    { "0".."2": { total, tickets, tips, desserts } }
}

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
- Modo kiosco: no se sale del menú sin PIN (mantener el logo 3 segundos).
- Vista del dueño: recaudado del día por sucursal, mesas abiertas, propinas y ticket promedio (solo dentro del mismo dispositivo).
- Diálogos propios (no los del navegador) y funcionamiento aunque el navegador bloquee el almacenamiento.
- Servidor, avance 1 (rama `feature/servidor`, sin integrar todavía): esquema de Supabase probado localmente. La app todavía no lo usa.

## Servidor: avances (rama `feature/servidor`)
- [x] **Avance 1:** esquema, reglas de seguridad, funciones y prueba local (`tools/test_server.sh`, 48 pruebas: permisos por rol y sucursal, precios del servidor, pedidos sin duplicar, propina fija, cobro, cierre con código, bloqueo de PIN).
- [ ] **Avance 2:** capa de datos en `index.html` con modo demo (localStorage, sin tocar sus datos) y modo servidor.
- [ ] **Avance 3:** pantallas de acceso con PIN y vinculación de tablets.
- [ ] **Avance 4:** tiempo real en panel y vista del dueño.
- [ ] **Avance 5:** prueba con 2 o 3 dispositivos e integración a `main`.
- Proyecto Supabase creado (us-east-1). Esquema, menú y tiempo real cargados y verificados (15 tablas, 30 productos, 36 mesas, 17 funciones).
- Pendiente del usuario: activar **Anonymous Sign-Ins** en el panel (Authentication → Providers), cargar los PIN con `admin_set_pin` y mandar la Project URL y la anon key. La API no tiene permiso para cambiar esa opción.
- Acceso de Claude a Supabase: token temporal en el entorno, a revocar al terminar.

## Pendiente, en orden
1. **Servidor en tiempo real**: base de datos, sincronización entre tablets, panel y dueño, y acceso por PIN y rol. *Opus, esfuerzo medio. Prerrequisito de todo lo siguiente. En curso (ver avances arriba).*
2. **Funcionamiento sin internet**: PWA con service worker y cola local de pedidos que se sincroniza al volver la conexión. *Opus, esfuerzo medio. Requiere el punto 1.* **Decisión tomada:** en cada sucursal, router con respaldo automático 4G/5G (unos 1,000 a 1,500 MXN más plan de datos), porque mantiene a tablets, panel y dueño conectados en tiempo real desde cualquier lugar. Revisar antes la señal celular de cada local. Una mini PC local queda como opción futura solo si se necesita operar sin internet ni red celular.
3. **Admin con pedidos de mesa**: el personal captura pedidos de clientes que no usan la tablet, y todas las ventas quedan registradas. *Sonnet, esfuerzo medio.*
4. **Registro de cambios y permisos por empleado**: quién modificó o canceló cada pedido, y qué puede hacer cada rol (mesero, cajero, gerente). *Sonnet, esfuerzo medio.*
5. **Corte de caja**: apertura y cierre de turno, efectivo contra tarjeta, faltantes y sobrantes. *Sonnet, esfuerzo medio.*
6. **Tickets**: ticket de cuenta con código QR de autofactura, y comanda para cocina. Impresión desde el navegador en 58 u 80 mm. *Sonnet, esfuerzo medio.*
7. **Autofactura**: el cliente escanea el QR, captura sus datos fiscales y el sistema timbra la factura mediante un PAC. *Opus, esfuerzo medio. Revisada por contador.*
8. **Descuentos y cortesías** con autorización de gerente. *Sonnet, esfuerzo bajo a medio.*
9. **Cambiar, unir y dividir mesas** desde el panel. *Sonnet, esfuerzo medio.*
10. **Reportes** por producto, hora y sucursal, y vista del dueño en tiempo real desde su celular. *Sonnet, esfuerzo medio. Depende del punto 1.*
11. **Pedidos para llevar**. *Pendiente de decisión.*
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
- Si se cambia `supabase/schema.sql` o el menú: `python3 tools/gen_menu_seed.py` y `tools/test_server.sh` (requiere `apt-get install postgresql`).
- Nunca borrar datos de la demo (`lb_demo_v1`) ni del servidor salvo que sea indispensable y la persona usuaria lo apruebe.
