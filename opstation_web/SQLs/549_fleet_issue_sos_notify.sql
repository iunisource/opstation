-- 549 — Tell the office at once when a driver reports a vehicle issue or raises an SOS.
-- A new fleet_issues / sos_alerts row now creates a notification (the bell in the top bar) and a push
-- for the company's admins, master admins and dispatch managers.  Needs SQL 548.
-- Safe to run again.

create or replace function public._fleet_safety_notify() returns trigger
language plpgsql security definer set search_path to 'public' as $$
declare v_ids text[]; v_title text; v_body text; v_link text; v_notif text; v_who text;
begin
  select array_agg(u.id::text) into v_ids from users u
   where u.org_id::text = new.org_id and coalesce(u.is_active, true)
     and u.role in ('admin', 'masterAdmin', 'superAdmin', 'dispatchManager');
  if v_ids is null then return new; end if;

  if tg_table_name = 'sos_alerts' then
    v_who := coalesce(new.user_name, 'A driver') || case when coalesce(new.vehicle_reg, '') <> '' then ' (' || new.vehicle_reg || ')' else '' end;
    v_title := case when new.is_test then 'TEST - SOS from ' else 'SOS from ' end || coalesce(new.user_name, 'a driver');
    v_body := v_who || ' needs help.' || case when new.lat is not null then ' Open Fleet to see the location.' else ' Location not available.' end;
    v_link := '/fleet';
  else
    v_who := coalesce(new.vehicle_reg, 'a vehicle');
    v_title := case new.severity when 'cannot_drive' then 'Cannot drive: ' when 'repair_soon' then 'Repair soon: ' else 'Vehicle issue: ' end || v_who;
    v_body := coalesce(new.driver_name, 'Driver') || ' reported ' || new.category ||
              case when coalesce(new.note, '') <> '' then ' - ' || new.note else '' end;
    v_link := '/fleet' || case when new.vehicle_id is not null then '?v=' || new.vehicle_id else '' end;
  end if;

  begin
    perform public.push_send(new.org_id, v_ids, v_title, v_body, v_link);
  exception when others then null;
  end;
  begin
    insert into notifications (org_id, title, body, audience, audience_roles, link_url, created_by, origin)
    values (new.org_id, v_title, v_body, 'roles', '{}'::text[], v_link, v_ids[1], 'system')
    returning id::text into v_notif;
    insert into notification_recipients (notification_id, recipient_user_id)
      select v_notif, unnest(v_ids);
  exception when others then null;
  end;
  return new;
end $$;
revoke all on function public._fleet_safety_notify() from public, anon, authenticated;

drop trigger if exists fleet_issues_notify on public.fleet_issues;
create trigger fleet_issues_notify after insert on public.fleet_issues
  for each row execute function public._fleet_safety_notify();
drop trigger if exists sos_alerts_notify on public.sos_alerts;
create trigger sos_alerts_notify after insert on public.sos_alerts
  for each row execute function public._fleet_safety_notify();

select 'fleet issue / SOS notifications installed' as result;

-- The office can close an SOS alert (sets status 'safe' and the time) from the Fleet screen.
grant update (status, acknowledged_by, acknowledged_at, safe_at) on public.sos_alerts to authenticated;
