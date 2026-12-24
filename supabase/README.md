# Servidor (Supabase)

| Archivo | Qué es |
|---|---|
| `schema.sql` | Tablas, reglas de seguridad (RLS), funciones del negocio y tiempo real. Se puede ejecutar varias veces sin borrar datos. |
| `seed_menu.sql` | Productos y precios. **Generado** con `python3 tools/gen_menu_seed.py` desde `index.html`. |
| `tests/` | Prueba local (no se ejecuta en Supabase): `tools/test_server.sh`. |

**Nunca** se guardan aquí PIN, contraseñas ni la `service_role key`. La `Project URL` y la `anon public key` sí pueden ir en la app: son públicas y la seguridad la ponen las reglas del servidor.

## Instalar en Supabase (una sola vez)

1. **Activar acceso anónimo:** Authentication → Sign In / Providers → **Allow anonymous sign-ins** → activar → Save.
2. **Crear tablas:** SQL Editor → New query → pegar todo `schema.sql` → **Run**.
3. **Cargar menú:** New query → pegar `seed_menu.sql` → **Run**.
4. **Poner los PIN** (escríbelos solo en Supabase, nunca en el repositorio). New query → pegar, cambiar los números → **Run**:

```sql
-- sucursales: 0 Hidalgo, 1 Morelos, 2 Fuentes
select private.admin_set_pin(0::smallint, 'mesero',  '____');
select private.admin_set_pin(0::smallint, 'cajero',  '____');
select private.admin_set_pin(0::smallint, 'gerente', '______');
select private.admin_set_pin(1::smallint, 'mesero',  '____');
select private.admin_set_pin(1::smallint, 'cajero',  '____');
select private.admin_set_pin(1::smallint, 'gerente', '______');
select private.admin_set_pin(2::smallint, 'mesero',  '____');
select private.admin_set_pin(2::smallint, 'cajero',  '____');
select private.admin_set_pin(2::smallint, 'gerente', '______');
select private.admin_set_pin(null,        'dueno',   '______');
```

PIN de 4 a 8 dígitos. Se recomiendan **6 dígitos** para gerente y dueño.

## Cómo funciona

- **Dispositivos:** cada uno entra como usuario anónimo de Supabase y luego se identifica:
  - Personal y dueño: `login_pin(sucursal, rol, pin)`. Sesión de 16 h (dueño: 30 días).
  - Tablet de mesa: `pair_table(sucursal, mesa, pin_de_gerente)`, una sola vez (dura 1 año).
- **Roles:** `mesa` < `mesero` < `cajero` < `gerente` < `dueno`.

| Acción | Quién |
|---|---|
| Pedir, llamar al mesero, propina, pedir cuenta, cerrar con código | Tablet de su propia mesa |
| Cambiar estado de pedidos, atender llamados, agotados, capturar pedidos (mesa, teléfono o mensaje) | Mesero o más |
| Cobrar, ver ventas del día, liberar mesa sin pagar, cancelar pedidos por teléfono (si cocina ya empezó: motivo y PIN de gerente), abrir y cerrar caja (sacar efectivo: PIN de gerente) | Cajero o más |
| Cancelar pedidos, cambiar PIN de su sucursal, ver registro de cambios | Gerente o más |
| Todas las sucursales, todos los PIN | Dueño |

- **Lectura:** `get_state()` devuelve en una llamada todo lo que ese dispositivo puede ver. El tiempo real avisa cuando algo cambia y la app vuelve a pedirlo.
- **Escritura:** solo por funciones (`place_order`, `set_order_status`, `confirm_paid`…). Validan rol, sucursal y reglas, calculan precios y totales, y registran todo en `audit_log`.
- **Sin internet (futuro):** pedidos y llamados llevan un id generado en la tablet; si se reenvían, no se duplican.
- **Freno a PIN adivinados:** 5 fallos por dispositivo o 30 por rol y sucursal en 10 minutos bloquean temporalmente.
- **Hora:** las ventas "del día" usan la zona de Reynosa (`America/Matamoros`).
