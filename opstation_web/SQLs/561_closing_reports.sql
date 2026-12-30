-- 561 — Closing reports (end-of-day report from desk staff, sent from the attendance button).
-- Needs 342/386 (the _acting_user / _is_org_* helpers). Safe to run again.
--
-- Settings live in app_config (Admin Settings → "Closing report"):
--   org.closing_report_enabled   'true' / 'false'
--   org.closing_report_users     comma-separated user ids who must submit
--   org.closing_report_mode      'required' (Check out waits for the report) | 'optional'
--   org.closing_report_reviewers comma-separated user ids who can review (admins always can)

create table if not exists public.closing_reports (
  id           uuid primary key default gen_random_uuid(),
  org_id       text not null,
  user_id      text not null,
  user_name    text,
  report_date  date not null,
  tasks        jsonb not null default '[]'::jsonb,   -- [{task, hours, status}]
  pending      text,
  tomorrow     text,
  note         text,
  submitted_at timestamptz not null default now(),
  updated_at   timestamptz not null default now(),
  unique (org_id, user_id, report_date)
);
create index if not exists closing_reports_org_day on public.closing_reports (org_id, report_date);

-- No direct table access: everything goes through the functions below.
alter table public.closing_reports enable row level security;
revoke all on public.closing_reports from anon, authenticated;

create or replace function public._closing_cfg(p_org text, p_key text)
returns text language sql stable security definer set search_path to 'public' as $$
  select value::text from public.app_config
   where org_id::text = p_org and key = p_key and branch_id is null limit 1
$$;

-- Save (or update) my report for a day. Only today +/- 1 day is accepted; the screen only
-- lets people edit the report for the current company day.
create or replace function public.closing_report_save(
  p_org text, p_day date, p_tasks jsonb, p_pending text, p_tomorrow text, p_note text)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare me record; v_row public.closing_reports;
begin
  select u.id, u.name into me from public._acting_user(p_org) a join public.users u on u.id = a.id;
  if me.id is null then raise exception 'Please sign in again.'; end if;
  if p_day is null or abs(p_day - current_date) > 1 then raise exception 'That day can no longer be edited.'; end if;
  if jsonb_typeof(coalesce(p_tasks, '[]'::jsonb)) <> 'array' then raise exception 'Tasks must be a list.'; end if;
  if jsonb_array_length(coalesce(p_tasks, '[]'::jsonb)) = 0 and coalesce(btrim(p_note), '') = '' then
    raise exception 'Add at least one task or a note.';
  end if;
  insert into public.closing_reports (org_id, user_id, user_name, report_date, tasks, pending, tomorrow, note)
  values (p_org, me.id::text, me.name, p_day, coalesce(p_tasks, '[]'::jsonb),
          nullif(btrim(coalesce(p_pending, '')), ''), nullif(btrim(coalesce(p_tomorrow, '')), ''),
          nullif(btrim(coalesce(p_note, '')), ''))
  on conflict (org_id, user_id, report_date) do update
     set tasks = excluded.tasks, pending = excluded.pending, tomorrow = excluded.tomorrow,
         note = excluded.note, user_name = excluded.user_name, updated_at = now()
  returning * into v_row;
  return to_jsonb(v_row);
end $$;

-- My report for a day (null if none yet).
create or replace function public.closing_report_mine(p_org text, p_day date)
returns jsonb language plpgsql stable security definer set search_path to 'public' as $$
declare me record; v_row public.closing_reports;
begin
  select u.id into me from public._acting_user(p_org) a join public.users u on u.id = a.id;
  if me.id is null then return null; end if;
  select * into v_row from public.closing_reports
   where org_id = p_org and user_id = me.id::text and report_date = p_day;
  if not found then return null; end if;
  return to_jsonb(v_row);
end $$;

-- Can I review? (admins always; others if listed in the reviewers setting.)
create or replace function public.closing_report_can_review(p_org text)
returns boolean language plpgsql stable security definer set search_path to 'public' as $$
declare me record;
begin
  if public._is_org_admin(p_org) then return true; end if;
  select u.id into me from public._acting_user(p_org) a join public.users u on u.id = a.id;
  if me.id is null then return false; end if;
  return me.id::text = any (
    string_to_array(regexp_replace(coalesce(public._closing_cfg(p_org, 'org.closing_report_reviewers'), ''), '\s', '', 'g'), ','));
end $$;

-- One day for reviewers: the reports sent, and who was expected but sent nothing.
create or replace function public.closing_reports_day(p_org text, p_day date)
returns jsonb language plpgsql stable security definer set search_path to 'public' as $$
declare v_reports jsonb; v_missing jsonb; v_ids text[];
begin
  if not public.closing_report_can_review(p_org) then raise exception 'You do not have access to closing reports.'; end if;
  select coalesce(jsonb_agg(to_jsonb(r) order by r.user_name), '[]'::jsonb) into v_reports
    from public.closing_reports r where r.org_id = p_org and r.report_date = p_day;
  v_ids := string_to_array(regexp_replace(coalesce(public._closing_cfg(p_org, 'org.closing_report_users'), ''), '\s', '', 'g'), ',');
  select coalesce(jsonb_agg(jsonb_build_object('id', u.id, 'name', u.name) order by u.name), '[]'::jsonb) into v_missing
    from public.users u
   where u.org_id::text = p_org and u.id::text = any (v_ids)
     and not exists (select 1 from public.closing_reports r
                      where r.org_id = p_org and r.user_id = u.id::text and r.report_date = p_day);
  return jsonb_build_object('reports', v_reports, 'missing', v_missing);
end $$;

do $$ begin
  revoke execute on function public.closing_report_save(text, date, jsonb, text, text, text) from public, anon;
  grant  execute on function public.closing_report_save(text, date, jsonb, text, text, text) to authenticated;
  revoke execute on function public.closing_report_mine(text, date) from public, anon;
  grant  execute on function public.closing_report_mine(text, date) to authenticated;
  revoke execute on function public.closing_report_can_review(text) from public, anon;
  grant  execute on function public.closing_report_can_review(text) to authenticated;
  revoke execute on function public.closing_reports_day(text, date) from public, anon;
  grant  execute on function public.closing_reports_day(text, date) to authenticated;
  revoke execute on function public._closing_cfg(text, text) from public, anon, authenticated;
end $$;

notify pgrst, 'reload schema';
select 'closing_reports ready' as result;
