-- Prueba del flujo completo con roles y ataques. Se detiene al primer error inesperado.
\set ON_ERROR_STOP on
\set QUIET on
-- dispositivos de prueba
insert into auth.users values ('00000000-0000-0000-0000-00000000000a'),  -- tablet H-5
  ('00000000-0000-0000-0000-00000000000b'),  -- mesero Hidalgo
  ('00000000-0000-0000-0000-00000000000c'),  -- cajero Hidalgo
  ('00000000-0000-0000-0000-00000000000d'),  -- dueño
  ('00000000-0000-0000-0000-00000000000e'),  -- atacante
  ('00000000-0000-0000-0000-00000000000f'),  -- mesero Morelos
  ('00000000-0000-0000-0000-000000000010'),  -- segunda tablet
  ('00000000-0000-0000-0000-000000000011'),  -- gerente
  ('00000000-0000-0000-0000-000000000012')   -- tercera tablet
on conflict do nothing;
-- PIN de PRUEBA (solo en este Postgres local)
select private.admin_set_pin(0::smallint,'mesero','1111'), private.admin_set_pin(0::smallint,'cajero','2222'),
       private.admin_set_pin(0::smallint,'gerente','3333'), private.admin_set_pin(null,'dueno','9090'),
       private.admin_set_pin(1::smallint,'mesero','5555'), private.admin_set_pin(1::smallint,'gerente','4444');

create or replace function pg_temp.as_dev(u text) returns void language sql as
  $$ select set_config('test.uid', '00000000-0000-0000-0000-0000000000' || u, false) $$;
create or replace function pg_temp.ok(cond boolean, msg text) returns void language plpgsql as
  $$ begin if not coalesce(cond,false) then raise exception 'FALLÓ: %', msg; end if; raise notice 'ok  %', msg; end $$;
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

-- 10. Una tablet por mesa, menú secreto y correcciones
select pg_temp.as_dev('10');
select pg_temp.ok(public.pair_table(0::smallint,5::smallint,'3333')->>'error' = 'mesa_vinculada', 'no se vincula una segunda tablet a la misma mesa');
select pg_temp.ok(public.linked_tables(0::smallint) = '{5}', 'se sabe qué mesas ya tienen tablet');
select pg_temp.ok((public.pair_table(0::smallint,5::smallint,'3333',true)->>'ok')::boolean, 'el gerente puede reemplazar la tablet de una mesa');
select pg_temp.as_dev('0a');
select pg_temp.ok(public.get_state()->'session' = 'null'::jsonb, 'la tablet reemplazada queda desvinculada');
select pg_temp.ok((public.pair_table(0::smallint,6::smallint,'3333')->>'ok')::boolean, 'tablet vinculada a mesa 6');
select pg_temp.ok((public.check_manager_pin('3333')->>'ok')::boolean, 'menú secreto: PIN de gerente correcto');
select pg_temp.ok((public.check_manager_pin('1111')->>'ok')::boolean = false, 'menú secreto: PIN de mesero no sirve');
select public.place_order(gen_random_uuid(), '[{"pid":"b1","qty":1}]');
select pg_temp.ok(public.pair_table(0::smallint,5::smallint,'3333',false,true)->>'error' = 'mesa_vinculada', 'no se mueve a una mesa con otra tablet');
select pg_temp.ok((public.pair_table(0::smallint,7::smallint,'3333',false,true)->>'ok')::boolean, 'cambiar de mesa moviendo la cuenta abierta');
select pg_temp.ok((select o.table_no from public.orders o join public.tables t on t.visit_id = o.visit_id) = 7, 'los pedidos pasaron a la mesa 7');
select pg_temp.ok((public.get_state()#>>'{tables,0,status}') = 'ocupada', 'la tablet ve su cuenta en la mesa nueva');
select pg_temp.ok(public.pair_table(1::smallint,3::smallint,'4444',false,true)->>'error' = 'requiere_dueno', 'mover cuenta a otra sucursal requiere PIN del dueño');
select pg_temp.ok((public.pair_table(1::smallint,3::smallint,'9090',false,true)->>'ok')::boolean, 'con PIN del dueño sí se mueve a otra sucursal');
select pg_temp.as_dev('11');
select pg_temp.ok((public.login_pin(1::smallint,'gerente','4444')->>'ok')::boolean, 'gerente Morelos entra');
select pg_temp.ok(jsonb_array_length(public.visits_today(1::smallint)) = 1, 'gerente ve las cuentas del día');
select (public.visits_today(1::smallint)->0->>'id') as v_abierta \gset
select pg_temp.ok((public.correct_visit(:'v_abierta'::uuid,1::smallint,4::smallint)->>'ok')::boolean, 'gerente mueve una cuenta abierta a otra mesa');
select pg_temp.ok(public.correct_visit(:'v_abierta'::uuid,0::smallint,9::smallint)->>'error' = 'requiere_dueno', 'a otra sucursal pide PIN del dueño');
select pg_temp.ok((public.correct_visit(:'v_abierta'::uuid,0::smallint,9::smallint,'9090')->>'ok')::boolean, 'con PIN del dueño corrige la sucursal');
select pg_temp.ok((public.login_pin(0::smallint,'gerente','3333')->>'ok')::boolean, 'gerente Hidalgo entra');
select (select x->>'id' from jsonb_array_elements(public.visits_today(0::smallint)) x where x->>'closed_at' is not null limit 1) as v_cerrada \gset
select public.correct_visit(:'v_cerrada'::uuid,0::smallint,8::smallint);
select pg_temp.ok((select table_no from public.visits where id = :'v_cerrada') = 8, 'corrige la mesa de una cuenta ya cerrada');
select pg_temp.ok((public.get_state()->'sales'->'0'->>'total')::numeric = 2*189+39, 'la venta del día no cambia al corregir');
select pg_temp.as_dev('0c');
select pg_temp.fails(format('select public.correct_visit(%L,0::smallint,2::smallint)', :'v_cerrada'), 'cajero no corrige cuentas cerradas');
select pg_temp.as_dev('10');
select public.open_table();
select public.place_order(gen_random_uuid(), '[{"pid":"b1","qty":1}]');
select (select visit_id::text from public.tables) as v_h5 \gset
select pg_temp.as_dev('0c');
select pg_temp.ok((public.correct_visit(:'v_h5'::uuid,0::smallint,10::smallint)->>'ok')::boolean, 'cajero mueve una mesa abierta');
select pg_temp.fails(format('select public.correct_visit(%L,1::smallint,10::smallint,%L)', :'v_h5', '9090'), 'cajero no mueve a otra sucursal');
select pg_temp.as_dev('10');
select pg_temp.ok((public.get_state()#>>'{tables,0,status}') = 'libre', 'la tablet de origen queda libre tras mover');
select pg_temp.ok((public.visit_moved(:'v_h5'::uuid)->>'table')::int = 10, 'la tablet de origen sabe a qué mesa pasó la cuenta');
select public.open_table();
select public.place_order(gen_random_uuid(), '[{"pid":"b1","qty":1}]');
select pg_temp.ok(public.send_visit(11::smallint,'1111')->>'error' = 'pin', 'pasar la cuenta pide PIN de gerente');
select pg_temp.ok(public.send_visit(10::smallint,'3333')->>'error' = 'destino_ocupado', 'no se pasa la cuenta a una mesa ocupada');
select pg_temp.ok((public.send_visit(11::smallint,'3333')->>'ok')::boolean, 'la tablet pasa su cuenta a otra mesa con PIN de gerente');
select pg_temp.ok((public.get_state()#>>'{tables,0,status}') = 'libre', 'la tablet queda libre tras pasar su cuenta');
select pg_temp.ok(public.send_visit(12::smallint,'3333')->>'error' = 'sin_cuenta', 'sin cuenta abierta no hay nada que pasar');
select public.open_table();
select public.place_order(gen_random_uuid(), '[{"pid":"b1","qty":1}]');
select pg_temp.as_dev('12');
select pg_temp.ok((public.pair_table(0::smallint,12::smallint,'3333')->>'ok')::boolean, 'otra tablet en la mesa 12');
select public.open_table();
select pg_temp.as_dev('10');
select pg_temp.ok((public.send_visit(12::smallint,'3333')->>'ok')::boolean, 'se pasa la cuenta a una mesa abierta sin pedidos');
select pg_temp.as_dev('12');
select pg_temp.ok((public.get_state()#>>'{tables,0,status}') = 'ocupada' and jsonb_array_length(public.get_state()#>'{tables,0,orders}') = 1, 'la mesa 12 recibe la cuenta');
select pg_temp.as_dev('10');
select pg_temp.as_dev('0b');
select pg_temp.fails($q$select public.send_visit(12::smallint,'3333')$q$, 'el personal no usa la función de la tablet');
select pg_temp.as_dev('0b');
select pg_temp.fails(format('select public.correct_visit(%L,0::smallint,11::smallint)', :'v_h5'), 'mesero no puede mover ni corregir cuentas');
select pg_temp.ok((select count(*) from public.audit_log where action in ('mover_cuenta','reemplazar_tablet')) = 0, 'mesero no ve el registro');
reset role;
select pg_temp.ok((select count(*) from public.audit_log where action = 'mover_cuenta') = 8, 'cada movimiento quedó registrado');

-- 11. Pedidos capturados por el personal: mesa sin tablet, y por teléfono o mensaje
set role authenticated;
select pg_temp.as_dev('0c');
select (public.get_state()#>>'{sales,0,total}')::numeric as v0 \gset
select pg_temp.as_dev('0b');
select pg_temp.ok((public.place_order(gen_random_uuid(), '[{"pid":"h1","qty":1,"opts":["Tocino extra"]}]', 0::smallint, 3::smallint)->>'ok')::boolean, 'mesero captura el pedido de una mesa');
select (select visit_id::text from public.tables where branch_id=0 and table_no=3) as v_m3 \gset
select pg_temp.ok((select source from public.orders where visit_id = :'v_m3') = 'personal', 'queda marcado como capturado por el personal');
select pg_temp.fails(format('select public.charge_visit(%L,%L,0::smallint)', :'v_m3', 'Efectivo'), 'mesero no cobra desde el panel');
select pg_temp.as_dev('0c');
select pg_temp.fails(format('select public.charge_visit(%L,%L,0::smallint)', :'v_m3', 'Bitcoin'), 'forma de pago inválida');
select pg_temp.ok((public.charge_visit(:'v_m3','Transferencia',15::smallint)->>'total')::numeric = round(174*1.15,2), 'cajero cobra la mesa con forma de pago y propina');
select pg_temp.ok((select method||amount from public.payments where visit_id = :'v_m3') = 'Transferencia'||round(174*1.15,2), 'el pago guarda método y total');
select pg_temp.fails(format('select public.charge_visit(%L,%L)', :'v_m3', 'Efectivo'), 'no se cobra dos veces');
select public.release_table(0::smallint,3::smallint);

select pg_temp.as_dev('0b');
select pg_temp.fails($q$select public.place_ext(gen_random_uuid(),0::smallint,'[{"pid":"b1","qty":1}]','{"channel":"telefono","delivery":"recoger","name":"  "}')$q$, 'pide el nombre del cliente');
select pg_temp.fails($q$select public.place_ext(gen_random_uuid(),0::smallint,'[{"pid":"b1","qty":1}]','{"channel":"mensaje","delivery":"domicilio","name":"Ana"}')$q$, 'a domicilio pide la dirección');
select pg_temp.fails($q$select public.place_ext(gen_random_uuid(),0::smallint,'[]','{"channel":"mensaje","delivery":"recoger","name":"Ana"}')$q$, 'no acepta pedidos vacíos');
select pg_temp.fails($q$select public.place_ext(gen_random_uuid(),1::smallint,'[{"pid":"b1","qty":1}]','{"channel":"mensaje","delivery":"recoger","name":"Ana"}')$q$, 'mesero no captura en otra sucursal');
select public.place_ext('aaaaaaaa-0000-0000-0000-000000000001',0::smallint,'[{"pid":"b1","qty":2,"price":1}]','{"channel":"telefono","delivery":"recoger","name":"Ana","phone":"899 000 0000"}') as e1 \gset
select pg_temp.ok((:'e1'::jsonb->>'folio')::int = 1, 'pedido por teléfono con folio 1 (los rechazados no gastan folio)');
select :'e1'::jsonb->>'visit' as v_e1 \gset
select pg_temp.ok((public.place_ext('aaaaaaaa-0000-0000-0000-000000000001',0::smallint,'[{"pid":"b1","qty":2}]','{"channel":"telefono","delivery":"recoger","name":"Ana"}')->>'duplicado')::boolean, 'reenviar no duplica');
select public.place_ext(gen_random_uuid(),0::smallint,'[{"pid":"d1","qty":1}]','{"channel":"mensaje","delivery":"domicilio","name":"Luis","address":"Calle 1"}') as e2 \gset
select :'e2'::jsonb->>'visit' as v_e2 \gset
select pg_temp.ok((:'e2'::jsonb->>'folio')::int = 2, 'el segundo lleva folio 2');
select public.place_ext(gen_random_uuid(),0::smallint,'[{"pid":"d1","qty":1}]',null,:'v_e1');
select pg_temp.ok(jsonb_array_length(public.get_state()->'ext') = 2 and jsonb_array_length(public.get_state()#>'{ext,0,orders}') = 2, 'el personal ve los dos, y el primero con sus productos agregados');
select public.update_ext(:'v_e1','{"channel":"telefono","delivery":"recoger","name":"Ana María"}');
select pg_temp.ok(public.get_state()#>>'{ext,0,name}' = 'Ana María', 'se corrigen los datos del cliente');
select pg_temp.fails(format('select public.cancel_ext(%L)', :'v_e2'), 'mesero no cancela');
select pg_temp.as_dev('0f');
select pg_temp.ok(public.get_state()->'ext' = '[]'::jsonb and (select count(*) from public.ext_orders) = 0, 'otra sucursal no ve los datos del cliente');
select pg_temp.fails(format('select public.place_ext(gen_random_uuid(),1::smallint,%L,null,%L)', '[{"pid":"d1","qty":1}]', :'v_e1'), 'otra sucursal no agrega productos');
select pg_temp.as_dev('10');
select pg_temp.ok(public.get_state()->>'ext' is null and (select count(*) from public.ext_orders) = 0 and not exists (select 1 from public.visits where table_no = 0), 'la tablet de mesa no ve los pedidos por teléfono');
select pg_temp.fails($q$select public.place_ext(gen_random_uuid(),0::smallint,'[{"pid":"b1","qty":1}]','{"channel":"mensaje","delivery":"recoger","name":"X"}')$q$, 'la tablet de mesa no los captura');
select pg_temp.as_dev('0c');
select pg_temp.ok((public.cancel_ext(:'v_e2')->>'ok')::boolean, 'cajero cancela un pedido sin pagar');
select pg_temp.fails(format('select public.place_ext(gen_random_uuid(),0::smallint,%L,null,%L)', '[{"pid":"d1","qty":1}]', :'v_e2'), 'a un cancelado no se le agrega nada');
select pg_temp.ok((public.charge_visit(:'v_e1','Efectivo')->>'total')::numeric = 2*159+39, 'cobro con precios del servidor y sin propina por defecto');
select pg_temp.ok((select closed_at from public.visits where id = :'v_e1') is null, 'pagado pero sin entregar: sigue activo');
select pg_temp.fails(format('select public.cancel_ext(%L)', :'v_e1'), 'no se cancela uno ya pagado');
select pg_temp.as_dev('0b');
select public.set_order_status(id,'entregado') from public.orders where visit_id = :'v_e1';
select pg_temp.ok((select closed_at from public.visits where id = :'v_e1') is not null, 'pagado y entregado: se cierra solo');
select pg_temp.fails(format('select public.set_order_status(%L,%L)', 'aaaaaaaa-0000-0000-0000-000000000001', 'nuevo'), 'uno terminado ya no cambia de estado');
select pg_temp.as_dev('0c');
select pg_temp.ok((public.get_state()#>>'{sales,0,total}')::numeric = :v0 + 174 + 2*159+39, 'las ventas del día suman mesa capturada y teléfono; el cancelado no');
select pg_temp.ok((public.get_state()#>>'{sales,0,ext_total}')::numeric = 2*159+39 and (public.get_state()#>>'{sales,0,ext_tickets}')::int = 1, 'ventas por teléfono separadas');
select pg_temp.as_dev('11');
select pg_temp.ok(not exists (select 1 from jsonb_array_elements(public.visits_today(0::smallint)) e where (e->>'table')::int = 0), 'correcciones de mesa no incluye pedidos por teléfono');
select pg_temp.fails(format('select public.correct_visit(%L,0::smallint,4::smallint)', :'v_e1'), 'un pedido por teléfono no se pasa a una mesa');
select pg_temp.as_dev('0d');
select pg_temp.ok(jsonb_array_length(public.get_state()->'ext') = 2, 'el dueño los ve');

-- 12. Cancelar por teléfono cuando cocina ya empezó: motivo, PIN de gerente y merma
select pg_temp.as_dev('0b');
select public.place_ext('aaaaaaaa-0000-0000-0000-000000000003',0::smallint,'[{"pid":"b1","qty":2}]','{"channel":"telefono","delivery":"recoger","name":"Eva"}')->>'visit' as v_e3 \gset
select public.place_ext(gen_random_uuid(),0::smallint,'[{"pid":"d1","qty":1}]',null,:'v_e3');
select public.set_order_status('aaaaaaaa-0000-0000-0000-000000000003','preparando');
select pg_temp.fails($q$select public.set_order_status('aaaaaaaa-0000-0000-0000-000000000003','nuevo')$q$, 'un pedido empezado no regresa a nuevo');
select pg_temp.fails(format('select public.cancel_ext(%L,%L,null,%L)', :'v_e3', 'cliente', '3333'), 'mesero no cancela ni con el PIN del gerente');
select pg_temp.as_dev('11');
select pg_temp.fails($q$select public.set_order_status('aaaaaaaa-0000-0000-0000-000000000003','cancelado')$q$, 'no se cancela por otro camino sin motivo');
select pg_temp.as_dev('0c');
select pg_temp.fails(format('select public.cancel_ext(%L)', :'v_e3'), 'ya empezado: sin motivo no se cancela');
select pg_temp.fails(format('select public.cancel_ext(%L,%L,%L,%L)', :'v_e3', 'otro', ' ', '3333'), '"otro" pide explicación');
select pg_temp.ok(public.cancel_ext(:'v_e3','no_paso')->>'error' = 'pide_pin', 'ya empezado: pide PIN');
select pg_temp.ok(public.cancel_ext(:'v_e3','no_paso',null,'2222')->>'error' = 'pin', 'el PIN del cajero no autoriza');
select pg_temp.ok((select count(*) from public.visits where id = :'v_e3' and closed_at is null) = 1, 'con PIN incorrecto sigue activo');
select pg_temp.ok((public.cancel_ext(:'v_e3','no_paso','esperamos 1 hora','3333')->>'lost')::numeric = 2*159, 'con PIN de gerente se cancela; la merma es solo lo ya empezado');
select pg_temp.ok((select e->>'cancel_reason' = 'no_paso' and (e->>'cancel_lost')::numeric = 318 from jsonb_array_elements(public.get_state()->'ext') e where e->>'visit_id' = :'v_e3'), 'el panel recibe motivo y merma');
select pg_temp.ok((public.get_state()#>>'{sales,0,total}')::numeric = :v0 + 174 + 2*159+39, 'la merma no cambia las ventas');
select pg_temp.as_dev('0d');
select pg_temp.ok((select data->>'autorizo' = 'gerente' and data->>'motivo' = 'no_paso' and data->>'estados' = '["preparando", "nuevo"]' from public.audit_log where action = 'cancelar_pedido_tel' and entity_id = :'v_e3'), 'queda en el registro quién autorizó, motivo y estado');

-- 13. Corte de caja
select pg_temp.as_dev('0b');
select pg_temp.fails('select public.open_cash(0::smallint,500)', 'mesero no abre la caja');
select pg_temp.ok(public.get_state()->>'cash' is null, 'mesero no ve la caja');
select pg_temp.as_dev('10');
select pg_temp.ok(public.get_state()->>'cash' is null, 'la tablet no ve la caja');
select pg_temp.as_dev('0c');
select pg_temp.ok((public.get_state()#>>'{cash,0,loose}')::numeric = 0, 'los cobros anteriores a usar la caja no cuentan como sueltos');
select pg_temp.fails('select public.open_cash(0::smallint,-1)', 'fondo negativo');
select pg_temp.fails('select public.open_cash(1::smallint,500)', 'cajero no abre la caja de otra sucursal');
select public.open_cash(0::smallint,500)->>'id' as c1 \gset
select pg_temp.fails('select public.open_cash(0::smallint,500)', 'una sola caja abierta por sucursal');
create or replace function pg_temp.sale(o text) returns text language sql as $$
  select public.place_ext(o::uuid,0::smallint,'[{"pid":"d1","qty":2}]','{"channel":"telefono","delivery":"recoger","name":"Caja"}')->>'visit' $$;
select pg_temp.sale('bbbbbbbb-0000-0000-0000-000000000001') as s1 \gset
select pg_temp.sale('bbbbbbbb-0000-0000-0000-000000000002') as s2 \gset
select pg_temp.sale('bbbbbbbb-0000-0000-0000-000000000003') as s3 \gset
select pg_temp.sale('bbbbbbbb-0000-0000-0000-000000000004') as s4 \gset
select public.charge_visit(:'s1','Efectivo',0::smallint);
select public.charge_visit(:'s2','Tarjeta',10::smallint);
select pg_temp.fails(format('select public.charge_visit(%L,%L,0::smallint,%L)', :'s3','Mixto','[{"method":"Efectivo","amount":50}]'), 'el desglose debe sumar el total');
select pg_temp.fails(format('select public.charge_visit(%L,%L,0::smallint,%L)', :'s3','Mixto','[{"method":"Vales","amount":78}]'), 'el desglose solo acepta efectivo, tarjeta y transferencia');
select pg_temp.fails(format('select public.charge_visit(%L,%L,0::smallint,%L)', :'s3','Mixto','[{"method":"Efectivo","amount":100},{"method":"Tarjeta","amount":-22}]'), 'el desglose no acepta negativos');
select public.charge_visit(:'s3','Mixto',0::smallint,'[{"method":"Efectivo","amount":50},{"method":"Transferencia","amount":28}]');
select public.place_order(gen_random_uuid(), '[{"pid":"d1","qty":1}]', 0::smallint, 8::smallint);
select visit_id::text as s5 from public.tables where branch_id=0 and table_no=8 \gset
select pg_temp.fails('select public.confirm_paid(0::smallint,8::smallint,$j$[{"method":"Efectivo","amount":1}]$j$)', 'al confirmar una mesa el desglose también debe sumar');
select pg_temp.ok((public.charge_visit(:'s5','Dividir cuenta',0::smallint,'[{"method":"Efectivo","amount":19.5},{"method":"Tarjeta","amount":19.5}]')->>'ok')::boolean, 'cuenta de mesa dividida con desglose');
select public.release_table(0::smallint,8::smallint);
select pg_temp.ok((public.move_cash('cccccccc-0000-0000-0000-000000000001',:'c1','entrada',100,'Cambio')->>'ok')::boolean, 'cajero registra una entrada');
select pg_temp.ok((public.move_cash('cccccccc-0000-0000-0000-000000000001',:'c1','entrada',100,'Cambio')->>'duplicado')::boolean, 'reenviar la entrada no duplica');
select pg_temp.fails(format('select public.move_cash(gen_random_uuid(),%L,%L,10,%L)', :'c1','entrada',' '), 'pide el concepto');
select pg_temp.ok(public.move_cash(gen_random_uuid(),:'c1','salida',80,'Hielo','2222')->>'error' = 'pin', 'una salida pide PIN de gerente');
select pg_temp.ok((public.move_cash(gen_random_uuid(),:'c1','salida',80,'Hielo','3333')->>'ok')::boolean, 'con PIN de gerente se registra la salida');
select pg_temp.ok(public.get_state()#>>'{cash,0,open,id}' = :'c1' and public.get_state()#>>'{cash,0,open,summary}' is null, 'cajero ve su turno pero no cuánto debe haber');
select pg_temp.ok((select count(*) from public.visits where id = :'s1') = 1, 'cajero sigue viendo sus ventas');
select pg_temp.fails('select * from public.cash_sessions', 'nadie lee la tabla de caja directamente');
select pg_temp.as_dev('11');
-- 500 fondo + 78 + 50 + 19.5 efectivo + 100 entrada - 80 salida
select pg_temp.ok((public.get_state()#>>'{cash,0,open,summary,expected}')::numeric = 667.5, 'gerente ve el efectivo esperado');
select pg_temp.ok((public.get_state()#>>'{cash,0,open,summary,tarjeta}')::numeric = 85.8+19.5 and (public.get_state()#>>'{cash,0,open,summary,transferencia}')::numeric = 28 and (public.get_state()#>>'{cash,0,open,summary,otro}')::numeric = 0, 'tarjeta y transferencia por separado');
select pg_temp.as_dev('0f');
select pg_temp.fails(format('select public.close_cash(%L,1)', :'c1'), 'mesero de otra sucursal no cierra la caja');
select pg_temp.as_dev('0c');
select public.close_cash(:'c1',650);
select pg_temp.ok((select (e->>'counted')::numeric - (e#>>'{summary,expected}')::numeric = -17.5 from (select public.get_state()#>'{cash,0,closed,0}' as e) q), 'al cerrar se revela la diferencia: faltan 17.50');
select pg_temp.fails(format('select public.close_cash(%L,667.5)', :'c1'), 'no se vuelve a contar un turno cerrado');
select pg_temp.fails(format('select public.move_cash(gen_random_uuid(),%L,%L,10,%L)', :'c1','entrada','x'), 'sin movimientos en un turno cerrado');
select pg_temp.ok((public.fix_cash(:'c1','Se dio mal un cambio')->>'ok')::boolean, 'cajero explica la diferencia');
select pg_temp.fails(format('select public.fix_cash(%L,%L,667.5)', :'c1','x'), 'cajero no corrige el conteo');
select public.charge_visit(:'s4','Efectivo',0::smallint);
select pg_temp.ok((public.get_state()#>>'{cash,0,loose}')::numeric = 78, 'cobrar con la caja cerrada se permite y se avisa');
select pg_temp.as_dev('11');
select public.fix_cash(:'c1','Había un billete atorado',667.5);
select pg_temp.ok((public.get_state()#>>'{cash,0,closed,0,counted}')::numeric = 667.5 and (public.get_state()#>>'{cash,0,closed,0,fixed}')::boolean, 'gerente corrige el conteo y queda marcado');
select pg_temp.ok((public.open_cash(0::smallint,300)->>'ok')::boolean, 'se abre el siguiente turno');
select pg_temp.ok((public.get_state()#>>'{cash,0,open,summary,expected}')::numeric = 300, 'el turno nuevo empieza limpio');
select pg_temp.as_dev('0d');
select pg_temp.ok(jsonb_array_length(public.get_state()->'cash') >= 3, 'el dueño ve la caja de todas las sucursales');
select pg_temp.ok((select count(*) from public.audit_log where entity = 'cash') = 7, 'cada movimiento de caja queda en el registro');

reset role;
do $$ begin raise notice 'TODAS LAS PRUEBAS PASARON'; end $$;
