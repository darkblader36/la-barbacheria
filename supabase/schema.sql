-- =====================================================================
-- La Barbacheria · Esquema del servidor (Supabase / Postgres)
--
-- Cómo se usa: copiar todo este archivo en Supabase → SQL Editor → Run.
-- Se puede ejecutar varias veces: no borra datos.
--
-- Principios
--  * Este archivo es PÚBLICO: no contiene PIN, contraseñas ni claves.
--    Los PIN se cargan aparte desde el SQL Editor (ver supabase/README.md).
--  * Los dispositivos entran con "inicio de sesión anónimo" de Supabase y
--    después se identifican con PIN + rol + sucursal (login_pin / pair_table).
--  * Nadie escribe directo en las tablas: todo cambio pasa por funciones
--    (RPC) que validan rol, sucursal y reglas del negocio, y lo registran
--    en audit_log.
--  * Los precios los calcula el servidor con menu_items / menu_extras;
--    la tablet solo dice qué producto y cuántos.
--  * Cada pedido y llamado trae un id (uuid) generado en la tablet. Si se
--    reenvía, no se duplica. Esto permite la cola sin internet (pendiente 2).
-- =====================================================================

create schema if not exists extensions;
create extension if not exists pgcrypto with schema extensions;

-- Funciones internas: este esquema NO se expone por la API.
create schema if not exists private;
revoke all on schema private from public;

-- ---------------------------------------------------------------------
-- Tablas
-- ---------------------------------------------------------------------
create table if not exists public.branches (
  id          smallint primary key,
  name        text not null,
  table_count smallint not null default 12 check (table_count between 1 and 99)
);

create table if not exists public.menu_items (
  id     text primary key,               -- mismo id que MENU en index.html (p1, b2…)
  cat    text not null,
  name   text not null,
  price  numeric(10,2) not null check (price >= 0),
  active boolean not null default true
);

create table if not exists public.menu_extras (   -- extras con costo (hamburguesa)
  name  text primary key,
  price numeric(10,2) not null check (price >= 0)
);

create table if not exists public.sold_out (      -- agotados por sucursal
  branch_id  smallint not null references public.branches(id),
  product_id text     not null references public.menu_items(id),
  at         timestamptz not null default now(),
  primary key (branch_id, product_id)
);

-- Una "visita" = desde que se abre la mesa hasta que se libera.
create table if not exists public.visits (
  id          uuid primary key default gen_random_uuid(),
  branch_id   smallint not null references public.branches(id),
  table_no    smallint not null,                        -- 0 = pedido por teléfono o mensaje (ext_orders)
  opened_at   timestamptz not null default now(),
  tip_pct     smallint not null default 10 check (tip_pct between 0 and 100),
  tip_locked  boolean  not null default false,
  method      text,                                     -- ver visits_method_check
  bill_at     timestamptz,
  paid_at     timestamptz,
  closed_at   timestamptz,
  cancelled   boolean not null default false,
  subtotal    numeric(10,2),
  tip         numeric(10,2),
  total       numeric(10,2)
);
create index if not exists visits_branch_paid on public.visits (branch_id, paid_at);

create table if not exists public.tables (
  branch_id smallint not null references public.branches(id),
  table_no  smallint not null,
  status    text not null default 'libre' check (status in ('libre','ocupada','cuenta','pagada')),
  visit_id  uuid references public.visits(id),
  primary key (branch_id, table_no)
);

-- Código de cierre: solo lo ve el personal, nunca la tablet de la mesa.
create table if not exists public.visit_secrets (
  visit_id   uuid primary key references public.visits(id),
  branch_id  smallint not null,
  close_code text not null
);

create table if not exists public.orders (
  id         uuid primary key,                 -- generado en el dispositivo
  visit_id   uuid not null references public.visits(id),
  branch_id  smallint not null,
  table_no   smallint not null,
  status     text not null default 'nuevo'
             check (status in ('nuevo','preparando','listo','entregado','cancelado')),
  source     text not null check (source in ('mesa','personal')),
  created_at timestamptz not null default now(),
  created_by uuid,
  updated_at timestamptz not null default now()
);
create index if not exists orders_visit on public.orders (visit_id);
create index if not exists orders_branch_status on public.orders (branch_id, status);

create table if not exists public.order_items (
  id         bigint generated always as identity primary key,
  order_id   uuid not null references public.orders(id),
  branch_id  smallint not null,
  product_id text not null references public.menu_items(id),
  name       text not null,
  cat        text not null,
  unit_price numeric(10,2) not null,
  extra      numeric(10,2) not null default 0,
  qty        smallint not null check (qty between 1 and 50),
  opts       jsonb not null default '[]'::jsonb,
  note       text not null default ''
);
create index if not exists order_items_order on public.order_items (order_id);

create table if not exists public.calls (          -- llamados al mesero
  id          uuid primary key,                   -- generado en el dispositivo
  visit_id    uuid not null references public.visits(id),
  branch_id   smallint not null,
  table_no    smallint not null,
  reason      text not null,
  created_at  timestamptz not null default now(),
  attended_at timestamptz,
  attended_by uuid
);
create index if not exists calls_visit on public.calls (visit_id);

create table if not exists public.payments (
  id         uuid primary key default gen_random_uuid(),
  visit_id   uuid not null references public.visits(id),
  branch_id  smallint not null,
  method     text not null,
  amount     numeric(10,2) not null check (amount >= 0),
  created_at timestamptz not null default now(),
  created_by uuid
);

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
-- Cancelación: motivo y, si cocina ya había empezado, cuánto se perdió (merma).
alter table public.ext_orders add column if not exists cancel_reason text
  check (cancel_reason in ('cliente','no_paso','domicilio','captura','otro'));
alter table public.ext_orders add column if not exists cancel_note text not null default '';
alter table public.ext_orders add column if not exists cancel_lost numeric(10,2);   -- null = cocina no había empezado
alter table public.visits drop constraint if exists visits_method_check;
alter table public.visits add constraint visits_method_check
  check (method in ('Efectivo','Tarjeta','Transferencia','Mixto','Dividir cuenta'));

-- PIN por rol y sucursal (el del dueño no tiene sucursal). Solo el hash.
create table if not exists public.role_pins (
  branch_id  smallint references public.branches(id),
  role       text not null check (role in ('mesero','cajero','gerente','dueno')),
  pin_hash   text not null,
  updated_at timestamptz not null default now(),
  check ((role = 'dueno') = (branch_id is null))
);
create unique index if not exists role_pins_uniq on public.role_pins (coalesce(branch_id, -1), role);

-- Sesión de cada dispositivo (usuario anónimo de Supabase → rol).
create table if not exists public.sessions (
  uid        uuid primary key references auth.users(id) on delete cascade,
  branch_id  smallint references public.branches(id),   -- null = dueño (todas)
  role       text not null check (role in ('mesa','mesero','cajero','gerente','dueno')),
  table_no   smallint,                                   -- solo para 'mesa'
  created_at timestamptz not null default now(),
  expires_at timestamptz not null,
  check ((role = 'mesa') = (table_no is not null))
);

create table if not exists public.pin_attempts (
  id    bigint generated always as identity primary key,
  at    timestamptz not null default now(),
  uid   uuid,
  scope text not null,
  ok    boolean not null
);
create index if not exists pin_attempts_scope on public.pin_attempts (scope, at);
create index if not exists pin_attempts_uid on public.pin_attempts (uid, at);

create table if not exists public.audit_log (
  id        bigint generated always as identity primary key,
  at        timestamptz not null default now(),
  uid       uuid,
  role      text,
  branch_id smallint,
  action    text not null,
  entity    text,
  entity_id text,
  data      jsonb
);
create index if not exists audit_branch_at on public.audit_log (branch_id, at);

-- ---------------------------------------------------------------------
-- Datos base: sucursales y mesas (no borra nada existente)
-- ---------------------------------------------------------------------
insert into public.branches (id, name) values
  (0, 'Sucursal Hidalgo'), (1, 'Sucursal Morelos'), (2, 'Sucursal Fuentes')
on conflict (id) do nothing;

insert into public.tables (branch_id, table_no)
select b.id, n from public.branches b, generate_series(1, b.table_count) n
on conflict do nothing;

-- ---------------------------------------------------------------------
-- Funciones internas
-- ---------------------------------------------------------------------
-- Zona horaria de Reynosa (frontera: sigue el horario de verano de EE. UU.)
create or replace function private.tz() returns text language sql immutable as $$ select 'America/Matamoros' $$;

create or replace function private.me()
returns public.sessions language sql stable security definer set search_path = '' as $$
  select s.* from public.sessions s where s.uid = auth.uid() and s.expires_at > now()
$$;

create or replace function private.my_role() returns text
language sql stable security definer set search_path = '' as $$ select (private.me()).role $$;

create or replace function private.rank(r text) returns int language sql immutable as $$
  select case r when 'mesero' then 1 when 'cajero' then 2 when 'gerente' then 3 when 'dueno' then 4 else 0 end
$$;

-- ¿Puede este dispositivo ver la sucursal b (y la mesa t, si es tablet)?
create or replace function private.can_see(b smallint, t smallint) returns boolean
language sql stable security definer set search_path = '' as $$
  select coalesce((select case
      when s.role = 'dueno' then true
      when s.role = 'mesa'  then s.branch_id = b and s.table_no = t
      else s.branch_id = b end
    from public.sessions s where s.uid = auth.uid() and s.expires_at > now()), false)
$$;

create or replace function private.is_staff_of(b smallint, min_role text default 'mesero') returns boolean
language sql stable security definer set search_path = '' as $$
  select coalesce((select private.rank(s.role) >= private.rank(min_role)
                          and (s.role = 'dueno' or s.branch_id = b)
    from public.sessions s where s.uid = auth.uid() and s.expires_at > now()), false)
$$;

-- La mesa solo ve su visita actual; el personal ve todas las de su sucursal.
create or replace function private.can_see_visit(v uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from public.visits x
    where x.id = v and (
      private.is_staff_of(x.branch_id)
      or (private.can_see(x.branch_id, x.table_no)
          and exists (select 1 from public.tables t where t.visit_id = x.id))))
$$;

create or replace function private.audit(p_action text, p_entity text, p_id text, p_branch smallint, p_data jsonb default null)
returns void language sql security definer set search_path = '' as $$
  insert into public.audit_log (uid, role, branch_id, action, entity, entity_id, data)
  values (auth.uid(), private.my_role(), p_branch, p_action, p_entity, p_id, p_data)
$$;

-- Devuelve la sesión o lanza error si no tiene el rol mínimo en la sucursal.
create or replace function private.require_staff(b smallint, min_role text) returns public.sessions
language plpgsql stable security definer set search_path = '' as $$
declare s public.sessions;
begin
  s := private.me();
  if s.uid is null then raise exception 'sin_sesion' using errcode = '28000'; end if;
  if not private.is_staff_of(b, min_role) then raise exception 'sin_permiso' using errcode = '42501'; end if;
  return s;
end $$;

create or replace function private.require_mesa() returns public.sessions
language plpgsql stable security definer set search_path = '' as $$
declare s public.sessions;
begin
  s := private.me();
  if s.uid is null then raise exception 'sin_sesion' using errcode = '28000'; end if;
  if s.role <> 'mesa' then raise exception 'solo_mesa' using errcode = '42501'; end if;
  return s;
end $$;

-- Freno contra adivinar PIN: 5 fallos por dispositivo o 30 por rol y
-- sucursal en 10 minutos bloquean temporalmente.
create or replace function private.too_many_attempts(p_scope text) returns boolean
language sql stable security definer set search_path = '' as $$
  select (select count(*) from public.pin_attempts
           where uid = auth.uid() and not ok and at > now() - interval '10 minutes') >= 5
      or (select count(*) from public.pin_attempts
           where scope = p_scope and not ok and at > now() - interval '10 minutes') >= 30
$$;

create or replace function private.check_pin(p_branch smallint, p_role text, p_pin text) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.role_pins r
    where r.role = p_role
      and r.branch_id is not distinct from (case when p_role = 'dueno' then null else p_branch end)
      and r.pin_hash = extensions.crypt(p_pin, r.pin_hash))
$$;

-- Para el dueño/administrador desde el SQL Editor (no se expone por la API).
create or replace function private.admin_set_pin(p_branch smallint, p_role text, p_pin text) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if p_pin !~ '^[0-9]{4,8}$' then raise exception 'El PIN debe tener de 4 a 8 dígitos'; end if;
  if p_role = 'dueno' then p_branch := null; end if;
  delete from public.role_pins where role = p_role and branch_id is not distinct from p_branch;
  insert into public.role_pins (branch_id, role, pin_hash)
  values (p_branch, p_role, extensions.crypt(p_pin, extensions.gen_salt('bf', 8)));
end $$;

-- Totales de una visita calculados en el servidor.
create or replace function private.visit_totals(v uuid, out subtotal numeric, out tip numeric, out total numeric)
language sql stable security definer set search_path = '' as $$
  with s as (
    select coalesce(sum((i.unit_price + i.extra) * i.qty), 0)::numeric(10,2) as sub
    from public.order_items i join public.orders o on o.id = i.order_id
    where o.visit_id = v and o.status <> 'cancelado')
  select s.sub, round(s.sub * x.tip_pct / 100.0, 2), s.sub + round(s.sub * x.tip_pct / 100.0, 2)
  from s, public.visits x where x.id = v
$$;

-- Abre una visita en la mesa si está libre. Devuelve el id de la visita.
create or replace function private.ensure_open(b smallint, t smallint) returns uuid
language plpgsql security definer set search_path = '' as $$
declare tb public.tables; v uuid;
begin
  select * into tb from public.tables where branch_id = b and table_no = t for update;
  if not found then raise exception 'mesa_inexistente'; end if;
  if tb.status = 'libre' then
    insert into public.visits (branch_id, table_no) values (b, t) returning id into v;
    update public.tables set status = 'ocupada', visit_id = v where branch_id = b and table_no = t;
    perform private.audit('abrir_mesa', 'visit', v::text, b, jsonb_build_object('mesa', t));
    return v;
  end if;
  return tb.visit_id;
end $$;

-- ---------------------------------------------------------------------
-- Funciones públicas (RPC): acceso
-- ---------------------------------------------------------------------
-- Personal y dueño: PIN + rol + sucursal. Responde {ok, role, branch} o {ok:false, error}.
create or replace function public.login_pin(p_branch smallint, p_role text, p_pin text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare scope text := 'login:' || coalesce(p_branch::text, '-') || ':' || p_role; ok boolean;
begin
  if auth.uid() is null then return jsonb_build_object('ok', false, 'error', 'sin_sesion'); end if;
  if p_role not in ('mesero','cajero','gerente','dueno') then
    return jsonb_build_object('ok', false, 'error', 'rol_invalido'); end if;
  if p_role = 'dueno' then p_branch := null;
  elsif not exists (select 1 from public.branches where id = p_branch) then
    return jsonb_build_object('ok', false, 'error', 'sucursal_invalida'); end if;
  if private.too_many_attempts(scope) then
    return jsonb_build_object('ok', false, 'error', 'bloqueado'); end if;

  ok := private.check_pin(p_branch, p_role, coalesce(p_pin, ''));
  insert into public.pin_attempts (uid, scope, ok) values (auth.uid(), scope, ok);
  if not ok then return jsonb_build_object('ok', false, 'error', 'pin'); end if;

  insert into public.sessions (uid, branch_id, role, table_no, expires_at)
  values (auth.uid(), p_branch, p_role, null,
          now() + case when p_role = 'dueno' then interval '30 days' else interval '16 hours' end)
  on conflict (uid) do update set branch_id = excluded.branch_id, role = excluded.role,
    table_no = null, created_at = now(), expires_at = excluded.expires_at;
  perform private.audit('login', 'session', auth.uid()::text, p_branch, jsonb_build_object('rol', p_role));
  return jsonb_build_object('ok', true, 'role', p_role, 'branch', p_branch);
end $$;

-- Una mesa cuenta como libre si solo se abrió en la tablet (tocaron "empezar") pero no tiene
-- pedidos, llamados ni pagos: esa visita vacía se cancela y la mesa queda libre.
create or replace function private.free_if_empty(b smallint, t smallint) returns boolean
language plpgsql security definer set search_path = '' as $$
declare tb public.tables;
begin
  select * into tb from public.tables where branch_id = b and table_no = t for update;
  if not found then return false; end if;
  if tb.status = 'libre' then return true; end if;
  if tb.status <> 'ocupada'
     or exists (select 1 from public.orders where visit_id = tb.visit_id)
     or exists (select 1 from public.calls where visit_id = tb.visit_id)
     or exists (select 1 from public.payments where visit_id = tb.visit_id) then return false; end if;
  update public.visits set closed_at = now(), cancelled = true where id = tb.visit_id;
  update public.tables set status = 'libre', visit_id = null where branch_id = b and table_no = t;
  perform private.audit('cancelar_mesa_vacia', 'visit', tb.visit_id::text, b, jsonb_build_object('mesa', t));
  return true;
end $$;

-- Mueve una visita (cuenta) a otra mesa o sucursal. Si está abierta, la mesa destino debe estar libre.
create or replace function private.move_visit(v uuid, b smallint, t smallint) returns void
language plpgsql security definer set search_path = '' as $$
declare x public.visits; src public.tables; dst public.tables;
begin
  select * into x from public.visits where id = v for update;
  if not found then raise exception 'visita_inexistente'; end if;
  if x.branch_id = b and x.table_no = t then return; end if;
  select * into dst from public.tables where branch_id = b and table_no = t for update;
  if not found then raise exception 'mesa_invalida'; end if;
  select * into src from public.tables where visit_id = v for update;
  if found then                                   -- cuenta abierta: se mueve la mesa completa
    if not private.free_if_empty(b, t) then raise exception 'destino_ocupado'; end if;
    update public.tables set status = src.status, visit_id = v where branch_id = b and table_no = t;
    update public.tables set status = 'libre', visit_id = null where branch_id = src.branch_id and table_no = src.table_no;
  end if;
  update public.visits        set branch_id = b, table_no = t where id = v;
  update public.orders        set branch_id = b, table_no = t where visit_id = v;
  update public.order_items i set branch_id = b from public.orders o where o.id = i.order_id and o.visit_id = v;
  update public.calls         set branch_id = b, table_no = t where visit_id = v;
  update public.payments      set branch_id = b where visit_id = v;
  update public.visit_secrets set branch_id = b where visit_id = v;
  perform private.audit('mover_cuenta', 'visit', v::text, b,
    jsonb_build_object('de_sucursal', x.branch_id, 'de_mesa', x.table_no, 'a_sucursal', b, 'a_mesa', t));
end $$;

-- Vincular una tablet a una mesa: requiere PIN de gerente de la sucursal (o del dueño).
-- Una sola tablet por mesa: si ya hay otra, responde 'mesa_vinculada' salvo p_force (la otra queda desvinculada).
-- p_move: si esta tablet ya estaba en otra mesa con cuenta abierta, la cuenta se mueve con ella
--         (a otra sucursal solo con PIN del dueño).
drop function if exists public.pair_table(smallint, smallint, text);
create or replace function public.pair_table(p_branch smallint, p_table smallint, p_pin text,
                                             p_force boolean default false, p_move boolean default false) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare scope text := 'pair:' || p_branch; ok boolean; is_owner boolean; me public.sessions := private.me(); v uuid;
begin
  if auth.uid() is null then return jsonb_build_object('ok', false, 'error', 'sin_sesion'); end if;
  if not exists (select 1 from public.tables where branch_id = p_branch and table_no = p_table) then
    return jsonb_build_object('ok', false, 'error', 'mesa_invalida'); end if;
  if private.too_many_attempts(scope) then
    return jsonb_build_object('ok', false, 'error', 'bloqueado'); end if;

  is_owner := private.check_pin(null, 'dueno', coalesce(p_pin, ''));
  ok := is_owner or private.check_pin(p_branch, 'gerente', coalesce(p_pin, ''));
  insert into public.pin_attempts (uid, scope, ok) values (auth.uid(), scope, ok);
  if not ok then return jsonb_build_object('ok', false, 'error', 'pin'); end if;

  if exists (select 1 from public.sessions where role = 'mesa' and branch_id = p_branch and table_no = p_table
               and uid <> auth.uid() and expires_at > now()) then
    if not p_force then return jsonb_build_object('ok', false, 'error', 'mesa_vinculada'); end if;
    delete from public.sessions where role = 'mesa' and branch_id = p_branch and table_no = p_table and uid <> auth.uid();
    perform private.audit('reemplazar_tablet', 'session', null, p_branch, jsonb_build_object('mesa', p_table));
  end if;

  if p_move and me.role = 'mesa' and (me.branch_id, me.table_no) is distinct from (p_branch, p_table) then
    select visit_id into v from public.tables where branch_id = me.branch_id and table_no = me.table_no;
    if v is not null then
      if me.branch_id <> p_branch and not is_owner then
        return jsonb_build_object('ok', false, 'error', 'requiere_dueno'); end if;
      if not private.free_if_empty(p_branch, p_table) then
        return jsonb_build_object('ok', false, 'error', 'destino_ocupado'); end if;
      perform private.move_visit(v, p_branch, p_table);
    end if;
  end if;

  insert into public.sessions (uid, branch_id, role, table_no, expires_at)
  values (auth.uid(), p_branch, 'mesa', p_table, now() + interval '365 days')
  on conflict (uid) do update set branch_id = excluded.branch_id, role = 'mesa',
    table_no = excluded.table_no, created_at = now(), expires_at = excluded.expires_at;
  perform private.audit('vincular_tablet', 'session', auth.uid()::text, p_branch, jsonb_build_object('mesa', p_table));
  return jsonb_build_object('ok', true, 'role', 'mesa', 'branch', p_branch, 'table', p_table);
end $$;

-- Verifica el PIN del gerente de la sucursal del dispositivo (o del dueño) sin cambiar nada.
-- Lo usa el menú secreto de la tablet.
create or replace function public.check_manager_pin(p_pin text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare me public.sessions := private.me(); scope text; ok boolean;
begin
  if me.uid is null then return jsonb_build_object('ok', false, 'error', 'sin_sesion'); end if;
  scope := 'gerente:' || coalesce(me.branch_id::text, '-');
  if private.too_many_attempts(scope) then return jsonb_build_object('ok', false, 'error', 'bloqueado'); end if;
  ok := private.check_pin(me.branch_id, 'gerente', coalesce(p_pin, '')) or private.check_pin(null, 'dueno', coalesce(p_pin, ''));
  insert into public.pin_attempts (uid, scope, ok) values (auth.uid(), scope, ok);
  return jsonb_build_object('ok', ok, 'error', case when ok then null else 'pin' end);
end $$;

-- Mesas de una sucursal que ya tienen una tablet vinculada (para avisar al vincular).
create or replace function public.linked_tables(p_branch smallint) returns smallint[]
language sql stable security definer set search_path = '' as $$
  select coalesce(array_agg(distinct table_no order by table_no), '{}') from public.sessions
   where role = 'mesa' and branch_id = p_branch and expires_at > now() and uid is distinct from auth.uid()
$$;

-- Menú del gerente en la tablet: pasar la cuenta abierta de esta mesa a otra mesa libre de la sucursal
-- (los clientes se cambiaron de lugar). Pide el PIN del gerente (o del dueño) en el momento.
create or replace function public.send_visit(p_table smallint, p_pin text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare me public.sessions := private.me(); scope text; ok boolean; src public.tables; dst public.tables;
begin
  if me.role is distinct from 'mesa' then raise exception 'sin_permiso'; end if;
  scope := 'gerente:' || me.branch_id;
  if private.too_many_attempts(scope) then return jsonb_build_object('ok', false, 'error', 'bloqueado'); end if;
  ok := private.check_pin(me.branch_id, 'gerente', coalesce(p_pin, '')) or private.check_pin(null, 'dueno', coalesce(p_pin, ''));
  insert into public.pin_attempts (uid, scope, ok) values (auth.uid(), scope, ok);
  if not ok then return jsonb_build_object('ok', false, 'error', 'pin'); end if;
  select * into src from public.tables where branch_id = me.branch_id and table_no = me.table_no;
  if src.visit_id is null then return jsonb_build_object('ok', false, 'error', 'sin_cuenta'); end if;
  if src.status = 'pagada' then return jsonb_build_object('ok', false, 'error', 'ya_pagada'); end if;
  select * into dst from public.tables where branch_id = me.branch_id and table_no = p_table;
  if not found or p_table = me.table_no then return jsonb_build_object('ok', false, 'error', 'mesa_invalida'); end if;
  if not private.free_if_empty(me.branch_id, p_table) then return jsonb_build_object('ok', false, 'error', 'destino_ocupado'); end if;
  perform private.move_visit(src.visit_id, me.branch_id, p_table);
  return jsonb_build_object('ok', true, 'table', p_table);
end $$;

-- Dónde quedó una cuenta abierta (la tablet de la mesa de origen avisa "Tu cuenta pasó a la mesa N").
-- Solo para dispositivos con sesión; el id de la visita no se puede adivinar.
create or replace function public.visit_moved(p_visit_id uuid) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare t public.tables;
begin
  if (private.me()).uid is null then return null; end if;
  select * into t from public.tables where visit_id = p_visit_id;
  if not found then return null; end if;
  return jsonb_build_object('branch', t.branch_id, 'table', t.table_no);
end $$;

create or replace function public.logout() returns void
language plpgsql security definer set search_path = '' as $$
declare s public.sessions := private.me();
begin
  if s.uid is not null then perform private.audit('logout', 'session', s.uid::text, s.branch_id); end if;
  delete from public.sessions where uid = auth.uid();
end $$;

-- Gerente cambia PIN de mesero/cajero/gerente de su sucursal; el dueño, cualquiera.
create or replace function public.set_pin(p_branch smallint, p_role text, p_pin text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare s public.sessions := private.me();
begin
  if s.uid is null then raise exception 'sin_sesion' using errcode = '28000'; end if;
  if p_role = 'dueno' then p_branch := null; end if;
  if not (s.role = 'dueno' or (s.role = 'gerente' and s.branch_id = p_branch and p_role <> 'dueno')) then
    raise exception 'sin_permiso' using errcode = '42501'; end if;
  perform private.admin_set_pin(p_branch, p_role, p_pin);
  -- cierra las sesiones abiertas con el PIN anterior (menos la propia)
  delete from public.sessions where role = p_role and branch_id is not distinct from p_branch and uid <> s.uid;
  perform private.audit('cambiar_pin', 'role_pin', p_role, p_branch);
  return jsonb_build_object('ok', true);
end $$;

-- ---------------------------------------------------------------------
-- Funciones públicas (RPC): tablet de mesa
-- ---------------------------------------------------------------------
create or replace function public.open_table() returns uuid
language plpgsql security definer set search_path = '' as $$
declare s public.sessions := private.require_mesa();
begin
  return private.ensure_open(s.branch_id, s.table_no);
end $$;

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

create or replace function public.call_waiter(p_call_id uuid, p_reason text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare s public.sessions := private.require_mesa(); v uuid;
begin
  if exists (select 1 from public.calls where id = p_call_id) then
    return jsonb_build_object('ok', true, 'duplicado', true); end if;
  select visit_id into v from public.tables where branch_id = s.branch_id and table_no = s.table_no;
  if v is null then v := private.ensure_open(s.branch_id, s.table_no); end if;
  insert into public.calls (id, visit_id, branch_id, table_no, reason)
  values (p_call_id, v, s.branch_id, s.table_no, left(coalesce(p_reason, 'Llamar al mesero'), 80));
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.set_tip(p_pct smallint) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare s public.sessions := private.require_mesa(); v public.visits;
begin
  select x.* into v from public.visits x join public.tables t on t.visit_id = x.id
   where t.branch_id = s.branch_id and t.table_no = s.table_no for update of x;
  if not found then raise exception 'mesa_libre'; end if;
  if v.tip_locked then raise exception 'propina_fija'; end if;
  if p_pct not between 0 and 100 then raise exception 'propina_invalida'; end if;
  update public.visits set tip_pct = p_pct where id = v.id;
  return jsonb_build_object('ok', true);
end $$;

-- Pedir la cuenta: solo si todos los pedidos están entregados. Fija la propina.
create or replace function public.request_bill(p_method text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare s public.sessions := private.require_mesa(); tb public.tables;
begin
  select * into tb from public.tables where branch_id = s.branch_id and table_no = s.table_no for update;
  if tb.status <> 'ocupada' then raise exception 'estado_invalido' using hint = tb.status; end if;
  if p_method not in ('Efectivo','Tarjeta','Mixto','Dividir cuenta') then raise exception 'metodo_invalido'; end if;
  if not exists (select 1 from public.orders where visit_id = tb.visit_id and status <> 'cancelado') then
    raise exception 'sin_pedidos'; end if;
  if exists (select 1 from public.orders where visit_id = tb.visit_id and status not in ('entregado','cancelado')) then
    raise exception 'pedidos_pendientes'; end if;
  update public.visits set method = p_method, tip_locked = true, bill_at = now() where id = tb.visit_id;
  update public.tables set status = 'cuenta' where branch_id = tb.branch_id and table_no = tb.table_no;
  perform private.audit('pedir_cuenta', 'visit', tb.visit_id::text, tb.branch_id, jsonb_build_object('metodo', p_method));
  return jsonb_build_object('ok', true);
end $$;

-- Regresar al menú desde "cuenta" (la propina sigue fija).
create or replace function public.back_to_menu() returns jsonb
language plpgsql security definer set search_path = '' as $$
declare s public.sessions := private.require_mesa(); tb public.tables;
begin
  select * into tb from public.tables where branch_id = s.branch_id and table_no = s.table_no for update;
  if tb.status <> 'cuenta' then raise exception 'estado_invalido' using hint = tb.status; end if;
  update public.visits set method = null where id = tb.visit_id;
  update public.tables set status = 'ocupada' where branch_id = tb.branch_id and table_no = tb.table_no;
  return jsonb_build_object('ok', true);
end $$;

-- La tablet escribe el código que le dio el personal para quedar libre.
create or replace function public.close_table(p_code text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare s public.sessions := private.require_mesa(); tb public.tables; ok boolean;
        scope text := 'close:' || s.branch_id || ':' || s.table_no;
begin
  if private.too_many_attempts(scope) then return jsonb_build_object('ok', false, 'error', 'bloqueado'); end if;
  select * into tb from public.tables where branch_id = s.branch_id and table_no = s.table_no for update;
  if tb.status <> 'pagada' then return jsonb_build_object('ok', false, 'error', 'no_pagada'); end if;
  ok := exists (select 1 from public.visit_secrets where visit_id = tb.visit_id and close_code = p_code);
  insert into public.pin_attempts (uid, scope, ok) values (auth.uid(), scope, ok);
  if not ok then return jsonb_build_object('ok', false, 'error', 'codigo'); end if;
  update public.visits set closed_at = now() where id = tb.visit_id;
  update public.tables set status = 'libre', visit_id = null where branch_id = tb.branch_id and table_no = tb.table_no;
  perform private.audit('cerrar_mesa', 'visit', tb.visit_id::text, tb.branch_id, jsonb_build_object('mesa', tb.table_no));
  return jsonb_build_object('ok', true);
end $$;

-- ---------------------------------------------------------------------
-- Funciones públicas (RPC): panel del restaurante
-- ---------------------------------------------------------------------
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

create or replace function public.attend_call(p_call_id uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare c public.calls;
begin
  select * into c from public.calls where id = p_call_id for update;
  if not found then raise exception 'llamado_inexistente'; end if;
  perform private.require_staff(c.branch_id, 'mesero');
  update public.calls set attended_at = coalesce(attended_at, now()), attended_by = auth.uid() where id = p_call_id;
  return jsonb_build_object('ok', true);
end $$;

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

-- ---------------------------------------------------------------------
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

-- Liberar sin código. Si estaba pagada: cualquier personal. Si no: cajero+ (se cancela la visita).
create or replace function public.release_table(p_branch smallint, p_table smallint) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare tb public.tables;
begin
  select * into tb from public.tables where branch_id = p_branch and table_no = p_table for update;
  if not found then raise exception 'mesa_inexistente'; end if;
  if tb.status = 'libre' then return jsonb_build_object('ok', true); end if;
  perform private.require_staff(p_branch, case when tb.status = 'pagada' then 'mesero' else 'cajero' end);
  update public.visits set closed_at = now(), cancelled = (tb.status <> 'pagada') where id = tb.visit_id;
  update public.tables set status = 'libre', visit_id = null where branch_id = p_branch and table_no = p_table;
  perform private.audit(case when tb.status = 'pagada' then 'cerrar_mesa' else 'cancelar_mesa' end,
                        'visit', tb.visit_id::text, p_branch, jsonb_build_object('mesa', p_table, 'estado', tb.status));
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.set_sold_out(p_branch smallint, p_product text, p_off boolean) returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  perform private.require_staff(p_branch, 'mesero');
  if p_off then
    insert into public.sold_out (branch_id, product_id) values (p_branch, p_product) on conflict do nothing;
  else
    delete from public.sold_out where branch_id = p_branch and product_id = p_product;
  end if;
  perform private.audit(case when p_off then 'agotar' else 'reactivar' end, 'menu_item', p_product, p_branch);
  return jsonb_build_object('ok', true);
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

-- ---------------------------------------------------------------------
-- Estado completo visible para este dispositivo (una sola llamada).
-- La app lo pide al iniciar y cada vez que el tiempo real avisa un cambio.
-- ---------------------------------------------------------------------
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

-- ---------------------------------------------------------------------
-- Seguridad de filas (RLS): solo lectura, y solo lo que le toca a cada uno.
-- Sin políticas de escritura: las tablas solo cambian por las funciones.
-- ---------------------------------------------------------------------
do $$
declare t text;
begin
  foreach t in array array['branches','menu_items','menu_extras','sold_out','visits','tables','visit_secrets',
                           'orders','order_items','calls','payments','ext_orders','cash_sessions','cash_moves','role_pins','sessions','pin_attempts','audit_log']
  loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke insert, update, delete, truncate on public.%I from anon, authenticated', t);
  end loop;
end $$;

-- Permiso explícito de lectura (las reglas RLS de abajo deciden qué filas ve cada uno).
-- Hace falta para el tiempo real: los proyectos nuevos de Supabase no lo dan por defecto.
grant usage on schema public to authenticated;
grant select on public.branches, public.menu_items, public.menu_extras, public.sold_out, public.visits, public.tables,
  public.visit_secrets, public.orders, public.order_items, public.calls, public.payments, public.ext_orders, public.sessions, public.audit_log
  to authenticated;
revoke all on public.role_pins, public.pin_attempts, public.cash_sessions, public.cash_moves from anon, authenticated;

drop policy if exists r on public.branches;      create policy r on public.branches      for select to authenticated using (true);
drop policy if exists r on public.menu_items;    create policy r on public.menu_items    for select to authenticated using (true);
drop policy if exists r on public.menu_extras;   create policy r on public.menu_extras   for select to authenticated using (true);
drop policy if exists r on public.sold_out;      create policy r on public.sold_out      for select to authenticated
  using (private.can_see(branch_id, null) or private.my_role() = 'mesa' and (private.me()).branch_id = branch_id);
drop policy if exists r on public.tables;        create policy r on public.tables        for select to authenticated using (private.can_see(branch_id, table_no));
drop policy if exists r on public.visits;        create policy r on public.visits        for select to authenticated using (private.can_see_visit(id));
drop policy if exists r on public.visit_secrets; create policy r on public.visit_secrets for select to authenticated using (private.is_staff_of(branch_id));
drop policy if exists r on public.orders;        create policy r on public.orders        for select to authenticated using (private.can_see_visit(visit_id));
drop policy if exists r on public.order_items;   create policy r on public.order_items   for select to authenticated
  using (exists (select 1 from public.orders o where o.id = order_id and private.can_see_visit(o.visit_id)));
drop policy if exists r on public.calls;         create policy r on public.calls         for select to authenticated using (private.can_see_visit(visit_id));
drop policy if exists r on public.payments;      create policy r on public.payments      for select to authenticated using (private.is_staff_of(branch_id, 'cajero'));
drop policy if exists r on public.ext_orders;    create policy r on public.ext_orders    for select to authenticated using (private.is_staff_of(branch_id));
drop policy if exists r on public.sessions;      create policy r on public.sessions      for select to authenticated using (uid = auth.uid());
drop policy if exists r on public.audit_log;     create policy r on public.audit_log     for select to authenticated using (private.is_staff_of(branch_id, 'gerente'));
-- role_pins, pin_attempts, cash_sessions y cash_moves (se ven con get_state): sin políticas = nadie los lee por la API.

-- Las funciones internas las usan las políticas: el rol autenticado debe poder ejecutarlas.
grant usage on schema private to authenticated;
revoke execute on all functions in schema private from public, anon, authenticated;
grant execute on function private.me(), private.my_role(), private.rank(text), private.can_see(smallint, smallint),
  private.is_staff_of(smallint, text), private.can_see_visit(uuid) to authenticated;

-- RPC: solo usuarios con sesión de Supabase (anónima incluida), nunca "anon" sin sesión.
do $$
declare f text;
begin
  foreach f in array array['login_pin(smallint,text,text)','pair_table(smallint,smallint,text,boolean,boolean)','logout()',
    'check_manager_pin(text)','linked_tables(smallint)','visit_moved(uuid)','send_visit(smallint,text)','correct_visit(uuid,smallint,smallint,text)','visits_today(smallint)',
    'set_pin(smallint,text,text)','open_table()','place_order(uuid,jsonb,smallint,smallint)',
    'call_waiter(uuid,text)','set_tip(smallint)','request_bill(text)','back_to_menu()','close_table(text)',
    'set_order_status(uuid,text)','attend_call(uuid)','confirm_paid(smallint,smallint,jsonb)',
    'place_ext(uuid,smallint,jsonb,jsonb,uuid)','update_ext(uuid,jsonb)','cancel_ext(uuid,text,text,text)','charge_visit(uuid,text,smallint,jsonb)',
    'open_cash(smallint,numeric)','move_cash(uuid,uuid,text,numeric,text,text)','close_cash(uuid,numeric,text)','fix_cash(uuid,text,numeric)',
    'release_table(smallint,smallint)','set_sold_out(smallint,text,boolean)','get_state()']
  loop
    execute format('revoke execute on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;

-- ---------------------------------------------------------------------
-- Tiempo real: avisar cambios de estas tablas (respetando RLS).
-- ---------------------------------------------------------------------
do $$
declare t text;
begin
  foreach t in array array['tables','visits','orders','calls','sold_out','visit_secrets'] loop
    if not exists (select 1 from pg_publication_tables
                   where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = t) then
      execute format('alter publication supabase_realtime add table public.%I', t);
    end if;
  end loop;
end $$;
