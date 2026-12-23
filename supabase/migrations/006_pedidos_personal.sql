-- Actualización 006: pedidos por teléfono o mensaje, y cobro desde el panel (clientes sin tablet).
-- Pegar completo en Supabase → SQL Editor (consulta nueva y vacía) → Run. Seguro de repetir. No borra datos.

-- Pedidos por teléfono o mensaje: los captura el personal. Cada uno es una visita con mesa 0,
-- así sus ventas entran solas en los totales del día. Aquí van los datos del cliente (solo personal).
create table if not exists public.ext_orders (
  visit_id   uuid primary key references public.visits(id),
  branch_id  smallint not null references public.branches(id),
  folio      int  not null,                    -- consecutivo del día por sucursal
  channel    text not null check (channel in ('telefono','mensaje')),
  delivery   text not null check (delivery in ('recoger','domicilio')),
  name       text not null,
  phone      text not null default '',
  address    text not null default '',
  note       text not null default '',
  created_at timestamptz not null default now(),
  created_by uuid
);
create index if not exists ext_orders_branch_at on public.ext_orders (branch_id, created_at);
alter table public.visits drop constraint if exists visits_method_check;
alter table public.visits add constraint visits_method_check
  check (method in ('Efectivo','Tarjeta','Transferencia','Mixto','Dividir cuenta'));

alter table public.ext_orders enable row level security;
revoke all on public.ext_orders from anon, authenticated;
grant select on public.ext_orders to authenticated;
drop policy if exists r on public.ext_orders;
create policy r on public.ext_orders for select to authenticated using (private.is_staff_of(branch_id));

-- Agrega productos a un pedido. p_items: [{pid, qty, opts:[texto], note}]. Precio y extras los pone el servidor.
create or replace function private.add_items(p_order_id uuid, b smallint, p_items jsonb) returns void
language plpgsql security definer set search_path = '' as $$
declare it jsonb; m public.menu_items; q int; o jsonb; ex numeric;
begin
  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) not between 1 and 50 then
    raise exception 'pedido_vacio_o_muy_grande'; end if;
  for it in select * from jsonb_array_elements(p_items) loop
    select * into m from public.menu_items where id = it->>'pid' and active;
    if not found then raise exception 'producto_invalido' using hint = coalesce(it->>'pid', '?'); end if;
    if exists (select 1 from public.sold_out where branch_id = b and product_id = m.id) then
      raise exception 'producto_agotado' using hint = m.name; end if;
    q := coalesce((it->>'qty')::int, 1);
    if q not between 1 and 50 then raise exception 'cantidad_invalida'; end if;
    o := coalesce(it->'opts', '[]'::jsonb);
    if jsonb_typeof(o) <> 'array' or jsonb_array_length(o) > 10
       or exists (select 1 from jsonb_array_elements(o) e where jsonb_typeof(e) <> 'string' or length(e #>> '{}') > 60) then
      raise exception 'opciones_invalidas'; end if;
    select coalesce(sum(x.price), 0) into ex from public.menu_extras x
      where x.name in (select e #>> '{}' from jsonb_array_elements(o) e);
    insert into public.order_items (order_id, branch_id, product_id, name, cat, unit_price, extra, qty, opts, note)
    values (p_order_id, b, m.id, m.name, m.cat, m.price, ex, q, o, left(coalesce(it->>'note', ''), 200));
  end loop;
end $$;

-- La mesa omite p_branch/p_table; el personal los indica (pedido capturado en panel).
create or replace function public.place_order(p_order_id uuid, p_items jsonb,
                                              p_branch smallint default null, p_table smallint default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.sessions := private.me(); b smallint; t smallint; v uuid; st text; src text;
begin
  if s.uid is null then raise exception 'sin_sesion' using errcode = '28000'; end if;
  if exists (select 1 from public.orders where id = p_order_id) then   -- reenvío: no duplica
    return jsonb_build_object('ok', true, 'id', p_order_id, 'duplicado', true);
  end if;
  if s.role = 'mesa' then
    if (p_branch is not null and p_branch <> s.branch_id) or (p_table is not null and p_table <> s.table_no) then
      raise exception 'sin_permiso' using errcode = '42501'; end if;
    b := s.branch_id; t := s.table_no; src := 'mesa';
  else
    b := p_branch; t := p_table; src := 'personal';
    perform private.require_staff(b, 'mesero');
  end if;
  v := private.ensure_open(b, t);
  select status into st from public.tables where branch_id = b and table_no = t for update;
  if st not in ('ocupada') then raise exception 'mesa_en_cobro' using hint = st; end if;

  insert into public.orders (id, visit_id, branch_id, table_no, source, created_by)
  values (p_order_id, v, b, t, src, s.uid);

  perform private.add_items(p_order_id, b, p_items);

  perform private.audit('crear_pedido', 'order', p_order_id::text, b,
                        jsonb_build_object('mesa', t, 'items', jsonb_array_length(p_items), 'origen', src));
  return jsonb_build_object('ok', true, 'id', p_order_id);
end $$;

-- Mesero+: nuevo/preparando/listo/entregado. Cancelar: gerente+.
-- Un pedido por teléfono ya pagado se cierra solo al entregarse.
create or replace function public.set_order_status(p_order_id uuid, p_status text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare o public.orders; x public.visits;
begin
  select v.* into x from public.visits v where v.id = (select visit_id from public.orders where id = p_order_id) for update;
  select * into o from public.orders where id = p_order_id for update;
  if not found then raise exception 'pedido_inexistente'; end if;
  perform private.require_staff(o.branch_id, case when p_status = 'cancelado' then 'gerente' else 'mesero' end);
  if p_status not in ('nuevo','preparando','listo','entregado','cancelado') then raise exception 'estado_invalido'; end if;
  if o.status = 'cancelado' then raise exception 'pedido_cancelado'; end if;
  if exists (select 1 from public.tables t where t.visit_id = o.visit_id and t.status = 'pagada') then
    raise exception 'mesa_pagada'; end if;
  if x.table_no = 0 and x.closed_at is not null then raise exception 'cuenta_cerrada'; end if;
  if x.table_no = 0 and x.paid_at is not null and p_status = 'cancelado' then raise exception 'ya_pagada'; end if;
  update public.orders set status = p_status, updated_at = now() where id = p_order_id;
  if x.table_no = 0 and x.paid_at is not null then perform private.close_ext_if_done(x.id); end if;
  perform private.audit('estado_pedido', 'order', p_order_id::text, o.branch_id,
                        jsonb_build_object('de', o.status, 'a', p_status));
  return jsonb_build_object('ok', true);
end $$;

-- Pedidos por teléfono o mensaje y cobro desde el panel
-- ---------------------------------------------------------------------
-- Valida y limpia los datos del cliente: {channel, delivery, name, phone, address, note}.
create or replace function private.ext_info(p jsonb) returns jsonb language plpgsql immutable set search_path = '' as $$
declare r jsonb;
begin
  r := jsonb_build_object('channel', coalesce(p->>'channel', ''), 'delivery', coalesce(p->>'delivery', ''),
    'name', left(btrim(coalesce(p->>'name', '')), 60), 'phone', left(btrim(coalesce(p->>'phone', '')), 25),
    'address', left(btrim(coalesce(p->>'address', '')), 200), 'note', left(btrim(coalesce(p->>'note', '')), 200));
  if r->>'channel' not in ('telefono','mensaje') or r->>'delivery' not in ('recoger','domicilio') then
    raise exception 'datos_invalidos'; end if;
  if r->>'name' = '' then raise exception 'falta_nombre'; end if;
  if r->>'delivery' = 'domicilio' and r->>'address' = '' then raise exception 'falta_direccion'; end if;
  return r;
end $$;

-- Pagado y todo entregado = terminado.
create or replace function private.close_ext_if_done(v uuid) returns void
language sql security definer set search_path = '' as $$
  update public.visits x set closed_at = now()
   where x.id = v and x.table_no = 0 and x.paid_at is not null and x.closed_at is null
     and not exists (select 1 from public.orders o where o.visit_id = v and o.status not in ('entregado','cancelado'))
$$;

-- Bloquea y devuelve un pedido por teléfono todavía editable (abierto y sin pagar).
create or replace function private.ext_open(v uuid, min_role text) returns public.visits
language plpgsql security definer set search_path = '' as $$
declare x public.visits;
begin
  select * into x from public.visits where id = v and table_no = 0 for update;
  if not found then raise exception 'visita_inexistente'; end if;
  perform private.require_staff(x.branch_id, min_role);
  if x.closed_at is not null then raise exception 'cuenta_cerrada'; end if;
  if x.paid_at is not null then raise exception 'ya_pagada'; end if;
  return x;
end $$;

-- Mesero+: registra un pedido nuevo (p_info) o agrega productos a uno abierto (p_visit_id).
create or replace function public.place_ext(p_order_id uuid, p_branch smallint, p_items jsonb,
                                            p_info jsonb default null, p_visit_id uuid default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare s public.sessions := private.require_staff(p_branch, 'mesero'); v uuid; i jsonb; f int;
begin
  perform 1 from public.branches where id = p_branch for no key update;       -- un folio a la vez
  if not found then raise exception 'sucursal_invalida'; end if;
  select visit_id into v from public.orders where id = p_order_id;            -- reenvío: no duplica
  if found then return jsonb_build_object('ok', true, 'visit', v, 'duplicado', true); end if;
  if p_visit_id is null then
    i := private.ext_info(p_info);
  elsif (private.ext_open(p_visit_id, 'mesero')).branch_id <> p_branch then
    raise exception 'sin_permiso' using errcode = '42501';
  end if;
  v := p_visit_id;
  if v is null then
    select coalesce(max(folio), 0) + 1 into f from public.ext_orders where branch_id = p_branch
      and (created_at at time zone private.tz())::date = (now() at time zone private.tz())::date;
    insert into public.visits (branch_id, table_no, tip_pct) values (p_branch, 0, 0) returning id into v;
    insert into public.ext_orders (visit_id, branch_id, folio, channel, delivery, name, phone, address, note, created_by)
    values (v, p_branch, f, i->>'channel', i->>'delivery', i->>'name', i->>'phone', i->>'address', i->>'note', s.uid);
  end if;
  insert into public.orders (id, visit_id, branch_id, table_no, source, created_by)
  values (p_order_id, v, p_branch, 0, 'personal', s.uid);
  perform private.add_items(p_order_id, p_branch, p_items);
  perform private.audit('crear_pedido', 'order', p_order_id::text, p_branch,
    jsonb_build_object('mesa', 0, 'folio', (select folio from public.ext_orders where visit_id = v),
                       'items', jsonb_array_length(p_items), 'origen', 'telefono_o_mensaje'));
  return jsonb_build_object('ok', true, 'visit', v, 'folio', (select folio from public.ext_orders where visit_id = v));
end $$;

-- Mesero+: corrige los datos del cliente.
create or replace function public.update_ext(p_visit_id uuid, p_info jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare x public.visits := private.ext_open(p_visit_id, 'mesero'); i jsonb := private.ext_info(p_info);
begin
  update public.ext_orders set channel = i->>'channel', delivery = i->>'delivery', name = i->>'name',
    phone = i->>'phone', address = i->>'address', note = i->>'note' where visit_id = x.id;
  update public.visits set opened_at = opened_at where id = x.id;             -- avisa por tiempo real
  perform private.audit('editar_pedido_tel', 'visit', x.id::text, x.branch_id);
  return jsonb_build_object('ok', true);
end $$;

-- Cajero+: cancela un pedido por teléfono que no se ha pagado.
create or replace function public.cancel_ext(p_visit_id uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare x public.visits := private.ext_open(p_visit_id, 'cajero');
begin
  update public.orders set status = 'cancelado', updated_at = now() where visit_id = x.id and status <> 'cancelado';
  update public.visits set closed_at = now(), cancelled = true where id = x.id;
  perform private.audit('cancelar_pedido_tel', 'visit', x.id::text, x.branch_id);
  return jsonb_build_object('ok', true);
end $$;

-- Cajero+: cobra desde el panel eligiendo forma de pago y propina, sin pasar por la tablet.
-- Sirve para mesas y para pedidos por teléfono. Si el cliente ya fijó su propina, se respeta.
create or replace function public.charge_visit(p_visit_id uuid, p_method text, p_tip_pct smallint default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare x public.visits; tot record;
begin
  perform 1 from public.tables where visit_id = p_visit_id for update;
  select * into x from public.visits where id = p_visit_id for update;
  if not found then raise exception 'visita_inexistente'; end if;
  perform private.require_staff(x.branch_id, 'cajero');
  if x.paid_at is not null then raise exception 'ya_pagada'; end if;
  if x.closed_at is not null then raise exception 'cuenta_cerrada'; end if;
  if p_method is null or p_method not in ('Efectivo','Tarjeta','Transferencia','Mixto','Dividir cuenta') then
    raise exception 'metodo_invalido'; end if;
  if p_tip_pct is not null and p_tip_pct not between 0 and 100 then raise exception 'propina_invalida'; end if;
  update public.visits set method = p_method,
    tip_pct = case when tip_locked then tip_pct else coalesce(p_tip_pct, tip_pct) end where id = x.id;
  if x.table_no > 0 then return public.confirm_paid(x.branch_id, x.table_no); end if;

  if not exists (select 1 from public.orders where visit_id = x.id and status <> 'cancelado') then
    raise exception 'sin_pedidos'; end if;
  select * into tot from private.visit_totals(x.id);
  update public.visits set tip_locked = true, paid_at = now(), subtotal = tot.subtotal, tip = tot.tip, total = tot.total where id = x.id;
  insert into public.payments (visit_id, branch_id, method, amount, created_by)
  values (x.id, x.branch_id, p_method, tot.total, auth.uid());
  perform private.close_ext_if_done(x.id);
  perform private.audit('confirmar_pago', 'visit', x.id::text, x.branch_id,
                        jsonb_build_object('mesa', 0, 'total', tot.total, 'propina', tot.tip, 'metodo', p_method));
  return jsonb_build_object('ok', true, 'total', tot.total);
end $$;

-- Corregir mesa o sucursal de una cuenta, por ejemplo si una tablet estuvo mal configurada.
-- Cuenta abierta dentro de la misma sucursal ("mover mesa"): cajero o más.
-- Cuenta ya cerrada: gerente. A otra sucursal: además PIN del dueño.
create or replace function public.correct_visit(p_visit_id uuid, p_branch smallint, p_table smallint,
                                                p_owner_pin text default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare x public.visits; s public.sessions := private.me(); ok boolean; is_open boolean;
begin
  select * into x from public.visits where id = p_visit_id and table_no > 0;
  if not found then raise exception 'visita_inexistente'; end if;
  is_open := exists (select 1 from public.tables t where t.visit_id = x.id);
  perform private.require_staff(x.branch_id, case when is_open and p_branch = x.branch_id then 'cajero' else 'gerente' end);
  if p_branch <> x.branch_id and s.role <> 'dueno' then
    if private.too_many_attempts('dueno') then return jsonb_build_object('ok', false, 'error', 'bloqueado'); end if;
    ok := private.check_pin(null, 'dueno', coalesce(p_owner_pin, ''));
    insert into public.pin_attempts (uid, scope, ok) values (auth.uid(), 'dueno', ok);
    if not ok then return jsonb_build_object('ok', false, 'error', 'requiere_dueno'); end if;
  end if;
  perform private.move_visit(p_visit_id, p_branch, p_table);
  return jsonb_build_object('ok', true);
end $$;

-- Cuentas del día de una sucursal (para el gerente: revisar y corregir).
create or replace function public.visits_today(p_branch smallint) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  perform private.require_staff(p_branch, 'gerente');
  return coalesce((select jsonb_agg(jsonb_build_object(
      'id', x.id, 'table', x.table_no, 'opened_at', x.opened_at, 'paid_at', x.paid_at, 'closed_at', x.closed_at,
      'cancelled', x.cancelled, 'open', exists (select 1 from public.tables t where t.visit_id = x.id),
      'total', coalesce(x.total, (select tot.total from private.visit_totals(x.id) tot)),
      'items', (select coalesce(sum(i.qty), 0) from public.order_items i join public.orders o on o.id = i.order_id
                 where o.visit_id = x.id and o.status <> 'cancelado')) order by x.opened_at desc)
    from public.visits x
    where x.branch_id = p_branch and x.table_no > 0
      and (x.opened_at at time zone private.tz())::date = (now() at time zone private.tz())::date), '[]'::jsonb);
end $$;

revoke execute on function private.add_items(uuid,smallint,jsonb), private.ext_info(jsonb), private.close_ext_if_done(uuid),
  private.ext_open(uuid,text) from public, anon, authenticated;
revoke execute on function public.place_ext(uuid,smallint,jsonb,jsonb,uuid) from public, anon;
grant execute on function public.place_ext(uuid,smallint,jsonb,jsonb,uuid) to authenticated;
revoke execute on function public.update_ext(uuid,jsonb) from public, anon;
grant execute on function public.update_ext(uuid,jsonb) to authenticated;
revoke execute on function public.cancel_ext(uuid) from public, anon;
grant execute on function public.cancel_ext(uuid) to authenticated;
revoke execute on function public.charge_visit(uuid,text,smallint) from public, anon;
grant execute on function public.charge_visit(uuid,text,smallint) to authenticated;

create or replace function public.get_state() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare s public.sessions := private.me(); staff boolean; res jsonb;
begin
  if s.uid is null then return jsonb_build_object('session', null); end if;
  staff := s.role <> 'mesa';
  select jsonb_build_object(
    'now', now(),
    'session', jsonb_build_object('role', s.role, 'branch', s.branch_id, 'table', s.table_no, 'expires_at', s.expires_at),
    'tables', coalesce((
      select jsonb_agg(jsonb_build_object(
        'branch', t.branch_id, 'table', t.table_no, 'status', t.status, 'visit_id', t.visit_id,
        'opened_at', v.opened_at, 'tip_pct', v.tip_pct, 'tip_locked', v.tip_locked,
        'method', v.method, 'bill_at', v.bill_at, 'paid_at', v.paid_at,
        'close_code', case when staff then (select vs.close_code from public.visit_secrets vs where vs.visit_id = v.id) end,
        'orders', coalesce((
          select jsonb_agg(jsonb_build_object(
            'id', o.id, 'time', o.created_at, 'status', o.status, 'source', o.source,
            'items', coalesce((select jsonb_agg(jsonb_build_object(
                'pid', i.product_id, 'name', i.name, 'cat', i.cat, 'price', i.unit_price,
                'extra', i.extra, 'qty', i.qty, 'opts', i.opts, 'note', i.note) order by i.id)
              from public.order_items i where i.order_id = o.id), '[]'::jsonb)) order by o.created_at)
          from public.orders o where o.visit_id = v.id), '[]'::jsonb),
        'calls', coalesce((
          select jsonb_agg(jsonb_build_object('id', c.id, 'time', c.created_at, 'reason', c.reason) order by c.created_at)
          from public.calls c where c.visit_id = v.id and c.attended_at is null), '[]'::jsonb)
      ) order by t.branch_id, t.table_no)
      from public.tables t left join public.visits v on v.id = t.visit_id
      where private.can_see(t.branch_id, t.table_no)), '[]'::jsonb),
    -- pedidos por teléfono o mensaje: los activos y los terminados hoy (solo personal)
    'ext', case when staff then coalesce((
      select jsonb_agg(jsonb_build_object(
        'branch', e.branch_id, 'visit_id', v.id, 'folio', e.folio, 'channel', e.channel, 'delivery', e.delivery,
        'name', e.name, 'phone', e.phone, 'address', e.address, 'note', e.note,
        'opened_at', v.opened_at, 'paid_at', v.paid_at, 'closed_at', v.closed_at, 'cancelled', v.cancelled,
        'method', v.method, 'tip_pct', v.tip_pct,
        'orders', coalesce((
          select jsonb_agg(jsonb_build_object('id', o.id, 'time', o.created_at, 'status', o.status, 'source', o.source,
            'items', coalesce((select jsonb_agg(jsonb_build_object(
                'pid', i.product_id, 'name', i.name, 'cat', i.cat, 'price', i.unit_price,
                'extra', i.extra, 'qty', i.qty, 'opts', i.opts, 'note', i.note) order by i.id)
              from public.order_items i where i.order_id = o.id), '[]'::jsonb)) order by o.created_at)
          from public.orders o where o.visit_id = v.id), '[]'::jsonb)) order by v.opened_at)
      from public.ext_orders e join public.visits v on v.id = e.visit_id
      where (s.role = 'dueno' or e.branch_id = s.branch_id)
        and (v.closed_at is null or (v.closed_at at time zone private.tz())::date = (now() at time zone private.tz())::date)
    ), '[]'::jsonb) end,
    'sold_out', coalesce((select jsonb_agg(jsonb_build_object('branch', so.branch_id, 'pid', so.product_id))
      from public.sold_out so where s.role = 'dueno' or so.branch_id = s.branch_id), '[]'::jsonb),
    'sales', case when private.rank(s.role) >= 2 then coalesce((
      select jsonb_object_agg(b.id, jsonb_build_object(
        'total',   coalesce((select sum(x.subtotal) from public.visits x where x.branch_id = b.id and not x.cancelled
                              and (x.paid_at at time zone private.tz())::date = (now() at time zone private.tz())::date), 0),
        'tips',    coalesce((select sum(x.tip) from public.visits x where x.branch_id = b.id and not x.cancelled
                              and (x.paid_at at time zone private.tz())::date = (now() at time zone private.tz())::date), 0),
        'tickets', (select count(*) from public.visits x where x.branch_id = b.id and not x.cancelled
                              and (x.paid_at at time zone private.tz())::date = (now() at time zone private.tz())::date),
        'ext_total', coalesce((select sum(x.subtotal) from public.visits x where x.branch_id = b.id and x.table_no = 0 and not x.cancelled
                              and (x.paid_at at time zone private.tz())::date = (now() at time zone private.tz())::date), 0),
        'ext_tickets', (select count(*) from public.visits x where x.branch_id = b.id and x.table_no = 0 and not x.cancelled
                              and (x.paid_at at time zone private.tz())::date = (now() at time zone private.tz())::date),
        'desserts', coalesce((select sum(i.qty) from public.order_items i join public.orders o on o.id = i.order_id
                              join public.visits x on x.id = o.visit_id
                              where x.branch_id = b.id and not x.cancelled and o.status <> 'cancelado' and i.cat = 'postres'
                              and (x.paid_at at time zone private.tz())::date = (now() at time zone private.tz())::date), 0)))
      from public.branches b where s.role = 'dueno' or b.id = s.branch_id), '{}'::jsonb) end
  ) into res;
  return res;
end $$;

-- fin de la actualización 006
