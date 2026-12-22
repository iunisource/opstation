-- 540: Balance alert override trail.
-- Every "Proceed anyway" at the Credit / Aging alert when creating a Delivery
-- Order is saved here (one row per alert type): who, when, why and the figures
-- at that moment. Anyone who can open the report can tick rows as cleared.

create table if not exists public.balance_alert_overrides (
  id uuid primary key default gen_random_uuid(),
  org_id text not null,
  branch_id text,
  delivery_order_id text,
  do_number text,
  customer_id text,
  customer_name text,
  issue_type text not null check (issue_type in ('credit_limit','aging')),
  credit_limit numeric,
  outstanding numeric,
  over_by numeric,
  aged_amount numeric,
  aged_invoice_count int,
  aged_days int,
  reason_code text not null,
  reason_note text,
  overridden_by uuid default auth.uid(),
  overridden_by_name text,
  overridden_at timestamptz not null default now(),
  cleared boolean not null default false,
  cleared_by uuid,
  cleared_by_name text,
  cleared_at timestamptz
);

create index if not exists balance_alert_overrides_org_when_idx
  on public.balance_alert_overrides (org_id, overridden_at desc);
create index if not exists balance_alert_overrides_org_user_idx
  on public.balance_alert_overrides (org_id, overridden_by);
create index if not exists balance_alert_overrides_org_cleared_idx
  on public.balance_alert_overrides (org_id, cleared);
create index if not exists balance_alert_overrides_do_idx
  on public.balance_alert_overrides (delivery_order_id);

alter table public.balance_alert_overrides enable row level security;

drop policy if exists balance_alert_overrides_select on public.balance_alert_overrides;
create policy balance_alert_overrides_select on public.balance_alert_overrides
  for select to authenticated
  using (public._is_org_member(org_id) or public._is_super_admin());

drop policy if exists balance_alert_overrides_insert on public.balance_alert_overrides;
create policy balance_alert_overrides_insert on public.balance_alert_overrides
  for insert to authenticated
  with check ((public._is_org_member(org_id) or public._is_super_admin())
              and overridden_by = auth.uid());

-- No update or delete policy: rows change only through the function below.

-- Once saved, nothing but the "cleared" fields may change (tamper-proof trail).
create or replace function public.trg_balance_alert_overrides_guard()
returns trigger language plpgsql as $$
begin
  if new.org_id is distinct from old.org_id
     or new.branch_id is distinct from old.branch_id
     or new.delivery_order_id is distinct from old.delivery_order_id
     or new.do_number is distinct from old.do_number
     or new.customer_id is distinct from old.customer_id
     or new.customer_name is distinct from old.customer_name
     or new.issue_type is distinct from old.issue_type
     or new.credit_limit is distinct from old.credit_limit
     or new.outstanding is distinct from old.outstanding
     or new.over_by is distinct from old.over_by
     or new.aged_amount is distinct from old.aged_amount
     or new.aged_invoice_count is distinct from old.aged_invoice_count
     or new.aged_days is distinct from old.aged_days
     or new.reason_code is distinct from old.reason_code
     or new.reason_note is distinct from old.reason_note
     or new.overridden_by is distinct from old.overridden_by
     or new.overridden_by_name is distinct from old.overridden_by_name
     or new.overridden_at is distinct from old.overridden_at then
    raise exception 'Override records cannot be edited';
  end if;
  return new;
end $$;

drop trigger if exists balance_alert_overrides_guard on public.balance_alert_overrides;
create trigger balance_alert_overrides_guard
  before update on public.balance_alert_overrides
  for each row execute function public.trg_balance_alert_overrides_guard();

-- Tick / untick rows as cleared. Anyone in the org can do this.
create or replace function public.clear_balance_alert_overrides(
  p_org_id text,
  p_ids uuid[],
  p_cleared boolean,
  p_user_name text default null
) returns int
language plpgsql security definer set search_path = public as $$
declare v_n int;
begin
  if not (public._is_org_member(p_org_id) or public._is_super_admin()) then
    raise exception 'Not allowed';
  end if;
  update public.balance_alert_overrides
     set cleared = p_cleared,
         cleared_by = case when p_cleared then auth.uid() else null end,
         cleared_by_name = case when p_cleared then p_user_name else null end,
         cleared_at = case when p_cleared then now() else null end
   where org_id = p_org_id and id = any(p_ids);
  get diagnostics v_n = row_count;
  return v_n;
end $$;

grant execute on function public.clear_balance_alert_overrides(text, uuid[], boolean, text) to authenticated;
