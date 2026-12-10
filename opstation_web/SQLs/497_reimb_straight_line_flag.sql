-- 497: remember which days of a claim were measured in a STRAIGHT LINE because the road
-- distance (Google) was unavailable when the sheet was generated. The Combined Trip Summary
-- sends a 'straight' flag per trip; the claim keeps it on its lines, and Reimbursement
-- Approvals shows a warning so the sheet can be generated again. Same function as 495 plus the
-- flag. Safe to run again. Undo: rerun 495_reimb_admin_not_counted.sql (the column stays, unused).

alter table public.reimb_lines add column if not exists straight boolean not null default false;

create or replace function public.reimb_submit(p_org text, p_type text, p_key text, p_claimant text,
                                               p_lines jsonb, p_record boolean default true)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare
  v_lines jsonb := coalesce(p_lines, '[]'::jsonb);
  v_new jsonb;      -- lines not locked by an approved / paid claim
  v_id text; v_from date; v_to date; v_km numeric; v_n int; v_seq int;
  v_rate numeric; v_paid jsonb; v_gen jsonb; v_excl jsonb; v_first timestamptz; v_count int;
  v_name text; v_by text; v_nv jsonb; v_admin boolean := false; last reimb_claims%rowtype; c reimb_claims%rowtype;
begin
  if not (public._is_org_member(p_org) or public._is_super_admin()) then return null; end if;
  if jsonb_typeof(v_lines) <> 'array' then v_lines := '[]'::jsonb; end if;
  v_rate := public._reimb_rate(p_org);
  -- An admin's copy is a look, not an issue: it never counts as a (re)generation.
  v_admin := coalesce(public._is_org_admin(p_org), false) or coalesce(public._is_super_admin(), false);

  -- Latest claim made from this summary (original key or a "#n" one).
  select * into last from reimb_claims
   where org_id = p_org and doc_type = p_type and (doc_key = p_key or doc_key like p_key || '#%')
   order by created_at desc limit 1;

  -- Locked trips: on an approved / paid claim. (A pending claim of THIS sheet
  -- doesn't lock its own trips.)
  select coalesce(jsonb_agg(l), '[]'::jsonb) into v_new
    from jsonb_array_elements(v_lines) l
   where coalesce(l->>'trip', '') <> ''
     and public._reimb_lock_of(p_org, l->>'trip') is null
     and not public._reimb_abandoned(l->>'trip');

  -- Every real generation is logged per trip, whether or not approvals are on.
  if p_record and not v_admin and jsonb_array_length(v_lines) > 0 then
    select a.name into v_by from public._acting_user(p_org) a;
    insert into reimb_generations (org_id, doc_type, doc_key, claimant_id, trip_id, day, by_name)
    select p_org, p_type, p_key, p_claimant, l->>'trip', (l->>'day')::date, v_by
      from (select distinct on (l->>'trip') l from jsonb_array_elements(v_lines) l where coalesce(l->>'trip', '') <> '') d(l)
    on conflict (org_id, doc_type, doc_key, trip_id) do update
       set gen_count = reimb_generations.gen_count + 1, last_at = now(), by_name = excluded.by_name;
  end if;

  if p_record and p_claimant is not null and public._cfg_true(p_org, 'org.reimb_approvals')
     and jsonb_array_length(v_new) > 0 then
    select min((l->>'day')::date), max((l->>'day')::date), round(sum(coalesce((l->>'km')::numeric, 0)), 2), count(*)
      into v_from, v_to, v_km, v_n
      from jsonb_array_elements(v_new) l;

    if last.id is not null and last.status = 'pending' then
      -- Same sheet, still pending: refresh its trips (some may have been
      -- approved on another claim since) and count the generation.
      v_id := last.id;
      delete from reimb_lines where claim_id = v_id;
      -- A day the approver adjusted keeps its adjusted km (SQL 478).
      insert into reimb_lines (claim_id, org_id, trip_id, day, km, straight)
      select v_id, p_org, l->>'trip', (l->>'day')::date,
             coalesce((select a.adjusted_km from reimb_adjustments a where a.claim_id = v_id and a.trip_id = l->>'trip'),
                      round(coalesce((l->>'km')::numeric, 0), 2)),
             coalesce((l->>'straight')::boolean, false)
        from jsonb_array_elements(v_new) l
      on conflict do nothing;
      select coalesce(sum(km), 0) into v_km from reimb_lines where claim_id = v_id;
      update reimb_claims
         set generated_count = generated_count + (case when v_admin then 0 else 1 end),
             last_generated_at = case when v_admin then last_generated_at else now() end,
             date_from = v_from, date_to = v_to, km = v_km, trips = v_n
       where id = v_id;
    else
      select name into v_name from users where id = p_claimant;
      select a.name into v_by from public._acting_user(p_org) a;
      select count(*) + 1 into v_seq from reimb_claims
       where org_id = p_org and doc_type = p_type and (doc_key = p_key or doc_key like p_key || '#%');

      insert into reimb_claims (org_id, claimant_id, claimant_name, doc_type, doc_key, date_from, date_to, km, trips,
                                generated_by_name, repeat_of)
      values (p_org, p_claimant, v_name, p_type, case when last.id is null then p_key else p_key || '#' || v_seq end,
              v_from, v_to, v_km, v_n, coalesce(v_by, v_name), last.id)
      returning id into v_id;

      insert into reimb_lines (claim_id, org_id, trip_id, day, km, straight)
      select v_id, p_org, l->>'trip', (l->>'day')::date, round(coalesce((l->>'km')::numeric, 0), 2),
             coalesce((l->>'straight')::boolean, false)
        from jsonb_array_elements(v_new) l
      on conflict do nothing;

      begin
        perform public.notify_event(p_org, 'reimb_submitted', null, p_claimant,
          'Trip summary to approve — ' || coalesce(v_name, ''),
          case when v_from = v_to then to_char(v_from, 'DD Mon') else to_char(v_from, 'DD Mon') || ' – ' || to_char(v_to, 'DD Mon') end
            || ' · ' || v_km || ' km',
          '/reimbursements?c=' || v_id);
      exception when others then null;
      end;
    end if;
  end if;

  -- Why each locked trip is excluded: the claim that locks it.
  select coalesce(jsonb_agg(jsonb_build_object(
           'trip', x.trip, 'day', x.day, 'km', x.km, 'claim', c2.id, 'type', c2.doc_type,
           'from', c2.date_from, 'to', c2.date_to, 'status', c2.status,
           'by', c2.decided_by_name, 'at', c2.decided_at, 'amount', coalesce(c2.paid_amount, c2.amount),
           'paid_on', c2.paid_on, 'advice', c2.advice_number) order by x.day), '[]'::jsonb)
    into v_excl
    from (select l->>'trip' as trip, (l->>'day')::date as day, coalesce((l->>'km')::numeric, 0) as km,
                 public._reimb_lock_of(p_org, l->>'trip') as lock
            from jsonb_array_elements(v_lines) l where coalesce(l->>'trip', '') <> '') x
    join reimb_claims c2 on c2.id = x.lock;

  -- Trips with no visits on the server yet (ended, nothing synced) are left out of
  -- the claim: report them so the app / web can say so and mark them on the PDF.
  select coalesce(jsonb_agg(jsonb_build_object('trip', l->>'trip', 'day', l->>'day',
           'km', coalesce((l->>'km')::numeric, 0), 'type', 'no_visits', 'status', 'no_visits')), '[]'::jsonb)
    into v_nv
    from jsonb_array_elements(v_lines) l
   where coalesce(l->>'trip', '') <> ''
     and public._reimb_lock_of(p_org, l->>'trip') is null
     and public._reimb_abandoned(l->>'trip');
  v_excl := coalesce(v_excl, '[]'::jsonb) || v_nv;

  -- Older clients read "paid".
  select coalesce(jsonb_agg(jsonb_build_object('trip', l.trip, 'day', l.day, 'paid_on', p.paid_on,
                                               'ref', c2.paid_ref, 'claim', p.claim_id) order by l.day), '[]'::jsonb)
    into v_paid
    from (select distinct l->>'trip' as trip, (l->>'day')::date as day from jsonb_array_elements(v_lines) l) l
    join reimb_trip_paid p on p.org_id = p_org and p.trip_id = l.trip
    left join reimb_claims c2 on c2.id = p.claim_id;

  -- Generated on other sheets but NOT locked (locked ones are in "excluded").
  select coalesce(jsonb_agg(x order by x->>'day'), '[]'::jsonb) into v_gen
    from (
      select distinct on (s.trip, s.base) jsonb_build_object(
               'trip', s.trip, 'day', s.day, 'claim', s.base, 'type', s.typ, 'at', s.at,
               'from', (select min(g2.day) from reimb_generations g2 where g2.org_id = p_org and g2.doc_type = s.typ and g2.doc_key = s.base),
               'to',   (select max(g2.day) from reimb_generations g2 where g2.org_id = p_org and g2.doc_type = s.typ and g2.doc_key = s.base),
               'status', (select c3.status from reimb_claims c3 where c3.org_id = p_org and c3.doc_type = s.typ
                            and (c3.doc_key = s.base or c3.doc_key like s.base || '#%') order by c3.created_at desc limit 1)) as x
        from (
          select g.trip_id as trip, g.day, g.doc_key as base, g.doc_type as typ, g.first_at as at
            from reimb_generations g
            join (select distinct l->>'trip' as trip from jsonb_array_elements(v_lines) l) t on t.trip = g.trip_id
           where g.org_id = p_org
          union all
          select l2.trip_id, l2.day, regexp_replace(c2.doc_key, '#[0-9]+$', ''), c2.doc_type, c2.first_generated_at
            from reimb_lines l2
            join (select distinct l->>'trip' as trip from jsonb_array_elements(v_lines) l) t on t.trip = l2.trip_id
            join reimb_claims c2 on c2.id = l2.claim_id
           where l2.org_id = p_org and c2.status <> 'rejected'
        ) s
       where not (s.typ = p_type and s.base = p_key)
         and not (p_type = 'combined_summary' and s.typ = 'combined_summary'
                  and s.base like '%|' || split_part(p_key, '|', 2) || '|' || split_part(p_key, '|', 3))
         and public._reimb_lock_of(p_org, s.trip) is null
       order by s.trip, s.base, s.at
    ) q
   where coalesce(x->>'status', '') <> 'rejected';

  select min(first_at), coalesce(max(gen_count), 0) into v_first, v_count
    from reimb_generations where org_id = p_org and doc_type = p_type and doc_key = p_key;
  if v_first is null then
    select min(first_generated_at), coalesce(sum(generated_count), 0) into v_first, v_count
      from reimb_claims where org_id = p_org and doc_type = p_type and (doc_key = p_key or doc_key like p_key || '#%');
  end if;

  if v_id is not null then
    select * into c from reimb_claims where id = v_id;
  else
    c := last;
  end if;

  return jsonb_build_object('rate', v_rate, 'paid', v_paid, 'claim', c.id, 'status', c.status,
                            'paid_amount', c.paid_amount, 'paid_on', c.paid_on, 'paid_ref', c.paid_ref,
                            'paid_method', c.paid_method, 'approved_by', c.decided_by_name,
                            'generated', v_gen, 'sheet_first_at', v_first, 'sheet_count', v_count,
                            'excluded', v_excl);
end $$;
grant execute on function public.reimb_submit(text, text, text, text, jsonb, boolean) to authenticated;
