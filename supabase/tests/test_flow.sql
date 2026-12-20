-- Prueba del flujo completo con roles y ataques. Se detiene al primer error inesperado.
\set ON_ERROR_STOP on
\set QUIET on
-- dispositivos de prueba
insert into auth.users values ('00000000-0000-0000-0000-00000000000a'),  -- tablet H-5
  ('00000000-0000-0000-0000-00000000000b'),  -- mesero Hidalgo
  ('00000000-0000-0000-0000-00000000000c'),  -- cajero Hidalgo
  ('00000000-0000-0000-0000-00000000000d'),  -- dueño
  ('00000000-0000-0000-0000-00000000000e'),  -- atacante
  ('00000000-0000-0000-0000-00000000000f')   -- mesero Morelos
on conflict do nothing;
-- PIN de PRUEBA (solo en este Postgres local)
select private.admin_set_pin(0::smallint,'mesero','1111'), private.admin_set_pin(0::smallint,'cajero','2222'),
       private.admin_set_pin(0::smallint,'gerente','3333'), private.admin_set_pin(null,'dueno','9090'),
       private.admin_set_pin(1::smallint,'mesero','5555');

create or replace function pg_temp.as_dev(u text) returns void language sql as
  $$ select set_config('test.uid', '00000000-0000-0000-0000-0000000000' || u, false) $$;
create or replace function pg_temp.ok(cond boolean, msg text) returns void language plpgsql as
  $$ begin if not cond then raise exception 'FALLÓ: %', msg; end if; raise notice 'ok  %', msg; end $$;
-- espera un error: ejecuta sql y verifica que falle
create or replace function pg_temp.fails(q text, msg text) returns void language plpgsql as $$
begin
  begin execute q; exception when others then raise notice 'ok  % (rechazado: %)', msg, sqlerrm; return; end;
  raise exception 'FALLÓ: debía rechazarse: %', msg;
end $$;

set role authenticated;

-- 1. Acceso
select pg_temp.as_dev('0e');
select pg_temp.ok((public.login_pin(0::smallint,'gerente','0000')->>'ok')::boolean = false, 'PIN incorrecto rechazado');
select pg_temp.ok(public.get_state()->'session' = 'null'::jsonb, 'sin sesión no ve nada');
select pg_temp.ok((select count(*) from public.tables) = 0, 'sin sesión: RLS oculta mesas');
select pg_temp.fails($q$select public.place_order(gen_random_uuid(), '[{"pid":"b1","qty":1}]')$q$, 'sin sesión no puede pedir');
select public.login_pin(0::smallint,'gerente','0001'), public.login_pin(0::smallint,'gerente','0002'),
       public.login_pin(0::smallint,'gerente','0003'), public.login_pin(0::smallint,'gerente','0004');
select pg_temp.ok(public.login_pin(0::smallint,'gerente','3333')->>'error' = 'bloqueado', 'bloqueo tras 5 fallos, aun con PIN correcto');

select pg_temp.as_dev('0a');
select pg_temp.ok((public.pair_table(0::smallint,5::smallint,'1111')->>'ok')::boolean = false, 'PIN de mesero no vincula tablet');
select pg_temp.ok((public.pair_table(0::smallint,5::smallint,'3333')->>'ok')::boolean, 'gerente vincula tablet a Hidalgo mesa 5');
select pg_temp.as_dev('0b'); select pg_temp.ok((public.login_pin(0::smallint,'mesero','1111')->>'ok')::boolean, 'mesero Hidalgo entra');
select pg_temp.as_dev('0c'); select pg_temp.ok((public.login_pin(0::smallint,'cajero','2222')->>'ok')::boolean, 'cajero Hidalgo entra');
select pg_temp.as_dev('0d'); select pg_temp.ok((public.login_pin(2::smallint,'dueno','9090')->>'ok')::boolean, 'dueño entra');
select pg_temp.as_dev('0f'); select pg_temp.ok((public.login_pin(1::smallint,'mesero','5555')->>'ok')::boolean, 'mesero Morelos entra');
select pg_temp.ok((public.login_pin(0::smallint,'mesero','5555')->>'ok')::boolean = false, 'PIN de Morelos no sirve en Hidalgo');
select public.login_pin(1::smallint,'mesero','5555');

-- 2. Tablet: pedido, precios del servidor, idempotencia
select pg_temp.as_dev('0a');
select pg_temp.ok((select count(*) from public.tables) = 1, 'tablet solo ve su mesa');
select public.open_table();
select public.place_order('11111111-1111-1111-1111-111111111111',
  '[{"pid":"h1","qty":2,"opts":["Tocino extra","Queso extra"],"note":"sin hielo","price":0},{"pid":"d1","qty":1}]');
select pg_temp.ok((public.place_order('11111111-1111-1111-1111-111111111111','[{"pid":"h1","qty":2}]')->>'duplicado')::boolean,
  'reenvío del mismo pedido no duplica');
select pg_temp.ok((select sum((unit_price+extra)*qty) from public.order_items) = 2*(149+25+15)+39,
  'precio calculado por el servidor (ignora "price":0 de la tablet)');
select pg_temp.fails($q$select public.place_order(gen_random_uuid(), '[{"pid":"zzz","qty":1}]')$q$, 'producto inexistente');
select pg_temp.fails($q$select public.place_order(gen_random_uuid(), '[{"pid":"b1","qty":999}]')$q$, 'cantidad absurda');
select pg_temp.fails($q$select public.place_order(gen_random_uuid(), '[{"pid":"b1","qty":1}]', 0::smallint, 7::smallint)$q$,
  'tablet no puede pedir para otra mesa');
select pg_temp.ok((select count(*) from public.orders where table_no = 7) = 0, 'mesa 7 sin pedidos ajenos');
select pg_temp.fails($q$select public.set_order_status('11111111-1111-1111-1111-111111111111','entregado')$q$, 'tablet no cambia estados de cocina');
select public.call_waiter('22222222-2222-2222-2222-222222222222','Necesito servilletas');
select public.set_tip(15::smallint);
select pg_temp.fails($q$select public.request_bill('Tarjeta')$q$, 'no puede pedir cuenta con pedidos sin entregar');
select pg_temp.ok((public.get_state()#>>'{tables,0,close_code}') is null, 'tablet nunca ve el código de cierre');

-- 3. Mesero Morelos no ve ni toca Hidalgo
select pg_temp.as_dev('0f');
select pg_temp.ok((select count(*) from public.orders) = 0, 'mesero de Morelos no ve pedidos de Hidalgo');
select pg_temp.fails($q$select public.set_order_status('11111111-1111-1111-1111-111111111111','listo')$q$, 'mesero de otra sucursal no cambia estado');

-- 4. Mesero Hidalgo: cocina y llamados
select pg_temp.as_dev('0b');
select pg_temp.ok((select count(*) from public.tables) = 12, 'mesero ve las 12 mesas de su sucursal');
select pg_temp.ok(jsonb_array_length(public.get_state()#>'{tables,4,calls}') = 1, 'mesero ve el llamado');
select public.attend_call('22222222-2222-2222-2222-222222222222');
select public.set_order_status(id, 'entregado') from public.orders;
select pg_temp.fails($q$select public.confirm_paid(0::smallint,5::smallint)$q$, 'mesero no puede cobrar');
select pg_temp.fails($q$select public.set_order_status('11111111-1111-1111-1111-111111111111','cancelado')$q$, 'mesero no puede cancelar');
select public.set_sold_out(0::smallint,'s1',true);
select pg_temp.ok(public.get_state()->'sales' = 'null'::jsonb, 'mesero no ve ventas');

-- 5. Tablet pide la cuenta; propina fija
select pg_temp.as_dev('0a');
select pg_temp.fails($q$select public.place_order(gen_random_uuid(), '[{"pid":"s1","qty":1}]')$q$, 'producto agotado rechazado');
select public.request_bill('Tarjeta');
select pg_temp.fails($q$select public.set_tip(0::smallint)$q$, 'propina fija después de pedir la cuenta');
select pg_temp.fails($q$select public.place_order(gen_random_uuid(), '[{"pid":"b1","qty":1}]')$q$, 'no se pide en cobro');

-- 6. Cajero cobra
select pg_temp.as_dev('0c');
select public.confirm_paid(0::smallint,5::smallint) as pago \gset
select pg_temp.ok((:'pago'::jsonb->>'total')::numeric = round((2*189+39)*1.15, 2), 'total con propina 15% calculado por el servidor');
select pg_temp.ok((public.get_state()->'sales'->'0'->>'tickets')::int = 1, 'cajero ve la venta del día');

-- 7. Tablet cierra con código
select pg_temp.as_dev('0a');
select pg_temp.ok((public.close_table('0000')->>'ok')::boolean = false or :'pago'::jsonb->>'close_code' = '0000', 'código incorrecto rechazado');
select pg_temp.ok((public.close_table(:'pago'::jsonb->>'close_code')->>'ok')::boolean, 'código correcto libera la mesa');
select pg_temp.ok((select status from public.tables) = 'libre', 'mesa libre');
select pg_temp.ok((select count(*) from public.orders) = 0, 'tablet ya no ve los pedidos de los clientes anteriores');

-- 8. Dueño
select pg_temp.as_dev('0d');
select pg_temp.ok((select count(*) from public.tables) = 36, 'dueño ve las 36 mesas');
select pg_temp.ok((public.get_state()->'sales'->'0'->>'total')::numeric = 2*189+39, 'dueño ve ventas de Hidalgo');
select pg_temp.ok(jsonb_typeof(public.get_state()->'sales'->'2') = 'object', 'dueño ve las 3 sucursales');
select pg_temp.ok((select count(*) from public.audit_log) >= 8, 'todo quedó en el registro de cambios');

-- 8b. Lectura directa (la usa el tiempo real): solo lo permitido
select pg_temp.as_dev('0b');
select pg_temp.ok((select count(*) from public.tables) = 12, 'lectura directa de mesas permitida (tiempo real)');
select pg_temp.ok((select count(*) from public.orders) >= 0, 'lectura directa de pedidos permitida');

-- 9. Escritura directa bloqueada
select pg_temp.fails($q$update public.tables set status = 'libre'$q$, 'no se puede escribir directo en tablas');
select pg_temp.fails($q$select * from public.role_pins$q$, 'nadie lee los PIN');
select pg_temp.fails($q$select * from public.pin_attempts$q$, 'nadie lee los intentos de PIN');
select pg_temp.fails($q$select private.admin_set_pin(0::smallint,'gerente','1')$q$, 'admin_set_pin no es accesible por la API');

reset role;
do $$ begin raise notice 'TODAS LAS PRUEBAS PASARON'; end $$;
