-- 496 — read the saved road distances of many trips in ONE request.
-- The Combined Trip Summary used to call the route-distances server function once per trip, even
-- when every answer was already saved; now it reads all saved answers at once and only asks the
-- server function for trips never measured before. Safe to run again.

create or replace function public.route_distance_cached_many(p_org text, p_keys text[])
returns table (points_key text, legs jsonb)
language plpgsql stable security definer set search_path to 'public' as $$
begin
  if not (public._is_org_member(p_org) or public._is_super_admin()) then
    raise exception 'not_member';
  end if;
  return query
    select c.points_key, c.legs
      from public.route_distance_cache c
     where c.org_id = p_org and c.points_key = any (p_keys);
end $$;

revoke execute on function public.route_distance_cached_many(text, text[]) from public, anon;
grant execute on function public.route_distance_cached_many(text, text[]) to authenticated;

notify pgrst, 'reload schema';
select 'route_distance_cached_many ready' as status;
