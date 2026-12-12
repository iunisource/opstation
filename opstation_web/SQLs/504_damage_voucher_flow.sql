-- 504 — Damage Stock Voucher: approval (blocking) + supervision (non-blocking) + attachments.
-- Settings (Admin Settings, or the gear on the screen):
--   org.damage_approve_flow   ON: only approvers can post; everyone else "Submits for approval".
--   org.damage_approvers      extra users who may approve (admins always can).
--   org.damage_supervise_flow ON: every posted voucher needs a supervisor's check (does not block anything).
--   org.damage_supervisors    extra users who may supervise (admins always can).
-- Safe to run again.

alter table public.damage_vouchers
  add column if not exists approval_status   text,          -- null | 'pending' | 'approved'
  add column if not exists submitted_by      text,
  add column if not exists submitted_at      timestamptz,
  add column if not exists approved_by       text,
  add column if not exists approved_by_name  text,
  add column if not exists approved_at       timestamptz,
  add column if not exists rejected_reason   text,
  add column if not exists rejected_by_name  text,
  add column if not exists rejected_at       timestamptz,
  add column if not exists supervised_by      text,
  add column if not exists supervised_by_name text,
  add column if not exists supervised_at      timestamptz;

-- Vouchers posted before this: mark as supervised once, unless the flow is already on.
update public.damage_vouchers
   set supervised_at = coalesce(updated_at, created_at, now()), supervised_by_name = 'Auto (existing voucher)'
 where status = 'posted' and supervised_at is null
   and not exists (select 1 from public.app_config c
                    where c.org_id = damage_vouchers.org_id and c.key = 'org.damage_supervise_flow' and c.value = 'true');

create index if not exists idx_damage_vouchers_unsupervised on public.damage_vouchers(org_id) where status = 'posted' and supervised_at is null;
create index if not exists idx_damage_vouchers_pending      on public.damage_vouchers(org_id) where approval_status = 'pending';

-- The server enforces the blocking flow too: with approval ON a voucher cannot become 'posted'
-- unless it carries an approval stamp.
create or replace function public._damage_post_guard() returns trigger language plpgsql as $$
begin
  if new.status = 'posted' and old.status is distinct from 'posted'
     and exists (select 1 from public.app_config c where c.org_id = new.org_id and c.key = 'org.damage_approve_flow' and c.value = 'true')
     and (new.approval_status is distinct from 'approved' or new.approved_by is null) then
    raise exception 'This damage voucher needs approval before it can be posted.';
  end if;
  return new;
end $$;
drop trigger if exists trg_damage_post_guard on public.damage_vouchers;
create trigger trg_damage_post_guard before update on public.damage_vouchers
  for each row execute function public._damage_post_guard();

-- Live pendency counter.
do $$ begin
  if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'damage_vouchers') then
    alter publication supabase_realtime add table public.damage_vouchers;
  end if;
end $$;

-- Attachments live in voucher_documents with voucher_type 'DMG'. Widen the check if there is one.
do $$
declare c record; vals text[];
begin
  for c in
    select con.conname, pg_get_constraintdef(con.oid) as def
      from pg_constraint con
     where con.conrelid = 'public.voucher_documents'::regclass and con.contype = 'c'
       and pg_get_constraintdef(con.oid) ilike '%voucher_type%'
  loop
    select array_agg(distinct btrim(v, ' "')) into vals
      from regexp_matches(c.def, '''([^'']+)''', 'g') m, unnest(string_to_array(btrim(m[1], '{}'), ',')) v;
    vals := array(select distinct unnest(coalesce(vals, '{}') || array['DMG']));
    execute format('alter table public.voucher_documents drop constraint %I', c.conname);
    execute format('alter table public.voucher_documents add constraint %I check (voucher_type = any (%L::text[]))', c.conname, vals);
    raise notice 'Widened %: %', c.conname, vals;
  end loop;
end $$;

notify pgrst, 'reload schema';
