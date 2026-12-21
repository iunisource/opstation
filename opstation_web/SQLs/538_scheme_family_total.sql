-- 538: "Count the whole spec family together" for Buy X get Y free schemes.
-- Run once. Schemes without the tick behave exactly as before.
alter table public.schemes add column if not exists foc_family_total boolean not null default false;

CREATE OR REPLACE FUNCTION public.scheme_suggest__impl(p_org text, p_branch text, p_customer text, p_lines jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_enabled text;
  v_today   date := current_date;
  v_result  jsonb := '[]'::jsonb;
  s         record;
  v_line    jsonb;
  v_pid     text;
  v_qty     numeric;
  v_price   numeric;
  v_free_items jsonb;
  v_disc_items jsonb;
  v_promo_items jsonb;
  v_free_total numeric;
  v_disc_total numeric;
  v_units   numeric;
  v_thisfree numeric;
  v_slab    record;
  v_ld      numeric;
  v_pct     numeric;
  v_cfg     jsonb;
  v_subtotal numeric;
  v_promo   numeric;
  v_combo_ok boolean;
  v_fam     record;
begin
  select value into v_enabled from app_config where org_id = p_org and key = 'org.schemes_enabled';
  if coalesce(v_enabled,'') <> 'true' then return '[]'::jsonb; end if;
  if p_lines is null or jsonb_typeof(p_lines) <> 'array' then return '[]'::jsonb; end if;

  for s in
    select * from schemes
    where org_id = p_org and is_active
      and (valid_from is null or valid_from <= v_today)
      and (valid_to   is null or valid_to   >= v_today)
      and (all_branches  or exists (select 1 from scheme_branches  b where b.scheme_id = schemes.id and b.branch_id  = p_branch))
      and (all_customers or p_customer is null
                          or exists (select 1 from scheme_customers c where c.scheme_id = schemes.id and c.customer_id = p_customer))
    order by priority asc, name asc
  loop
    if not s.all_customers and p_customer is null then continue; end if;

    v_cfg := jsonb_build_object(
      'block_aging_days',  s.block_aging_days,
      'block_over_limit',  s.block_over_limit,
      'overridable',       s.overridable,
      'override_user_ids', coalesce(s.override_user_ids, '')
    );

    if s.scheme_type = 'foc' then
      v_free_items := '[]'::jsonb;
      v_free_total := 0;
      -- "Count the whole spec family together": quantities of products that sit in the
      -- same spec grid family add up; the free pieces are booked on the product with the
      -- most pieces (the shop can re-pick them in the app).
      if coalesce(s.foc_family_total, false) and coalesce(s.foc_buy_qty,0) > 0 then
        for v_fam in
          select pr.spec_family_id as fam, sum(q.qty) as qty,
                 (array_agg(q.pid order by q.qty desc, q.pid))[1] as rep
            from (select l->>'product_id' as pid, coalesce((l->>'qty')::numeric, 0) as qty
                    from jsonb_array_elements(p_lines) l) q
            join products pr on pr.id = q.pid and pr.org_id = p_org
           where pr.spec_family_id is not null
             and (s.all_products or exists (select 1 from scheme_products p where p.scheme_id = s.id and p.product_id = q.pid))
           group by pr.spec_family_id
        loop
          if v_fam.qty >= s.foc_buy_qty then
            if s.foc_repeat then v_units := floor(v_fam.qty / s.foc_buy_qty); else v_units := 1; end if;
            v_thisfree := v_units * coalesce(s.foc_free_qty,0);
            if s.foc_max_free_qty is not null then v_thisfree := least(v_thisfree, s.foc_max_free_qty); end if;
            if v_thisfree > 0 then
              v_free_items := v_free_items || jsonb_build_object(
                'buy_product_id', v_fam.rep, 'free_product_id', coalesce(s.foc_free_product_id, v_fam.rep), 'free_qty', v_thisfree);
              v_free_total := v_free_total + v_thisfree;
            end if;
          end if;
        end loop;
      end if;
      for v_line in select value from jsonb_array_elements(p_lines) loop
        v_pid := v_line->>'product_id';
        v_qty := coalesce((v_line->>'qty')::numeric, 0);
        -- Products already counted with their family above are skipped here.
        if coalesce(s.foc_family_total, false)
           and exists (select 1 from products pr where pr.id = v_pid and pr.org_id = p_org and pr.spec_family_id is not null) then
          continue;
        end if;
        if (s.all_products or exists (select 1 from scheme_products p where p.scheme_id = s.id and p.product_id = v_pid))
           and coalesce(s.foc_buy_qty,0) > 0 and v_qty >= s.foc_buy_qty then
          if s.foc_repeat then v_units := floor(v_qty / s.foc_buy_qty); else v_units := 1; end if;
          v_thisfree := v_units * coalesce(s.foc_free_qty,0);
          if s.foc_max_free_qty is not null then v_thisfree := least(v_thisfree, s.foc_max_free_qty); end if;
          if v_thisfree > 0 then
            v_free_items := v_free_items || jsonb_build_object(
              'buy_product_id', v_pid, 'free_product_id', coalesce(s.foc_free_product_id, v_pid), 'free_qty', v_thisfree);
            v_free_total := v_free_total + v_thisfree;
          end if;
        end if;
      end loop;
      if v_free_total > 0 then
        v_result := v_result || jsonb_build_array(jsonb_build_object(
          'scheme_id', s.id, 'name', s.name, 'type', 'foc', 'priority', s.priority, 'description', s.description,
          'free_items', v_free_items, 'free_total', v_free_total) || v_cfg);
      end if;

    elsif s.scheme_type = 'qty_slab' then
      v_disc_items := '[]'::jsonb; v_disc_total := 0;
      for v_line in select value from jsonb_array_elements(p_lines) loop
        v_pid := v_line->>'product_id';
        v_qty := coalesce((v_line->>'qty')::numeric, 0);
        v_price := coalesce((v_line->>'unit_price')::numeric, 0);
        if s.all_products or exists (select 1 from scheme_products p where p.scheme_id = s.id and p.product_id = v_pid) then
          select * into v_slab from scheme_slabs sl
            where sl.scheme_id = s.id and v_qty >= sl.min_qty and (sl.max_qty is null or v_qty <= sl.max_qty)
            order by sl.min_qty desc limit 1;
          if found then
            if v_slab.discount_type = 'percent' then
              v_pct := v_slab.discount_value; v_ld := v_qty * v_price * v_slab.discount_value / 100.0;
            else
              v_ld := v_qty * v_slab.discount_value;
              v_pct := case when v_price > 0 then least(v_slab.discount_value / v_price * 100.0, 100) else 0 end;
            end if;
            if v_pct > 0 then
              v_disc_items := v_disc_items || jsonb_build_object(
                'product_id', v_pid, 'discount_type', v_slab.discount_type, 'discount_value', v_slab.discount_value,
                'discount_percent', round(v_pct,4), 'line_discount', round(coalesce(v_ld,0),4));
              v_disc_total := v_disc_total + coalesce(v_ld,0);
            end if;
          end if;
        end if;
      end loop;
      if jsonb_array_length(v_disc_items) > 0 then
        v_result := v_result || jsonb_build_array(jsonb_build_object(
          'scheme_id', s.id, 'name', s.name, 'type', 'qty_slab', 'priority', s.priority, 'description', s.description,
          'discount_items', v_disc_items, 'discount_total', round(v_disc_total,4)) || v_cfg);
      end if;

    elsif s.scheme_type = 'combo' then
      -- Fires only if the scheme has combo items and every one is present at >= its min qty.
      v_combo_ok := (select count(*) from scheme_combo_items ci where ci.scheme_id = s.id) > 0
        and not exists (
          select 1 from scheme_combo_items ci
          where ci.scheme_id = s.id
            and coalesce((select sum((l->>'qty')::numeric) from jsonb_array_elements(p_lines) l
                          where l->>'product_id' = ci.product_id), 0) < ci.min_qty
        );
      if v_combo_ok then
        v_free_items := '[]'::jsonb;
        if s.foc_free_product_id is not null and coalesce(s.foc_free_qty,0) > 0 then
          v_free_items := jsonb_build_array(jsonb_build_object(
            'free_product_id', s.foc_free_product_id, 'free_qty', s.foc_free_qty));
        end if;
        v_result := v_result || jsonb_build_array(jsonb_build_object(
          'scheme_id', s.id, 'name', s.name, 'type', 'combo', 'priority', s.priority, 'description', s.description,
          'free_items', v_free_items, 'free_text', coalesce(s.free_text_reward,''),
          'free_total', coalesce(s.foc_free_qty,0)) || v_cfg);
      end if;

    elsif s.scheme_type = 'invoice_discount' then
      select coalesce(sum(coalesce((l->>'qty')::numeric,0) * coalesce((l->>'unit_price')::numeric,0)), 0)
        into v_subtotal from jsonb_array_elements(p_lines) l;
      if v_subtotal > 0 and v_subtotal >= coalesce(s.invoice_min_value,0) and coalesce(s.invoice_discount_value,0) > 0 then
        if s.invoice_discount_type = 'percent' then
          v_pct := s.invoice_discount_value; v_ld := v_subtotal * v_pct / 100.0;
        else
          v_ld := least(s.invoice_discount_value, v_subtotal);
          v_pct := case when v_subtotal > 0 then v_ld / v_subtotal * 100.0 else 0 end;
        end if;
        if v_ld > 0 then
          v_result := v_result || jsonb_build_array(jsonb_build_object(
            'scheme_id', s.id, 'name', s.name, 'type', 'invoice_discount', 'priority', s.priority, 'description', s.description,
            'invoice_percent', round(v_pct,4), 'discount_total', round(v_ld,4), 'subtotal', round(v_subtotal,2)) || v_cfg);
        end if;
      end if;

    elsif s.scheme_type = 'promo_price' then
      v_promo_items := '[]'::jsonb;
      for v_line in select value from jsonb_array_elements(p_lines) loop
        v_pid := v_line->>'product_id';
        v_price := coalesce((v_line->>'unit_price')::numeric, 0);
        select promo_price into v_promo from scheme_promo_prices where scheme_id = s.id and product_id = v_pid;
        if found and v_promo is not null and (v_price <= 0 or v_promo < v_price) then
          v_promo_items := v_promo_items || jsonb_build_object(
            'product_id', v_pid, 'promo_price', v_promo, 'current_price', v_price);
        end if;
      end loop;
      if jsonb_array_length(v_promo_items) > 0 then
        v_result := v_result || jsonb_build_array(jsonb_build_object(
          'scheme_id', s.id, 'name', s.name, 'type', 'promo_price', 'priority', s.priority, 'description', s.description,
          'promo_items', v_promo_items) || v_cfg);
      end if;
    end if;
  end loop;

  return v_result;
end;
$function$;
