-- Actualización 007: cancelar un pedido por teléfono ya empezado pide motivo y PIN del gerente, y registra la merma.
-- Pegar completo en Supabase → SQL Editor (consulta nueva y vacía) → Run. Seguro de repetir. No borra datos.

-- Cancelación: motivo y, si cocina ya había empezado, cuánto se perdió (merma).
alter table public.ext_orders add column if not exists cancel_reason text
  check (cancel_reason in ('cliente','no_paso','domicilio','captura','otro'));
alter table public.ext_orders add column if not exists cancel_note text not null default '';
alter table public.ext_orders add column if not exists cancel_lost numeric(10,2);   -- null = cocina no había empezado

-- Mesero+: nuevo/preparando/listo/entregado. Cancelar: gerente+.
-- Un pedido por teléfono ya pagado se cierra solo al entregarse. Se cancela con cancel_ext y no regresa a
-- "nuevo" (así no se puede evitar el PIN del gerente).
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
  if x.table_no = 0 and (p_status = 'cancelado' or (p_status = 'nuevo' and o.status <> 'nuevo')) then
    raise exception 'estado_invalido'; end if;
  update public.orders set status = p_status, updated_at = now() where id = p_order_id;
  if x.table_no = 0 and x.paid_at is not null then perform private.close_ext_if_done(x.id); end if;
  perform private.audit('estado_pedido', 'order', p_order_id::text, o.branch_id,
                        jsonb_build_object('de', o.status, 'a', p_status));
  return jsonb_build_object('ok', true);
end $$;

-- Cajero+: cancela un pedido por teléfono que no se ha pagado. Si cocina ya empezó, exige motivo y PIN de
-- gerente (o dueño), y guarda como merma el importe de lo ya empezado.
drop function if exists public.cancel_ext(uuid);
create or replace function public.cancel_ext(p_visit_id uuid, p_reason text default null, p_note text default null,
                                             p_pin text default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare x public.visits := private.ext_open(p_visit_id, 'cajero'); scope text := 'gerente:' || x.branch_id;
        nt text := left(btrim(coalesce(p_note, '')), 200); as_owner boolean := false; ok boolean; lost numeric; st jsonb;
begin
  select jsonb_agg(o.status order by o.created_at),
         sum((select sum((i.unit_price + i.extra) * i.qty) from public.order_items i where i.order_id = o.id))
           filter (where o.status in ('preparando','listo','entregado'))
    into st, lost from public.orders o where o.visit_id = x.id and o.status <> 'cancelado';
  if p_reason is not null and p_reason not in ('cliente','no_paso','domicilio','captura','otro') then
    raise exception 'motivo_invalido'; end if;
  if lost is not null then
    if p_reason is null or (p_reason = 'otro' and nt = '') then raise exception 'motivo_invalido'; end if;
    if p_pin is null then return jsonb_build_object('ok', false, 'error', 'pide_pin'); end if;
    if private.too_many_attempts(scope) then return jsonb_build_object('ok', false, 'error', 'bloqueado'); end if;
    ok := private.check_pin(x.branch_id, 'gerente', p_pin);
    if not ok then as_owner := private.check_pin(null, 'dueno', p_pin); ok := as_owner; end if;
    insert into public.pin_attempts (uid, scope, ok) values (auth.uid(), scope, ok);
    if not ok then return jsonb_build_object('ok', false, 'error', 'pin'); end if;
  end if;
  update public.ext_orders set cancel_reason = p_reason, cancel_note = nt, cancel_lost = lost where visit_id = x.id;
  update public.orders set status = 'cancelado', updated_at = now() where visit_id = x.id and status <> 'cancelado';
  update public.visits set closed_at = now(), cancelled = true where id = x.id;
  perform private.audit('cancelar_pedido_tel', 'visit', x.id::text, x.branch_id, jsonb_build_object(
    'motivo', p_reason, 'nota', nt, 'estados', st, 'merma', lost,
    'autorizo', case when lost is null then null when as_owner then 'dueno' else 'gerente' end));
  return jsonb_build_object('ok', true, 'lost', lost);
end $$;

revoke execute on function public.cancel_ext(uuid,text,text,text) from public, anon;
grant execute on function public.cancel_ext(uuid,text,text,text) to authenticated;

create or replace function public.get_state() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare s public.sessions := private.me(); staff boolean; res jsonb;
begin
  if s.uid is null then return jsonb_build_object('session', null); end if;
  staff := s.role <> 'mesa';
  select jsonb_build_object(
    'now', now(),
    'ver', 7,                                               -- última actualización aplicada (la app la consulta)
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
        'cancel_reason', e.cancel_reason, 'cancel_note', e.cancel_note, 'cancel_lost', e.cancel_lost,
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

-- fin de la actualización 007
