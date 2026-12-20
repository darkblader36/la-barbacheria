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
  if dst.status <> 'libre' then return jsonb_build_object('ok', false, 'error', 'destino_ocupado'); end if;
  perform private.move_visit(src.visit_id, me.branch_id, p_table);
  return jsonb_build_object('ok', true, 'table', p_table);
end $$;

revoke execute on function public.send_visit(smallint, text) from public, anon;
grant execute on function public.send_visit(smallint, text) to authenticated;
