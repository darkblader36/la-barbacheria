-- Actualización 005: una mesa abierta sin pedidos cuenta como libre al pasar o mover una cuenta.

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

revoke execute on function private.free_if_empty(smallint, smallint) from public, anon, authenticated;
revoke execute on function private.move_visit(uuid, smallint, smallint) from public, anon, authenticated;
revoke execute on function public.pair_table(smallint,smallint,text,boolean,boolean) from public, anon;
grant execute on function public.pair_table(smallint,smallint,text,boolean,boolean) to authenticated;
revoke execute on function public.send_visit(smallint, text) from public, anon;
grant execute on function public.send_visit(smallint, text) to authenticated;
-- fin de la actualización 005
