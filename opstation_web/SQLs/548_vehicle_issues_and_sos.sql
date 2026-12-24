-- 548 — Driver app: (1) vehicle issue reports, (2) SOS alerts and their contacts.
--
-- (1) fleet_issues: a driver reports what is wrong with his vehicle (category, how serious, a
--     note, a photo). The office sees it on the Fleet screen: the vehicle is marked red (cannot
--     drive) or amber (repair soon) until someone marks the issue resolved.
--     The phone calls fleet_issue_report(); it can be sent twice safely (same id).
-- (2) sos_contacts: who gets the distress message (name, phone, email, and which of SMS /
--     WhatsApp / email each one gets). Set on the web (Fleet → SOS contacts).
--     sos_alerts: one row per SOS (who, which vehicle, where, when, and how each channel went).
--     The phone calls sos_raise(); the edge function sos-notify then sends SMS / WhatsApp / email
--     and fills in the channel results.  sos_all_clear(): the driver says he is safe.
-- Deploy the function too:  supabase functions deploy sos-notify
-- Safe to run again.

-- ───────────────────────── vehicle issues ─────────────────────────
create table if not exists public.fleet_issues (
  id               text primary key,
  org_id           text not null,
  vehicle_id       text,
  vehicle_reg      text,
  driver_id        text,
  driver_name      text,
  category         text not null,                     -- brakes | tyre | engine | fluids | battery | lights | accident | body | other
  severity         text not null default 'repair_soon', -- can_drive | repair_soon | cannot_drive
  note             text,
  photo_url        text,
  lat              double precision,
  lng              double precision,
  status           text not null default 'open',      -- open | resolved
  created_at       timestamptz not null default now(),
  resolved_at      timestamptz,
  resolved_by_name text,
  resolve_note     text
);
create index if not exists fleet_issues_org_open on public.fleet_issues (org_id, status);
create index if not exists fleet_issues_vehicle on public.fleet_issues (vehicle_id, created_at desc);
alter table public.fleet_issues enable row level security;
drop policy if exists fleet_issues_read on public.fleet_issues;
create policy fleet_issues_read on public.fleet_issues for select
  using (public._is_org_member(org_id) or public._is_super_admin());
drop policy if exists fleet_issues_resolve on public.fleet_issues;
create policy fleet_issues_resolve on public.fleet_issues for update
  using (public._is_org_member(org_id)) with check (public._is_org_member(org_id));
revoke insert, delete on public.fleet_issues from anon, authenticated;
revoke update on public.fleet_issues from anon, authenticated;
grant select on public.fleet_issues to authenticated;
grant update (status, resolved_at, resolved_by_name, resolve_note) on public.fleet_issues to authenticated;

create or replace function public.fleet_issue_report(
  p_id text, p_vehicle_id text, p_vehicle_reg text, p_category text, p_severity text,
  p_note text, p_photo_url text, p_lat double precision, p_lng double precision)
returns text language plpgsql security definer set search_path to 'public' as $$
declare me record; v_id text; v_reg text;
begin
  select u.id, u.name, u.org_id into me
    from users u
   where u.account_id = public.current_account_id()
      or lower(u.email) = lower(coalesce(auth.jwt()->>'email', ''))
   limit 1;
  if me.id is null then raise exception 'Please sign in again.'; end if;
  if coalesce(btrim(p_id), '') = '' then raise exception 'Missing id'; end if;
  if p_severity not in ('can_drive', 'repair_soon', 'cannot_drive') then p_severity := 'repair_soon'; end if;

  if p_vehicle_id is not null then
    select id, reg_no into v_id, v_reg from fleet_vehicles where id = p_vehicle_id and org_id::text = me.org_id::text;
  end if;

  insert into fleet_issues (id, org_id, vehicle_id, vehicle_reg, driver_id, driver_name, category,
                            severity, note, photo_url, lat, lng)
  values (p_id, me.org_id::text, v_id, coalesce(v_reg, nullif(btrim(p_vehicle_reg), '')), me.id::text, me.name,
          coalesce(nullif(btrim(p_category), ''), 'other'), p_severity,
          nullif(btrim(coalesce(p_note, '')), ''), nullif(btrim(coalesce(p_photo_url, '')), ''), p_lat, p_lng)
  on conflict (id) do nothing;
  return p_id;
end $$;
revoke execute on function public.fleet_issue_report(text, text, text, text, text, text, text, double precision, double precision) from public, anon;
grant execute on function public.fleet_issue_report(text, text, text, text, text, text, text, double precision, double precision) to authenticated;

-- ───────────────────────── SOS ─────────────────────────
create table if not exists public.sos_contacts (
  id          text primary key default ('sosc_' || replace(gen_random_uuid()::text, '-', '')),
  org_id      text not null,
  name        text not null,
  phone       text,
  email       text,
  by_sms      boolean not null default true,
  by_whatsapp boolean not null default true,
  by_email    boolean not null default true,
  is_active   boolean not null default true,
  created_at  timestamptz not null default now()
);
create index if not exists sos_contacts_org on public.sos_contacts (org_id);
alter table public.sos_contacts enable row level security;
drop policy if exists sos_contacts_read on public.sos_contacts;
create policy sos_contacts_read on public.sos_contacts for select
  using (public._is_org_member(org_id) or public._is_super_admin());
drop policy if exists sos_contacts_write on public.sos_contacts;
create policy sos_contacts_write on public.sos_contacts for all
  using (public._is_org_admin(org_id)) with check (public._is_org_admin(org_id));
grant select, insert, update, delete on public.sos_contacts to authenticated;

create table if not exists public.sos_alerts (
  id              text primary key,
  org_id          text not null,
  user_id         text,
  user_name       text,
  vehicle_id      text,
  vehicle_reg     text,
  lat             double precision,
  lng             double precision,
  accuracy        double precision,
  is_test         boolean not null default false,
  created_at      timestamptz not null default now(),   -- when the driver held the button
  status          text not null default 'open',        -- open | acknowledged | safe
  acknowledged_by text,
  acknowledged_at timestamptz,
  safe_at         timestamptz,
  sms_status      text,                                -- sent | partial | failed | not_configured | none
  wa_status       text,
  email_status    text,
  detail          jsonb
);
create index if not exists sos_alerts_org on public.sos_alerts (org_id, created_at desc);
alter table public.sos_alerts enable row level security;
drop policy if exists sos_alerts_read on public.sos_alerts;
create policy sos_alerts_read on public.sos_alerts for select
  using (public._is_org_member(org_id) or public._is_super_admin());
drop policy if exists sos_alerts_ack on public.sos_alerts;
create policy sos_alerts_ack on public.sos_alerts for update
  using (public._is_org_member(org_id)) with check (public._is_org_member(org_id));
revoke insert, delete on public.sos_alerts from anon, authenticated;
revoke update on public.sos_alerts from anon, authenticated;
grant select on public.sos_alerts to authenticated;
grant update (status, acknowledged_by, acknowledged_at, safe_at) on public.sos_alerts to authenticated;

create or replace function public.sos_raise(
  p_id text, p_vehicle_id text, p_vehicle_reg text,
  p_lat double precision, p_lng double precision, p_acc double precision,
  p_at timestamptz, p_test boolean default false)
returns text language plpgsql security definer set search_path to 'public' as $$
declare me record; v_id text; v_reg text;
begin
  select u.id, u.name, u.org_id into me
    from users u
   where u.account_id = public.current_account_id()
      or lower(u.email) = lower(coalesce(auth.jwt()->>'email', ''))
   limit 1;
  if me.id is null then raise exception 'Please sign in again.'; end if;
  if coalesce(btrim(p_id), '') = '' then raise exception 'Missing id'; end if;
  if p_vehicle_id is not null then
    select id, reg_no into v_id, v_reg from fleet_vehicles where id = p_vehicle_id and org_id::text = me.org_id::text;
  end if;
  insert into sos_alerts (id, org_id, user_id, user_name, vehicle_id, vehicle_reg, lat, lng, accuracy, is_test, created_at)
  values (p_id, me.org_id::text, me.id::text, me.name, v_id, coalesce(v_reg, nullif(btrim(p_vehicle_reg), '')),
          p_lat, p_lng, p_acc, coalesce(p_test, false), coalesce(p_at, now()))
  on conflict (id) do nothing;
  return p_id;
end $$;
revoke execute on function public.sos_raise(text, text, text, double precision, double precision, double precision, timestamptz, boolean) from public, anon;
grant execute on function public.sos_raise(text, text, text, double precision, double precision, double precision, timestamptz, boolean) to authenticated;

create or replace function public.sos_all_clear(p_id text)
returns void language plpgsql security definer set search_path to 'public' as $$
declare me record;
begin
  select u.id into me
    from users u
   where u.account_id = public.current_account_id()
      or lower(u.email) = lower(coalesce(auth.jwt()->>'email', ''))
   limit 1;
  if me.id is null then raise exception 'Please sign in again.'; end if;
  update sos_alerts set status = 'safe', safe_at = coalesce(safe_at, now())
   where id = p_id and user_id = me.id::text;
end $$;
revoke execute on function public.sos_all_clear(text) from public, anon;
grant execute on function public.sos_all_clear(text) to authenticated;

-- The contact list, for the phone to keep a copy (so a message can be opened in SMS / WhatsApp
-- by hand when there is no signal).
create or replace function public.sos_contacts_for_me()
returns jsonb language plpgsql stable security definer set search_path to 'public' as $$
declare me record;
begin
  select u.id, u.org_id into me
    from users u
   where u.account_id = public.current_account_id()
      or lower(u.email) = lower(coalesce(auth.jwt()->>'email', ''))
   limit 1;
  if me.id is null then return '[]'::jsonb; end if;
  return coalesce((select jsonb_agg(jsonb_build_object(
            'name', c.name, 'phone', c.phone, 'email', c.email,
            'sms', c.by_sms, 'wa', c.by_whatsapp, 'mail', c.by_email) order by c.created_at)
          from sos_contacts c where c.org_id = me.org_id::text and c.is_active), '[]'::jsonb);
end $$;
revoke execute on function public.sos_contacts_for_me() from public, anon;
grant execute on function public.sos_contacts_for_me() to authenticated;

notify pgrst, 'reload schema';
select 'vehicle issues and SOS installed' as result;
