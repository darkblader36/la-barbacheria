-- Actualización 003 (20/12/2026): la tablet de origen sabe a qué mesa se movió su cuenta.
-- Pegar completo en Supabase → SQL Editor → Run. Seguro de repetir. No borra datos.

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

revoke execute on function public.visit_moved(uuid) from public, anon;
grant execute on function public.visit_moved(uuid) to authenticated;
-- fin de la actualización 003
