-- Actualización 002 (20/12/2026): menú del gerente, una tablet por mesa, mover y corregir cuentas.
-- Para una base que ya tiene el schema.sql anterior. Pegar completo en Supabase → SQL Editor → Run.
-- Seguro de repetir. No borra datos. (Generado desde schema.sql.)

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
    if dst.status <> 'libre' then raise exception 'destino_ocupado'; end if;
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
      if (select status from public.tables where branch_id = p_branch and table_no = p_table) <> 'libre' then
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

-- Corregir mesa o sucursal de una cuenta, por ejemplo si una tablet estuvo mal configurada.
-- Cuenta abierta dentro de la misma sucursal ("mover mesa"): cajero o más.
-- Cuenta ya cerrada: gerente. A otra sucursal: además PIN del dueño.
create or replace function public.correct_visit(p_visit_id uuid, p_branch smallint, p_table smallint,
                                                p_owner_pin text default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare x public.visits; s public.sessions := private.me(); ok boolean; is_open boolean;
begin
  select * into x from public.visits where id = p_visit_id;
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
    where x.branch_id = p_branch
      and (x.opened_at at time zone private.tz())::date = (now() at time zone private.tz())::date), '[]'::jsonb);
end $$;

revoke execute on function public.pair_table(smallint,smallint,text,boolean,boolean) from public, anon;
grant execute on function public.pair_table(smallint,smallint,text,boolean,boolean) to authenticated;
revoke execute on function public.check_manager_pin(text) from public, anon;
grant execute on function public.check_manager_pin(text) to authenticated;
revoke execute on function public.linked_tables(smallint) from public, anon;
grant execute on function public.linked_tables(smallint) to authenticated;
revoke execute on function public.correct_visit(uuid,smallint,smallint,text) from public, anon;
grant execute on function public.correct_visit(uuid,smallint,smallint,text) to authenticated;
revoke execute on function public.visits_today(smallint) from public, anon;
grant execute on function public.visits_today(smallint) to authenticated;
revoke execute on function private.move_visit(uuid, smallint, smallint) from public, anon, authenticated;
-- fin de la actualización 002
