-- 552: the vehicle a route was driven with.
--  • deliveries.vehicle_id / vehicle_reg: set when the route starts (free routes too): the vehicle the
--    driver is on at that moment (the scanned one is the driver's vehicle just after the scan).
--    Once set it never changes, and an older app version cannot erase it.
--  • Old routes are filled in from fleet_assignment_log (who was on which vehicle at the start time).
-- Additive only, safe to run twice. Short lock timeout so it gives up instead of waiting on a busy table
-- (if it says "lock timeout", just run it again a minute later).

set lock_timeout = '3s';

alter table public.deliveries add column if not exists vehicle_id  text;
alter table public.deliveries add column if not exists vehicle_reg text;

create or replace function public.trg_deliveries_vehicle()
returns trigger language plpgsql security definer set search_path to 'public' as $$
declare v record;
begin
  -- never changes once set (and an older app cannot blank it)
  if tg_op = 'UPDATE' and coalesce(old.vehicle_reg, '') <> '' then
    new.vehicle_id  := old.vehicle_id;
    new.vehicle_reg := old.vehicle_reg;
    return new;
  end if;
  if new.status = 'in_progress' and coalesce(new.vehicle_reg, '') = ''
     and new.driver_id is not null then
    select fv.id, fv.reg_no into v
      from fleet_vehicles fv
     where new.driver_id::text = any (coalesce(fv.driver_ids, '{}'))
       and fv.org_id = new.org_id
     order by fv.updated_at desc nulls last
     limit 1;
    if v.id is not null then
      new.vehicle_id  := v.id;
      new.vehicle_reg := v.reg_no;
    end if;
  end if;
  return new;
end $$;

drop trigger if exists zz_deliveries_vehicle on public.deliveries;
create trigger zz_deliveries_vehicle
  before insert or update on public.deliveries
  for each row execute function public.trg_deliveries_vehicle();

-- Old routes: the vehicle the driver was on when the route started (last "assigned" before the start,
-- not taken off again before it).
update public.deliveries d
   set vehicle_id = x.vehicle_id, vehicle_reg = x.reg_no
  from (
    select d2.id as delivery_id, l.vehicle_id, fv.reg_no,
           row_number() over (partition by d2.id order by l.at desc) as rn
      from public.deliveries d2
      join public.fleet_assignment_log l
        on l.driver_id = d2.driver_id::text
       and l.org_id = d2.org_id
       and l.action = 'assigned'
       and l.at <= coalesce(d2.started_at, d2.created_at)
      join public.fleet_vehicles fv on fv.id = l.vehicle_id
     where coalesce(d2.vehicle_reg, '') = ''
       and d2.driver_id is not null
       and not exists (
         select 1 from public.fleet_assignment_log r
          where r.driver_id = l.driver_id and r.vehicle_id = l.vehicle_id
            and r.action = 'removed' and r.at > l.at
            and r.at <= coalesce(d2.started_at, d2.created_at))
  ) x
 where x.delivery_id = d.id and x.rn = 1 and coalesce(d.vehicle_reg, '') = '';

reset lock_timeout;
notify pgrst, 'reload schema';
