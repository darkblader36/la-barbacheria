-- Actualización 008: corte de caja (turnos, entradas y salidas de efectivo, faltantes y sobrantes).
-- Pegar completo en Supabase → SQL Editor (consulta nueva y vacía) → Run. Seguro de repetir. No borra datos.

-- Caja: un turno abierto a la vez por sucursal. Cada cobro queda ligado al turno abierto en ese momento.
create table if not exists public.cash_sessions (
  id         uuid primary key default gen_random_uuid(),
  branch_id  smallint not null references public.branches(id),
  opened_at  timestamptz not null default now(),
  opened_by  uuid,
  opening    numeric(10,2) not null check (opening >= 0),   -- fondo inicial
  closed_at  timestamptz,
  closed_by  uuid,
  counted    numeric(10,2) check (counted >= 0),            -- efectivo contado al cerrar
  summary    jsonb,                                         -- totales al cerrar (private.cash_sum)
  note       text not null default '',
  fixed      boolean not null default false                 -- el gerente corrigió el conteo
);
create unique index if not exists cash_one_open on public.cash_sessions (branch_id) where closed_at is null;
create index if not exists cash_branch_at on public.cash_sessions (branch_id, opened_at desc);
create table if not exists public.cash_moves (
  id         uuid primary key,                              -- lo genera el dispositivo: reenviar no duplica
  cash_id    uuid not null references public.cash_sessions(id),
  kind       text not null check (kind in ('entrada','salida')),
  amount     numeric(10,2) not null check (amount > 0),
  concept    text not null,
  created_at timestamptz not null default now(),
  created_by uuid
);
create index if not exists cash_moves_cash on public.cash_moves (cash_id);
alter table public.payments add column if not exists cash_id uuid references public.cash_sessions(id);
create index if not exists payments_cash on public.payments (cash_id);

alter table public.cash_sessions enable row level security;
alter table public.cash_moves enable row level security;
revoke all on public.cash_sessions, public.cash_moves from anon, authenticated;

-- Revisa el desglose de un cobro: [{method, amount}] en efectivo, tarjeta y transferencia, que sume el total.
create or replace function private.check_split(p jsonb, p_total numeric) returns void
language plpgsql immutable set search_path = '' as $$
begin
  if jsonb_typeof(p) <> 'array' or jsonb_array_length(p) not between 1 and 20
     or exists (select 1 from jsonb_array_elements(p) e where e->>'method' is null
                or e->>'method' not in ('Efectivo','Tarjeta','Transferencia')
                or jsonb_typeof(e->'amount') is distinct from 'number' or (e->>'amount')::numeric <= 0
                or (e->>'amount')::numeric <> round((e->>'amount')::numeric, 2))
     or (select sum((e->>'amount')::numeric) from jsonb_array_elements(p) e) <> p_total then
    raise exception 'desglose_invalido'; end if;
end $$;

-- Cajero+: confirma el pago completo. Totales del servidor; genera código de cierre.
-- p_payments opcional: [{method, amount}] para mixto o dividido.
create or replace function public.confirm_paid(p_branch smallint, p_table smallint, p_payments jsonb default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare tb public.tables; tot record; code text; p jsonb; m text;
begin
  perform private.require_staff(p_branch, 'cajero');
  select * into tb from public.tables where branch_id = p_branch and table_no = p_table for update;
  if tb.status not in ('ocupada','cuenta') then raise exception 'estado_invalido' using hint = tb.status; end if;
  if not exists (select 1 from public.orders where visit_id = tb.visit_id and status <> 'cancelado') then
    raise exception 'sin_pedidos'; end if;
  update public.visits set tip_locked = true where id = tb.visit_id;
  select * into tot from private.visit_totals(tb.visit_id);
  code := lpad((1000 + floor(random() * 9000))::int::text, 4, '0');
  update public.visits set paid_at = now(), subtotal = tot.subtotal, tip = tot.tip, total = tot.total
   where id = tb.visit_id returning method into m;
  insert into public.visit_secrets (visit_id, branch_id, close_code) values (tb.visit_id, p_branch, code)
  on conflict (visit_id) do update set close_code = excluded.close_code;
  if p_payments is not null then
    perform private.check_split(p_payments, tot.total);
    for p in select * from jsonb_array_elements(p_payments) loop
      insert into public.payments (visit_id, branch_id, method, amount, created_by)
      values (tb.visit_id, p_branch, p->>'method', (p->>'amount')::numeric, auth.uid());
    end loop;
  else
    insert into public.payments (visit_id, branch_id, method, amount, created_by)
    values (tb.visit_id, p_branch, coalesce(m, 'Efectivo'), tot.total, auth.uid());
  end if;
  update public.calls set attended_at = now(), attended_by = auth.uid()
   where visit_id = tb.visit_id and attended_at is null;
  update public.tables set status = 'pagada' where branch_id = p_branch and table_no = p_table;
  perform private.audit('confirmar_pago', 'visit', tb.visit_id::text, p_branch,
                        jsonb_build_object('mesa', p_table, 'total', tot.total, 'propina', tot.tip));
  return jsonb_build_object('ok', true, 'close_code', code, 'total', tot.total);
end $$;

-- Cajero+: cobra desde el panel eligiendo forma de pago y propina, sin pasar por la tablet.
-- Sirve para mesas y para pedidos por teléfono. Si el cliente ya fijó su propina, se respeta.
-- p_split: cuánto se pagó con cada forma (mixto o cuenta dividida), para que cuadre la caja.
drop function if exists public.charge_visit(uuid,text,smallint);
create or replace function public.charge_visit(p_visit_id uuid, p_method text, p_tip_pct smallint default null,
                                               p_split jsonb default null) returns jsonb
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
  if x.table_no > 0 then return public.confirm_paid(x.branch_id, x.table_no, p_split); end if;

  if not exists (select 1 from public.orders where visit_id = x.id and status <> 'cancelado') then
    raise exception 'sin_pedidos'; end if;
  select * into tot from private.visit_totals(x.id);
  update public.visits set tip_locked = true, paid_at = now(), subtotal = tot.subtotal, tip = tot.tip, total = tot.total where id = x.id;
  if p_split is not null then perform private.check_split(p_split, tot.total); end if;
  insert into public.payments (visit_id, branch_id, method, amount, created_by)
  select x.id, x.branch_id, e->>'method', (e->>'amount')::numeric, auth.uid()
    from jsonb_array_elements(coalesce(p_split, jsonb_build_array(jsonb_build_object('method', p_method, 'amount', tot.total)))) e;
  perform private.close_ext_if_done(x.id);
  perform private.audit('confirmar_pago', 'visit', x.id::text, x.branch_id,
                        jsonb_build_object('mesa', 0, 'total', tot.total, 'propina', tot.tip, 'metodo', p_method));
  return jsonb_build_object('ok', true, 'total', tot.total);
end $$;

-- ---------------------------------------------------------------------
-- Corte de caja
-- ---------------------------------------------------------------------
-- Cada cobro se liga al turno abierto de su sucursal. Si no hay turno queda sin ligar y se avisa en el panel.
create or replace function private.payment_cash() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  select id into new.cash_id from public.cash_sessions
   where branch_id = new.branch_id and closed_at is null for share;           -- espera si se está cerrando
  return new;
end $$;
drop trigger if exists payment_cash on public.payments;
create trigger payment_cash before insert on public.payments for each row execute function private.payment_cash();

-- Totales de un turno. "otro": cobros mixtos sin desglose. Lo esperado es solo efectivo (propinas incluidas).
create or replace function private.cash_sum(c uuid) returns jsonb
language sql stable security definer set search_path = '' as $$
  with p as (select coalesce(sum(amount) filter (where method = 'Efectivo'), 0) as ef,
                    coalesce(sum(amount) filter (where method = 'Tarjeta'), 0) as ta,
                    coalesce(sum(amount) filter (where method = 'Transferencia'), 0) as tr,
                    coalesce(sum(amount) filter (where method not in ('Efectivo','Tarjeta','Transferencia')), 0) as ot
               from public.payments where cash_id = c),
       v as (select count(*) as n, coalesce(sum(tip), 0) as tips from public.visits
              where id in (select visit_id from public.payments where cash_id = c)),
       m as (select coalesce(sum(amount) filter (where kind = 'entrada'), 0) as ent,
                    coalesce(sum(amount) filter (where kind = 'salida'), 0) as sal from public.cash_moves where cash_id = c)
  select jsonb_build_object('efectivo', p.ef, 'tarjeta', p.ta, 'transferencia', p.tr, 'otro', p.ot, 'tickets', v.n,
    'tips', v.tips, 'entradas', m.ent, 'salidas', m.sal, 'expected', s.opening + p.ef + m.ent - m.sal)
  from p, v, m, public.cash_sessions s where s.id = c
$$;

-- Cajero+: abre el turno con el fondo inicial.
create or replace function public.open_cash(p_branch smallint, p_opening numeric) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare c uuid;
begin
  perform private.require_staff(p_branch, 'cajero');
  if p_opening is null or p_opening not between 0 and 1000000 then raise exception 'monto_invalido'; end if;
  insert into public.cash_sessions (branch_id, opening, opened_by) values (p_branch, p_opening, auth.uid())
  on conflict do nothing returning id into c;
  if c is null then raise exception 'caja_ya_abierta'; end if;
  perform private.audit('abrir_caja', 'cash', c::text, p_branch, jsonb_build_object('fondo', p_opening));
  return jsonb_build_object('ok', true, 'id', c);
end $$;

-- Cajero+: entrada o salida de efectivo que no es una venta. La salida pide PIN de gerente (o dueño).
create or replace function public.move_cash(p_id uuid, p_cash uuid, p_kind text, p_amount numeric, p_concept text,
                                            p_pin text default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare c public.cash_sessions; scope text; ok boolean; k text := left(btrim(coalesce(p_concept, '')), 120);
begin
  select * into c from public.cash_sessions where id = p_cash for update;
  if not found then raise exception 'caja_cerrada'; end if;
  perform private.require_staff(c.branch_id, 'cajero');
  if exists (select 1 from public.cash_moves where id = p_id and cash_id = c.id) then
    return jsonb_build_object('ok', true, 'duplicado', true); end if;
  if c.closed_at is not null then raise exception 'caja_cerrada'; end if;
  if p_kind is null or p_kind not in ('entrada','salida') or p_amount is null or p_amount <= 0 or p_amount > 1000000 then
    raise exception 'monto_invalido'; end if;
  if k = '' then raise exception 'falta_concepto'; end if;
  if p_kind = 'salida' then
    scope := 'gerente:' || c.branch_id;
    if private.too_many_attempts(scope) then return jsonb_build_object('ok', false, 'error', 'bloqueado'); end if;
    ok := private.check_pin(c.branch_id, 'gerente', coalesce(p_pin, '')) or private.check_pin(null, 'dueno', coalesce(p_pin, ''));
    insert into public.pin_attempts (uid, scope, ok) values (auth.uid(), scope, ok);
    if not ok then return jsonb_build_object('ok', false, 'error', 'pin'); end if;
  end if;
  insert into public.cash_moves (id, cash_id, kind, amount, concept, created_by)
  values (p_id, c.id, p_kind, p_amount, k, auth.uid());
  perform private.audit('mover_efectivo', 'cash', c.id::text, c.branch_id,
                        jsonb_build_object('tipo', p_kind, 'monto', p_amount, 'concepto', k));
  return jsonb_build_object('ok', true);
end $$;

-- Cajero+: cierra el turno con el efectivo contado. Hasta aquí se revela lo esperado (conteo a ciegas).
create or replace function public.close_cash(p_cash uuid, p_counted numeric, p_note text default '') returns jsonb
language plpgsql security definer set search_path = '' as $$
declare c public.cash_sessions; t jsonb;
begin
  select * into c from public.cash_sessions where id = p_cash for update;
  if not found then raise exception 'caja_cerrada'; end if;
  perform private.require_staff(c.branch_id, 'cajero');
  if c.closed_at is not null then raise exception 'caja_cerrada'; end if;
  if p_counted is null or p_counted not between 0 and 10000000 then raise exception 'monto_invalido'; end if;
  t := private.cash_sum(c.id);
  update public.cash_sessions set closed_at = now(), closed_by = auth.uid(), counted = p_counted, summary = t,
    note = left(btrim(coalesce(p_note, '')), 300) where id = c.id;
  perform private.audit('cerrar_caja', 'cash', c.id::text, c.branch_id,
    t || jsonb_build_object('contado', p_counted, 'diferencia', p_counted - (t->>'expected')::numeric));
  return jsonb_build_object('ok', true, 'id', c.id);
end $$;

-- Después del corte: explicar la diferencia (cajero+) o corregir el conteo (gerente+). Todo queda en el registro.
create or replace function public.fix_cash(p_cash uuid, p_note text, p_counted numeric default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare c public.cash_sessions; k text := left(btrim(coalesce(p_note, '')), 300);
begin
  select * into c from public.cash_sessions where id = p_cash for update;
  if not found then raise exception 'caja_cerrada'; end if;
  perform private.require_staff(c.branch_id, case when p_counted is null then 'cajero' else 'gerente' end);
  if c.closed_at is null then raise exception 'estado_invalido'; end if;
  if k = '' then raise exception 'falta_concepto'; end if;
  if p_counted is not null and p_counted not between 0 and 10000000 then raise exception 'monto_invalido'; end if;
  update public.cash_sessions set note = k, counted = coalesce(p_counted, counted),
    fixed = fixed or (p_counted is not null and p_counted <> counted) where id = c.id;
  perform private.audit('corregir_corte', 'cash', c.id::text, c.branch_id,
    jsonb_build_object('nota_antes', c.note, 'nota', k, 'contado_antes', c.counted, 'contado', coalesce(p_counted, c.counted)));
  return jsonb_build_object('ok', true);
end $$;

revoke execute on function private.check_split(jsonb,numeric), private.payment_cash(), private.cash_sum(uuid) from public, anon, authenticated;
revoke execute on function public.confirm_paid(smallint,smallint,jsonb) from public, anon;
grant execute on function public.confirm_paid(smallint,smallint,jsonb) to authenticated;
revoke execute on function public.charge_visit(uuid,text,smallint,jsonb) from public, anon;
grant execute on function public.charge_visit(uuid,text,smallint,jsonb) to authenticated;
revoke execute on function public.open_cash(smallint,numeric) from public, anon;
grant execute on function public.open_cash(smallint,numeric) to authenticated;
revoke execute on function public.move_cash(uuid,uuid,text,numeric,text,text) from public, anon;
grant execute on function public.move_cash(uuid,uuid,text,numeric,text,text) to authenticated;
revoke execute on function public.close_cash(uuid,numeric,text) from public, anon;
grant execute on function public.close_cash(uuid,numeric,text) to authenticated;
revoke execute on function public.fix_cash(uuid,text,numeric) from public, anon;
grant execute on function public.fix_cash(uuid,text,numeric) to authenticated;

create or replace function public.get_state() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare s public.sessions := private.me(); staff boolean; res jsonb;
begin
  if s.uid is null then return jsonb_build_object('session', null); end if;
  staff := s.role <> 'mesa';
  select jsonb_build_object(
    'now', now(),
    'ver', 8,                                               -- última actualización aplicada (la app la consulta)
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
    -- caja (cajero+): turno abierto y últimos cortes. Lo esperado del turno abierto solo lo ve gerente+.
    'cash', case when private.rank(s.role) >= 2 then (
      select jsonb_agg(jsonb_build_object('branch', b.id,
        'open', (select jsonb_build_object('id', c.id, 'opened_at', c.opened_at, 'opening', c.opening,
            'summary', case when private.rank(s.role) >= 3 then private.cash_sum(c.id) end,
            'moves', coalesce((select jsonb_agg(jsonb_build_object('kind', m.kind, 'amount', m.amount, 'concept', m.concept,
                       'time', m.created_at) order by m.created_at) from public.cash_moves m where m.cash_id = c.id), '[]'::jsonb))
          from public.cash_sessions c where c.branch_id = b.id and c.closed_at is null),
        -- cobrado hoy con la caja cerrada (desde que la sucursal empezó a usar la caja)
        'loose', coalesce((select sum(p.amount) from public.payments p where p.branch_id = b.id and p.cash_id is null
            and (p.created_at at time zone private.tz())::date = (now() at time zone private.tz())::date
            and p.created_at > (select min(c.opened_at) from public.cash_sessions c where c.branch_id = b.id)), 0),
        'closed', coalesce((select jsonb_agg(jsonb_build_object('id', c.id, 'opened_at', c.opened_at, 'closed_at', c.closed_at,
              'opening', c.opening, 'counted', c.counted, 'summary', c.summary, 'note', c.note, 'fixed', c.fixed,
              'moves', coalesce((select jsonb_agg(jsonb_build_object('kind', m.kind, 'amount', m.amount, 'concept', m.concept,
                         'time', m.created_at) order by m.created_at) from public.cash_moves m where m.cash_id = c.id), '[]'::jsonb))
              order by c.closed_at desc)
          from (select * from public.cash_sessions k where k.branch_id = b.id and k.closed_at is not null
                order by k.closed_at desc limit 10) c), '[]'::jsonb)))
      from public.branches b where s.role = 'dueno' or b.id = s.branch_id) end,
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

-- fin de la actualización 008
