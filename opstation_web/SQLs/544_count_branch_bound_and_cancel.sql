-- 544: stock counts are branch-bound for storekeepers, and a count can be cancelled with a reason.
--   * A storekeeper's branches = the ones assigned on the Team screen (erp_user_branches) plus the
--     single branch on the user. No branch at all = sees every branch (as before; Team shows a warning).
--   * my_count_tasks (what the phone and the web keeper view call) now only returns tasks of those branches.
--   * The "new count" push (542) only goes to storekeepers of that count's branch.
--   * cancel_count(count, reason): admins / reviewers, while the count is counting, recounting or to approve.
--     Stock is never touched. It is stored as status 'voided' with cancelled_at / cancel_reason filled.
-- Run after 542 and 543.

alter table public.stock_counts add column if not exists cancelled_at      timestamptz;
alter table public.stock_counts add column if not exists cancelled_by      text;
alter table public.stock_counts add column if not exists cancelled_by_name text;
alter table public.stock_counts add column if not exists cancel_reason     text;

-- branches of one user; NULL = not restricted (not a storekeeper, or no branch set)
create or replace function public._count_user_branches(p_user text)
returns text[] language plpgsql stable security definer set search_path to 'public' as $$
declare u record; v text[];
begin
  select id, role, branch_id into u from users where id = p_user;
  if not found or u.role is distinct from 'storekeeper' then return null; end if;
  select array_agg(distinct b) into v from (
    select e.branch_id as b from erp_user_branches e where e.user_id = u.id
    union
    select u.branch_id where u.branch_id is not null and u.branch_id <> ''
  ) x where b is not null;
  if v is null or cardinality(v) = 0 then return null; end if;
  return v;
end $$;

-- the signed-in person's own branches (same user lookup the other org checks use)
create or replace function public._count_my_branches(p_org text)
returns text[] language plpgsql stable security definer set search_path to 'public' as $$
declare v_id text;
begin
  select u.id into v_id from users u
   where u.org_id = p_org and coalesce(u.is_active, true)
     and (u.account_id = public.current_account_id()
          or lower(u.email) = lower(coalesce(auth.jwt() ->> 'email', '')))
   order by (u.role = 'storekeeper') desc limit 1;
  if v_id is null then return null; end if;
  return public._count_user_branches(v_id);
end $$;

-- my_count_tasks: keep the original under a private name, put a branch filter in front of it
do $$
declare v_sig regprocedure; v_all regprocedure;
begin
  select to_regprocedure('public.my_count_tasks_all(text)') into v_all;
  if v_all is null then
    select p.oid::regprocedure into v_sig
      from pg_proc p join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and p.proname = 'my_count_tasks' and p.pronargs = 1;
    if v_sig is null then raise exception 'my_count_tasks(text) was not found'; end if;
    execute format('alter function %s rename to my_count_tasks_all', v_sig);
    execute 'revoke all on function public.my_count_tasks_all(text) from public, anon, authenticated';
  end if;
end $$;

create or replace function public.my_count_tasks(p_org text)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare v_br text[]; v_out jsonb;
begin
  v_br := public._count_my_branches(p_org);
  select coalesce(jsonb_agg(to_jsonb(t)), '[]'::jsonb) into v_out
    from public.my_count_tasks_all(p_org) t
   where v_br is null
      or exists (select 1 from stock_counts c
                  where c.id::text = t.count_id::text and c.branch_id = any (v_br));
  return v_out;
end $$;
grant execute on function public.my_count_tasks(text) to authenticated;

-- new-count push: only the storekeepers of that count's branch (or with no branch set)
create or replace function public.trg_stock_count_opened_push()
returns trigger language plpgsql security definer set search_path to 'public' as $$
declare u record; v_br text[];
begin
  begin
    if NEW.status is distinct from 'counting' then return NEW; end if;
    if TG_OP = 'UPDATE' and OLD.status is not distinct from NEW.status then return NEW; end if;
    for u in
      select id from users
       where org_id = NEW.org_id and role = 'storekeeper' and coalesce(is_active, true)
         and id is distinct from NEW.created_by
    loop
      v_br := public._count_user_branches(u.id);
      if v_br is null or NEW.branch_id = any (v_br) then
        perform _count_push_once(NEW.org_id, NEW.id, u.id, 'count',
          'New stock count',
          'Stock count ' || coalesce(NEW.count_no, '') || ' is ready. You have been assigned to count.');
      end if;
    end loop;
  exception when others then
    null;
  end;
  return NEW;
end $$;

-- cancel a count that has not been posted
create or replace function public.cancel_count(p_count text, p_reason text)
returns void language plpgsql security definer set search_path to 'public' as $$
declare c record; me record; v_ok boolean := false;
begin
  if coalesce(btrim(p_reason), '') = '' then raise exception 'A reason is required'; end if;
  select * into c from stock_counts where id::text = p_count;
  if not found then raise exception 'Count not found'; end if;
  if c.status not in ('counting', 'recount', 'review') then
    raise exception 'Only a count that is not posted yet can be cancelled (this one is %)', c.status;
  end if;
  select u.id, u.name, u.role into me from users u
   where u.org_id = c.org_id and coalesce(u.is_active, true)
     and (u.account_id = public.current_account_id()
          or lower(u.email) = lower(coalesce(auth.jwt() ->> 'email', '')))
   limit 1;
  v_ok := public._is_super_admin() or (me.role in ('admin', 'masterAdmin'));
  if not v_ok then
    begin v_ok := coalesce(public._can_review_counts(c.org_id), false);
    exception when others then v_ok := false; end;
  end if;
  if not v_ok then raise exception 'Not allowed'; end if;
  update stock_counts
     set status = 'voided', cancelled_at = now(), cancelled_by = me.id,
         cancelled_by_name = me.name, cancel_reason = btrim(p_reason)
   where id = c.id;
end $$;
grant execute on function public.cancel_count(text, text) to authenticated;

select 'count branch binding and cancel installed' as result;
