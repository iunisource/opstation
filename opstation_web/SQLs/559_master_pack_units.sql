-- 559 — Master Pack Units become a Product Classification (own tab).
-- Adds the usual ones (Ctn, Bundle, Box, Dozen, Packet) plus every pack name
-- already used on a product, for each organisation. Only what is missing is added.
-- Safe to run again.
do $$
declare
  r record;
  v_n int := 0;
begin
  for r in
    select o.org_id, b.nm
      from (select distinct org_id from public.products where org_id is not null
            union select distinct org_id from public.product_taxonomies where org_id is not null
            union select 'org_1782511928190') o
      cross join lateral (
        select unnest(array['Ctn','Bundle','Box','Dozen','Packet']) as nm
        union
        select distinct btrim(p.pack_name) from public.products p
         where p.org_id = o.org_id and nullif(btrim(coalesce(p.pack_name,'')), '') is not null
      ) b
  loop
    if not exists (select 1 from public.product_taxonomies x
                    where x.org_id = r.org_id and x.taxonomy_type = 'pack_unit'
                      and lower(btrim(x.name)) = lower(r.nm)) then
      insert into public.product_taxonomies (id, org_id, taxonomy_type, name)
      values ('ptax_' || (extract(epoch from clock_timestamp()) * 1000000)::bigint || '_' || v_n, r.org_id, 'pack_unit', r.nm);
      v_n := v_n + 1;
    end if;
  end loop;
  raise notice 'Added % master pack units', v_n;
end $$;

select org_id, name from public.product_taxonomies
 where taxonomy_type = 'pack_unit' order by org_id, name;
