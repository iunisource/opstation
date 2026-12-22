-- 543: Auto daily stock count.
--
-- Admin turns it on in Stock counts > Count settings and picks the time (default
-- 11:00, Karachi) and the branches (none picked = every branch). Settings live in app_config:
--   org.count_auto_on        'true' / 'false'
--   org.count_auto_time      'HH:mm' (Karachi time, default 11:00)
--   org.count_auto_branches  comma-separated branch ids; empty = all branches
-- A job runs every 10 minutes. Once the time has passed it creates one quick count
-- per branch per day, picked exactly as a storekeeper's quick count is (same size and
-- priority rules). A branch is skipped if a quick count is still open there or it
-- already had its automatic count today, or nothing is on hand to count. The storekeepers
-- are told by the push from SQL 542 (that trigger fires on the new count).
-- Test: turn the setting on, then run   select public.auto_daily_counts(true);
-- (true = ignore the time of day and the "already today" check).

create or replace function public.auto_daily_counts(p_force boolean default false)
returns int
language plpgsql security definer set search_path to 'public' as $$
declare
  o record; b record;
  v_made int := 0;
  v_now timestamp := now() at time zone 'Asia/Karachi';
  v_cfg text; v_time time; v_csv text; v_ids text[];
  v_size int; v_extra int; v_yymm text; v_id text; v_no text; v_has boolean;
begin
  for o in
    select org_id from app_config
     where key = 'org.count_auto_on' and value = 'true' and coalesce(branch_id, '') = ''
  loop
    begin
      select value into v_cfg from app_config
       where org_id = o.org_id and key = 'org.count_auto_time' and coalesce(branch_id, '') = '' limit 1;
      begin
        v_time := coalesce(nullif(btrim(coalesce(v_cfg, '')), ''), '11:00')::time;
      exception when others then
        v_time := '11:00'::time;
      end;
      if not p_force and v_now::time < v_time then continue; end if;

      select value into v_csv from app_config
       where org_id = o.org_id and key = 'org.count_auto_branches' and coalesce(branch_id, '') = '' limit 1;
      select array_agg(btrim(x)) into v_ids from unnest(string_to_array(coalesce(v_csv, ''), ',')) x where btrim(x) <> '';

      v_size  := coalesce(nullif(public._count_cfg(o.org_id, 'org.count_quick_size', '15'), '')::int, 15);
      v_extra := coalesce(nullif(public._count_cfg(o.org_id, 'org.count_random_extra', '2'), '')::int, 2);

      for b in
        select id from branches
         where org_id = o.org_id and coalesce(is_virtual, false) = false
           and (v_ids is null or id = any (v_ids))
      loop
        -- already had its automatic count today?
        if not p_force and exists (
             select 1 from stock_counts c
              where c.org_id = o.org_id and c.branch_id = b.id and c.note = 'Auto daily count'
                and (c.created_at at time zone 'Asia/Karachi')::date = v_now::date) then
          continue;
        end if;
        -- a quick count still being counted or recounted here?
        if exists (select 1 from stock_counts c
                    where c.org_id = o.org_id and c.branch_id = b.id and c.kind = 'quick'
                      and c.status in ('counting', 'recount')) then
          continue;
        end if;
        -- anything to count? (same pool as a storekeeper's quick count)
        select exists (
          select 1 from inventory_stock s
           where s.org_id = o.org_id and s.branch_id = b.id and s.quantity <> 0
             and not exists (select 1 from stock_count_lines l join stock_counts c2 on c2.id = l.count_id
                              where c2.org_id = o.org_id and c2.branch_id = b.id and l.product_id = s.product_id
                                and c2.status in ('counting', 'recount', 'review'))
        ) into v_has;
        if not v_has then continue; end if;

        v_yymm := to_char(now() at time zone 'Asia/Karachi', 'YYMM');
        v_no := 'SC-' || v_yymm || '-' || lpad(public._bt_next(o.org_id, 'sc', v_yymm)::text, 4, '0');
        v_id := 'sc_' || replace(gen_random_uuid()::text, '-', '');
        insert into stock_counts (id, org_id, branch_id, count_no, kind, created_by, note)
        values (v_id, o.org_id, b.id, v_no, 'quick', null, 'Auto daily count');

        insert into stock_count_lines (org_id, count_id, product_id, round)
        select o.org_id, v_id, q.product_id, 1
          from (
            select s.product_id,
                   case when s.quantity < 0 then 1
                        when cs.last_diff is not null and cs.last_diff <> 0 and (cs.next_due_at is null or cs.next_due_at > now()) then 3
                        when cs.next_due_at is null or cs.next_due_at <= now() then 2
                        else 9 end as pri,
                   coalesce(cs.abc_class, 'C') as cls,
                   coalesce(cs.next_due_at, '-infinity'::timestamptz) as due
              from inventory_stock s
              left join product_count_stats cs on cs.org_id = s.org_id and cs.branch_id = s.branch_id and cs.product_id = s.product_id
             where s.org_id = o.org_id and s.branch_id = b.id and s.quantity <> 0
               and not exists (select 1 from stock_count_lines l join stock_counts c2 on c2.id = l.count_id
                                where c2.org_id = o.org_id and c2.branch_id = b.id and l.product_id = s.product_id
                                  and c2.status in ('counting', 'recount', 'review') and c2.id <> v_id)
          ) q
         where q.pri < 9
         order by q.pri, q.cls, q.due
         limit greatest(v_size - v_extra, 0);

        insert into stock_count_lines (org_id, count_id, product_id, round)
        select o.org_id, v_id, s.product_id, 1
          from inventory_stock s
         where s.org_id = o.org_id and s.branch_id = b.id and s.quantity <> 0
           and s.product_id not in (select product_id from stock_count_lines where count_id = v_id)
           and not exists (select 1 from stock_count_lines l join stock_counts c2 on c2.id = l.count_id
                            where c2.org_id = o.org_id and c2.branch_id = b.id and l.product_id = s.product_id
                              and c2.status in ('counting', 'recount', 'review') and c2.id <> v_id)
         order by random()
         limit v_extra;

        if not exists (select 1 from stock_count_lines where count_id = v_id) then
          delete from stock_counts where id = v_id;
        else
          v_made := v_made + 1;
        end if;
      end loop;
    exception when others then
      if p_force then raise; end if;
      raise warning 'auto_daily_counts failed for %: %', o.org_id, sqlerrm;
    end;
  end loop;
  return v_made;
end $$;

-- run every 10 minutes; the function itself decides by the configured time
do $do$
begin
  if exists (select 1 from cron.job where jobname = 'auto-daily-counts') then
    perform cron.unschedule('auto-daily-counts');
  end if;
  perform cron.schedule('auto-daily-counts', '*/10 * * * *', 'select public.auto_daily_counts();');
end $do$;

notify pgrst, 'reload schema';
select 'auto daily stock count installed' as result;
