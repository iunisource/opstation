set lock_timeout = '5s';
-- 537 · Field ordering v2 (everything except the six ALTER TABLE statements)
-- Spec grids, product pack names, free pieces picked by the salesperson,
-- and the extra data the salesperson app needs to order fast on the go.
-- Safe to run more than once. Nothing here changes existing data.
-- If 505 is already used on your side, renumber this file; nothing depends on the number.

-- ── Products: pack name + place in a spec grid ─────────────────────────────
-- The ALTER TABLE statements for products, schemes and field_orders are NOT in this file.
-- Run the six separate statements first (one at a time), then run this file.

-- ── Spec grids (one family = one card in the app) ──────────────────────────
create table if not exists public.spec_families (
  id          text primary key default ('sf_' || replace(gen_random_uuid()::text, '-', '')),
  org_id      text not null,
  name        text not null,
  rows_label  text not null default 'Size',
  cols_label  text not null default 'Type',
  row_order   text[] not null default '{}',
  col_order   text[] not null default '{}',
  is_active   boolean not null default true,
  created_by  text,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);
create index if not exists spec_families_org on public.spec_families (org_id);
alter table public.spec_families enable row level security;

drop policy if exists sf_read on public.spec_families;
create policy sf_read on public.spec_families for select
  using (public._is_org_member(org_id) or public._is_super_admin());
drop policy if exists sf_write on public.spec_families;
create policy sf_write on public.spec_families for all
  using (public._is_org_member(org_id) or public._is_super_admin())
  with check (public._is_org_member(org_id) or public._is_super_admin());

-- Removing a family takes its products out of the grid (the products stay).
create or replace function public.spec_family_remove(p_id text)
returns void language plpgsql security definer set search_path to 'public' as $$
declare v_org text;
begin
  select org_id into v_org from public.spec_families where id = p_id;
  if v_org is null then return; end if;
  if not (public._is_org_member(v_org) or public._is_super_admin()) then
    raise exception 'Not allowed';
  end if;
  update public.products set spec_family_id = null, spec_row = null, spec_col = null
   where org_id = v_org and spec_family_id = p_id;
  delete from public.spec_families where id = p_id;
end $$;
grant execute on function public.spec_family_remove(text) to authenticated;

-- Saves a family's cells in one go: p_cells = [{"product_id":..,"row":..,"col":..}, ...].
-- Products of this family that are not in p_cells are taken out of it.
create or replace function public.spec_family_place(p_id text, p_cells jsonb)
returns void language plpgsql security definer set search_path to 'public' as $$
declare v_org text;
begin
  select org_id into v_org from public.spec_families where id = p_id;
  if v_org is null then raise exception 'Spec grid not found'; end if;
  if not (public._is_org_member(v_org) or public._is_super_admin()) then
    raise exception 'Not allowed';
  end if;
  update public.products set spec_family_id = null, spec_row = null, spec_col = null
   where org_id = v_org and spec_family_id = p_id
     and id::text not in (select c->>'product_id' from jsonb_array_elements(coalesce(p_cells, '[]'::jsonb)) c);
  update public.products p
     set spec_family_id = p_id, spec_row = c->>'row', spec_col = c->>'col'
    from jsonb_array_elements(coalesce(p_cells, '[]'::jsonb)) c
   where p.org_id = v_org and p.id::text = c->>'product_id';
  update public.spec_families set updated_at = now() where id = p_id;
end $$;
grant execute on function public.spec_family_place(text, jsonb) to authenticated;

-- ── Free pieces picked in the app ──────────────────────────────────────────
-- FOC offer option: the shop picks the free pieces from the same spec grid row
-- (same size, any colour or type). Off by default.

-- Free pieces the salesperson picked, kept on the field order itself:
-- [{"product_id":..,"uom_id":..,"qty":..,"scheme_id":..}]. On approval the web
-- adds them to the draft Sales Order as Free of Cost lines.

-- ── Data for the salesperson app ───────────────────────────────────────────
-- Stock on hand per product (all branches of the org), for the stock display setting.
create or replace function public.field_stock(p_org text)
returns table(product_id text, qty numeric)
language plpgsql stable security definer set search_path to 'public' as $$
begin
  if p_org is null or not (public._is_org_member(p_org) or public._is_super_admin()) then return; end if;
  return query
    select s.product_id::text, sum(coalesce(s.quantity, 0))::numeric
      from public.inventory_stock s
     where s.org_id = p_org
     group by s.product_id;
end $$;
grant execute on function public.field_stock(text) to authenticated;

-- Master pack (outer carton) barcodes, so a scan of the carton adds one pack.
-- Reuses get_pack_barcode, which the product form already uses.
create or replace function public.field_pack_barcodes(p_org text)
returns table(product_id text, barcode text)
language plpgsql stable security definer set search_path to 'public' as $$
begin
  if p_org is null or not (public._is_org_member(p_org) or public._is_super_admin()) then return; end if;
  return query
    select x.pid, x.bc from (
      select p.id::text as pid,
             nullif(trim(to_jsonb(public.get_pack_barcode(p_org, p.id))->>'barcode'), '') as bc
        from public.products p
       where p.org_id = p_org and coalesce(p.units_per_carton, 0) > 1
    ) x where x.bc is not null;
end $$;
grant execute on function public.field_pack_barcodes(text) to authenticated;

-- Each shop's last order (its latest final sales invoice within p_days), paid lines only.
create or replace function public.field_last_orders(p_org text, p_customers text[], p_days int default 90)
returns table(customer_id text, invoice_id text, invoice_date date, lines jsonb)
language plpgsql stable security definer set search_path to 'public' as $$
begin
  if p_org is null or not (public._is_org_member(p_org) or public._is_super_admin()) then return; end if;
  return query
  with last_inv as (
    select distinct on (s.customer_id) s.customer_id, s.id, s.voucher_date
      from public.sales_invoices s
     where s.org_id = p_org and s.customer_id = any (p_customers)
       and coalesce(s.is_voided, false) = false and coalesce(s.is_locked, false) = true
       and s.voucher_date >= (now() at time zone 'Asia/Karachi')::date - greatest(coalesce(p_days, 90), 1)
     order by s.customer_id, s.voucher_date desc, s.created_at desc
  )
  select li.customer_id::text, li.id::text, li.voucher_date::date,
         coalesce((
           select jsonb_agg(jsonb_build_object('product_id', x.pid, 'qty', x.q) order by x.q desc)
             from (
               select it.product_id::text as pid, sum(coalesce(nullif(to_jsonb(it)->>'qty_delivered', '')::numeric,
                                     nullif(to_jsonb(it)->>'quantity', '')::numeric, 0)) as q
                 from public.sales_invoice_items it
                where it.invoice_id = li.id and coalesce((to_jsonb(it)->>'is_foc')::boolean, false) = false
                  and it.product_id is not null
                group by it.product_id
             ) x where x.q > 0
         ), '[]'::jsonb)
    from last_inv li;
end $$;
grant execute on function public.field_last_orders(text, text[], int) to authenticated;

-- ── Settings (Admin Settings and the Field Orders gear) ─────────────────────
-- All are off unless an admin turns them on, so the app behaves as today until then:
--   org.field_show_stock        'true'  show stock on the order screen
--   org.field_stock_style       'level' (In stock / Few left / Out) | 'qty' (exact quantity)
--   org.field_block_out_of_stock 'true' stop orders for out-of-stock items
--   org.field_spec_grids        'true'  show spec grids on the order screen
--   org.field_order_in_packs    'true'  order in the product's pack (Ctn, Bundle, Box)
--   org.field_free_pick         'true'  salesperson picks free pieces when an offer allows it
--   org.field_repeat_last       'true'  show the shop's last order with Repeat
--   org.field_repeat_days       '30' | '90' | '180'
