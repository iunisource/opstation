-- 562 — Sample issuance (samples given to customers; stock out, return, copy to SO).
-- Needs 342/386 (_acting_user / _is_org_*), the stock-transfer functions (dispatch_stock_transfer /
-- receive_stock_transfer / next_stock_transfer_number) and next_voucher_number. Safe to run again.
--
-- How stock moves: issuing a sample is a stock transfer from the branch to a hidden off-site
-- location called "Samples Out" (is_virtual). So stock leaves the branch and keeps its cost,
-- and NO journal entry is posted (the books stay as they are). A return is the transfer back.
-- "Copy to SO" puts whatever is still out back into the branch and makes a draft Sales Order.
--
-- Tables have no direct access: everything goes through the functions below.

create table if not exists public.sample_issues (
  id              text primary key,
  org_id          text not null,
  branch_id       text not null,
  voucher_number  text not null,
  customer_id     text not null,
  issue_date      date not null default current_date,
  return_due_days integer,                       -- null / 0 = no return expected
  remark          text not null check (btrim(remark) <> ''),
  status          text not null default 'issued', -- issued | partly_returned | returned | converted
  transfer_id     text,
  so_id           text,
  so_number       text,
  created_by      text,
  created_by_name text,
  created_at      timestamptz not null default now(),
  unique (org_id, voucher_number)
);
create index if not exists sample_issues_org_date on public.sample_issues (org_id, issue_date desc);
create index if not exists sample_issues_customer on public.sample_issues (org_id, customer_id);

create table if not exists public.sample_issue_items (
  id            text primary key,
  sample_id     text not null references public.sample_issues(id) on delete cascade,
  org_id        text not null,
  product_id    text not null,
  uom_id        text,
  quantity      numeric not null check (quantity > 0),
  returned_qty  numeric not null default 0
);
create index if not exists sample_issue_items_sample on public.sample_issue_items (sample_id);

create table if not exists public.sample_returns (
  id              text primary key,
  org_id          text not null,
  sample_id       text not null references public.sample_issues(id) on delete cascade,
  return_date     date not null default current_date,
  kind            text not null default 'return',  -- return | converted
  remark          text,
  transfer_id     text,
  created_by      text,
  created_by_name text,
  created_at      timestamptz not null default now()
);
create index if not exists sample_returns_sample on public.sample_returns (sample_id);

create table if not exists public.sample_return_items (
  id             text primary key,
  return_id      text not null references public.sample_returns(id) on delete cascade,
  sample_item_id text not null,
  quantity       numeric not null check (quantity > 0)
);

alter table public.sample_issues       enable row level security;
alter table public.sample_issue_items  enable row level security;
alter table public.sample_returns      enable row level security;
alter table public.sample_return_items enable row level security;
revoke all on public.sample_issues, public.sample_issue_items, public.sample_returns, public.sample_return_items
  from anon, authenticated;

-- The hidden "Samples Out" location of a company (created the first time it is needed).
create or replace function public._sample_location(p_org text)
returns text language plpgsql security definer set search_path to 'public' as $$
declare v_id text := 'smp_' || p_org;
begin
  insert into public.branches (id, org_id, name, is_active, is_virtual)
  values (v_id, p_org, 'Samples Out', true, true)
  on conflict (id) do nothing;
  return v_id;
end $$;

create or replace function public._sample_next_number(p_org text)
returns text language plpgsql security definer set search_path to 'public' as $$
declare v_year text := to_char(current_date, 'YYYY'); v_n integer;
begin
  perform pg_advisory_xact_lock(hashtext('sample_no_' || p_org));
  select coalesce(max(substring(voucher_number from '(\d+)$')::integer), 0) + 1 into v_n
    from public.sample_issues where org_id = p_org and voucher_number like 'SMP-' || v_year || '-%';
  return 'SMP-' || v_year || '-' || lpad(v_n::text, 4, '0');
end $$;

-- Moves stock between two branches with the same functions the Stock Transfer screen uses:
-- dispatch (stock leaves) then receive (stock lands). Returns the transfer id.
create or replace function public._sample_move(
  p_org text, p_from text, p_to text, p_date date, p_note text, p_uid text, p_lines jsonb)
returns text language plpgsql security definer set search_path to 'public' as $$
declare v_tid text; v_no text; r jsonb; v_n integer := 0;
begin
  v_tid := 'st_' || (extract(epoch from clock_timestamp()) * 1000)::bigint::text || '_' || substr(md5(random()::text), 1, 4);
  v_no := public.next_stock_transfer_number(p_org_id => p_org);
  insert into public.stock_transfers
    (id, org_id, voucher_number, status, from_branch_id, to_branch_id, transfer_date, notes, return_due_days, created_by, updated_at)
  values (v_tid, p_org, v_no, 'draft', p_from, p_to, p_date, p_note, 3650, p_uid, now());
  for r in select * from jsonb_array_elements(p_lines) loop
    v_n := v_n + 1;
    insert into public.stock_transfer_items (id, transfer_id, product_id, uom_id, quantity, unit_cost)
    values ('sti_' || substr(md5(v_tid || v_n::text), 1, 14), v_tid, r->>'product_id', r->>'uom_id', (r->>'quantity')::numeric, 0);
  end loop;
  perform public.dispatch_stock_transfer(p_transfer_id => v_tid, p_user_id => p_uid);
  perform public.receive_stock_transfer(p_transfer_id => v_tid, p_user_id => p_uid);
  return v_tid;
end $$;

-- Issue samples.  p_items: [{product_id, uom_id, quantity}]
create or replace function public.sample_issue_create(
  p_org text, p_branch text, p_customer text, p_date date, p_due_days integer, p_remark text, p_items jsonb)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare me record; v_loc text; v_id text; v_no text; v_tid text; r jsonb; v_have numeric; v_name text; v_n integer := 0;
begin
  select u.id, u.name into me from public._acting_user(p_org) a join public.users u on u.id = a.id;
  if me.id is null then raise exception 'Please sign in again.'; end if;
  if coalesce(btrim(p_remark), '') = '' then raise exception 'A remark is required.'; end if;
  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'Add at least one product.';
  end if;
  if not exists (select 1 from public.customers c where c.id::text = p_customer and c.org_id::text = p_org) then
    raise exception 'Customer not found.';
  end if;
  if not exists (select 1 from public.branches b where b.id::text = p_branch and b.org_id::text = p_org) then
    raise exception 'Branch not found.';
  end if;

  -- Enough stock at the branch for every product (all lines of the same product added up).
  for r in select jsonb_build_object('product_id', x.product_id, 'q', sum(x.q)) from (
             select e->>'product_id' as product_id, (e->>'quantity')::numeric as q from jsonb_array_elements(p_items) e) x
           group by x.product_id loop
    if (r->>'q')::numeric <= 0 then raise exception 'Quantity must be more than zero.'; end if;
    select coalesce(sum(s.quantity), 0) into v_have from public.inventory_stock s
     where s.org_id::text = p_org and s.branch_id::text = p_branch and s.product_id::text = r->>'product_id';
    if v_have < (r->>'q')::numeric then
      select name into v_name from public.products where id::text = r->>'product_id';
      raise exception 'Not enough stock for %: % in hand, % needed.', coalesce(v_name, 'a product'), v_have, (r->>'q')::numeric;
    end if;
  end loop;

  v_loc := public._sample_location(p_org);
  v_no  := public._sample_next_number(p_org);
  v_id  := 'smp_' || (extract(epoch from clock_timestamp()) * 1000)::bigint::text || '_' || substr(md5(random()::text), 1, 4);
  v_tid := public._sample_move(p_org, p_branch, v_loc, coalesce(p_date, current_date),
             'Sample ' || v_no || ' — ' || btrim(p_remark), me.id::text, p_items);

  insert into public.sample_issues (id, org_id, branch_id, voucher_number, customer_id, issue_date, return_due_days,
                                    remark, status, transfer_id, created_by, created_by_name)
  values (v_id, p_org, p_branch, v_no, p_customer, coalesce(p_date, current_date), nullif(p_due_days, 0),
          btrim(p_remark), 'issued', v_tid, me.id::text, me.name);
  for r in select * from jsonb_array_elements(p_items) loop
    v_n := v_n + 1;
    insert into public.sample_issue_items (id, sample_id, org_id, product_id, uom_id, quantity)
    values (v_id || '_' || v_n::text, v_id, p_org, r->>'product_id', r->>'uom_id', (r->>'quantity')::numeric);
  end loop;
  return jsonb_build_object('id', v_id, 'voucher_number', v_no);
end $$;

-- Puts samples back into the branch. p_items: [{item_id, quantity}]. Shared by Return and Copy to SO.
create or replace function public._sample_return_core(
  p_org text, p_sample text, p_items jsonb, p_remark text, p_kind text, p_uid text, p_uname text)
returns text language plpgsql security definer set search_path to 'public' as $$
declare s public.sample_issues; it public.sample_issue_items; r jsonb; v_loc text; v_lines jsonb := '[]'::jsonb;
        v_rid text; v_tid text; v_left numeric; v_n integer := 0; v_open boolean;
begin
  select * into s from public.sample_issues where id = p_sample and org_id = p_org for update;
  if not found then raise exception 'Sample not found.'; end if;
  if s.status in ('returned', 'converted') then raise exception 'This sample is already closed.'; end if;
  v_rid := 'smr_' || (extract(epoch from clock_timestamp()) * 1000)::bigint::text || '_' || substr(md5(random()::text), 1, 4);

  for r in select * from jsonb_array_elements(p_items) loop
    select * into it from public.sample_issue_items where id = r->>'item_id' and sample_id = s.id for update;
    if not found then raise exception 'A line does not belong to this sample.'; end if;
    v_left := it.quantity - it.returned_qty;
    if (r->>'quantity')::numeric <= 0 then continue; end if;
    if (r->>'quantity')::numeric > v_left then
      raise exception 'Only % is still out for that product.', v_left;
    end if;
    v_lines := v_lines || jsonb_build_object('product_id', it.product_id, 'uom_id', it.uom_id, 'quantity', (r->>'quantity')::numeric);
  end loop;
  if jsonb_array_length(v_lines) = 0 then raise exception 'Enter a quantity to return.'; end if;

  v_loc := public._sample_location(p_org);
  v_tid := public._sample_move(p_org, v_loc, s.branch_id, current_date,
             case when p_kind = 'converted' then 'Sample ' || s.voucher_number || ' converted to a Sales Order'
                  else 'Sample ' || s.voucher_number || ' returned' end
             || coalesce(' — ' || nullif(btrim(p_remark), ''), ''), p_uid, v_lines);

  insert into public.sample_returns (id, org_id, sample_id, return_date, kind, remark, transfer_id, created_by, created_by_name)
  values (v_rid, p_org, s.id, current_date, p_kind, nullif(btrim(coalesce(p_remark, '')), ''), v_tid, p_uid, p_uname);
  for r in select * from jsonb_array_elements(p_items) loop
    if (r->>'quantity')::numeric <= 0 then continue; end if;
    v_n := v_n + 1;
    insert into public.sample_return_items (id, return_id, sample_item_id, quantity)
    values (v_rid || '_' || v_n::text, v_rid, r->>'item_id', (r->>'quantity')::numeric);
    update public.sample_issue_items set returned_qty = returned_qty + (r->>'quantity')::numeric where id = r->>'item_id';
  end loop;

  select exists (select 1 from public.sample_issue_items where sample_id = s.id and returned_qty < quantity) into v_open;
  update public.sample_issues
     set status = case when v_open then 'partly_returned'
                       when p_kind = 'converted' then 'converted' else 'returned' end
   where id = s.id;
  return v_rid;
end $$;

create or replace function public.sample_return_create(p_org text, p_sample text, p_remark text, p_items jsonb)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare me record; v_rid text;
begin
  select u.id, u.name into me from public._acting_user(p_org) a join public.users u on u.id = a.id;
  if me.id is null then raise exception 'Please sign in again.'; end if;
  v_rid := public._sample_return_core(p_org, p_sample, p_items, p_remark, 'return', me.id::text, me.name);
  return jsonb_build_object('id', v_rid);
end $$;

-- Copy to SO: what is still out goes back into the branch stock, and a draft Sales Order is made
-- for the same customer, branch and quantities (prices are filled on the order as usual).
create or replace function public.sample_copy_to_so(p_org text, p_sample text)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare me record; s public.sample_issues; v_items jsonb; v_so text; v_no text; v_n integer := 0; r jsonb;
begin
  select u.id, u.name into me from public._acting_user(p_org) a join public.users u on u.id = a.id;
  if me.id is null then raise exception 'Please sign in again.'; end if;
  select * into s from public.sample_issues where id = p_sample and org_id = p_org for update;
  if not found then raise exception 'Sample not found.'; end if;
  if s.status in ('returned', 'converted') then raise exception 'This sample is already closed.'; end if;

  select coalesce(jsonb_agg(jsonb_build_object('item_id', i.id, 'quantity', i.quantity - i.returned_qty)), '[]'::jsonb)
    into v_items from public.sample_issue_items i where i.sample_id = s.id and i.quantity - i.returned_qty > 0;
  if jsonb_array_length(v_items) = 0 then raise exception 'Nothing is left out on this sample.'; end if;

  v_no := public.next_voucher_number(p_org_id => p_org, p_branch_id => s.branch_id, p_type => 'SO', p_year => extract(year from current_date)::integer);
  v_so := 'so_' || (extract(epoch from clock_timestamp()) * 1000)::bigint::text;
  insert into public.sales_orders (id, org_id, branch_id, voucher_number, voucher_date, status, is_locked, created_by, customer_id, remarks)
  values (v_so, p_org, s.branch_id, v_no, current_date, 'draft', false, me.id::text, s.customer_id,
          'Copied from sample ' || s.voucher_number || ' — ' || s.remark);
  for r in select * from jsonb_array_elements(v_items) loop
    v_n := v_n + 1;
    insert into public.sales_order_items (id, sales_order_id, product_id, uom_id, quantity, unit_price, discount, qty_delivered)
    select 'soi_' || substr(md5(v_so || v_n::text), 1, 14), v_so, i.product_id, i.uom_id, (r->>'quantity')::numeric, 0, 0, 0
      from public.sample_issue_items i where i.id = r->>'item_id';
  end loop;

  perform public._sample_return_core(p_org, s.id, v_items, 'Converted to ' || v_no, 'converted', me.id::text, me.name);
  update public.sample_issues set so_id = v_so, so_number = v_no where id = s.id;
  return jsonb_build_object('so_id', v_so, 'so_number', v_no);
end $$;

-- Samples for the report and the customer ledger. Dates are optional; p_only_open keeps just
-- the samples that still have something out.
create or replace function public.sample_issues_list(
  p_org text, p_from date default null, p_to date default null, p_customer text default null, p_only_open boolean default false)
returns jsonb language plpgsql stable security definer set search_path to 'public' as $$
declare me record; v jsonb;
begin
  select u.id into me from public._acting_user(p_org) a join public.users u on u.id = a.id;
  if me.id is null then raise exception 'Please sign in again.'; end if;
  select coalesce(jsonb_agg(q.j order by (q.j->>'issue_date') desc, (q.j->>'voucher_number') desc), '[]'::jsonb) into v
  from (
    select jsonb_build_object(
      'id', s.id, 'voucher_number', s.voucher_number, 'issue_date', s.issue_date,
      'customer_id', s.customer_id, 'customer_name', c.shop_name, 'customer_code', c.code,
      'branch_id', s.branch_id, 'branch_name', b.name, 'remark', s.remark, 'status', s.status,
      'return_due_days', s.return_due_days,
      'due_date', case when coalesce(s.return_due_days, 0) > 0 then s.issue_date + s.return_due_days end,
      'overdue', (s.status in ('issued', 'partly_returned') and coalesce(s.return_due_days, 0) > 0
                  and s.issue_date + s.return_due_days < current_date),
      'days_overdue', case when s.status in ('issued', 'partly_returned') and coalesce(s.return_due_days, 0) > 0
                           and s.issue_date + s.return_due_days < current_date
                           then current_date - (s.issue_date + s.return_due_days) end,
      'so_id', s.so_id, 'so_number', s.so_number, 'created_by_name', s.created_by_name,
      'items', (select coalesce(jsonb_agg(jsonb_build_object(
                  'id', i.id, 'product_id', i.product_id, 'name', p.name, 'sku', p.sku, 'uom', u.abbreviation,
                  'quantity', i.quantity, 'returned_qty', i.returned_qty) order by p.name), '[]'::jsonb)
                  from public.sample_issue_items i
                  left join public.products p on p.id::text = i.product_id
                  left join public.uoms u on u.id::text = i.uom_id
                 where i.sample_id = s.id),
      'returns', (select coalesce(jsonb_agg(jsonb_build_object(
                  'id', rt.id, 'return_date', rt.return_date, 'kind', rt.kind, 'remark', rt.remark,
                  'by', rt.created_by_name,
                  'qty', (select coalesce(sum(ri.quantity), 0) from public.sample_return_items ri where ri.return_id = rt.id))
                  order by rt.created_at), '[]'::jsonb)
                  from public.sample_returns rt where rt.sample_id = s.id)
    ) as j
    from public.sample_issues s
    left join public.customers c on c.id::text = s.customer_id
    left join public.branches b on b.id::text = s.branch_id
    where s.org_id = p_org
      and (p_customer is null or s.customer_id = p_customer)
      and (p_from is null or s.issue_date >= p_from)
      and (p_to is null or s.issue_date <= p_to)
      and (not p_only_open or s.status in ('issued', 'partly_returned'))
  ) q;
  return v;
end $$;

-- Samples that should have come back by now (menu counter).
create or replace function public.sample_overdue_count(p_org text)
returns integer language plpgsql stable security definer set search_path to 'public' as $$
declare me record; n integer;
begin
  select u.id into me from public._acting_user(p_org) a join public.users u on u.id = a.id;
  if me.id is null then return 0; end if;
  select count(*)::integer into n from public.sample_issues s
   where s.org_id = p_org and s.status in ('issued', 'partly_returned')
     and coalesce(s.return_due_days, 0) > 0 and s.issue_date + s.return_due_days < current_date;
  return coalesce(n, 0);
end $$;

do $$ begin
  revoke execute on function public.sample_issue_create(text, text, text, date, integer, text, jsonb) from public, anon;
  grant  execute on function public.sample_issue_create(text, text, text, date, integer, text, jsonb) to authenticated;
  revoke execute on function public.sample_return_create(text, text, text, jsonb) from public, anon;
  grant  execute on function public.sample_return_create(text, text, text, jsonb) to authenticated;
  revoke execute on function public.sample_copy_to_so(text, text) from public, anon;
  grant  execute on function public.sample_copy_to_so(text, text) to authenticated;
  revoke execute on function public.sample_issues_list(text, date, date, text, boolean) from public, anon;
  grant  execute on function public.sample_issues_list(text, date, date, text, boolean) to authenticated;
  revoke execute on function public.sample_overdue_count(text) from public, anon;
  grant  execute on function public.sample_overdue_count(text) to authenticated;
  revoke execute on function public._sample_location(text) from public, anon, authenticated;
  revoke execute on function public._sample_next_number(text) from public, anon, authenticated;
  revoke execute on function public._sample_move(text, text, text, date, text, text, jsonb) from public, anon, authenticated;
  revoke execute on function public._sample_return_core(text, text, jsonb, text, text, text, text) from public, anon, authenticated;
end $$;

-- Check: should list the five public functions.
select proname from pg_proc
 where pronamespace = 'public'::regnamespace and proname like 'sample\_%'
 order by proname;
