-- 559 — Master Pack Units become a Product Classification (own tab).
-- First allows the new type 'pack_unit' in the taxonomy type check (keeping every
-- type already in use), then adds the usual pack units (Ctn, Bundle, Box, Dozen,
-- Packet) plus every pack name already used on a product, for each organisation.
-- Only what is missing is added. Safe to run again.
do $$
declare
  v_types text[];
begin
  select array(select distinct t from unnest(
           array['product_type','main_group','group','sub_group','class','movement_category','pack_unit']
           || coalesce((select array_agg(distinct taxonomy_type) from public.product_taxonomies), '{}')) t)
    into v_types;
  alter table public.product_taxonomies drop constraint if exists product_taxonomies_taxonomy_type_check;
  execute format('alter table public.product_taxonomies add constraint product_taxonomies_taxonomy_type_check check (taxonomy_type = any (%L::text[]))', v_types);
end $$;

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
