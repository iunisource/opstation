-- 573: reuse freed Sales Order numbers (SO only). DO and SI numbers are never reused.
-- A cancelled / deleted SO number is recorded in voucher_cancelled_numbers; the next new SO takes
-- the lowest freed number of the same org, branch and year before the counter moves on.
create or replace function public.next_voucher_number__impl(p_org_id text, p_branch_id text, p_type text, p_year integer)
 returns integer
 language plpgsql
 security definer
 set search_path to 'public', 'extensions'
as $function$
declare v_next integer; v_seq_id text; v_free_id text;
begin
    if p_type = 'SO' then
        select c.id, c.number into v_free_id, v_next
          from voucher_cancelled_numbers c
         where c.org_id = p_org_id
           and coalesce(c.branch_id, '') = coalesce(p_branch_id, '')
           and c.voucher_type = 'SO'
           and c.year = p_year
           -- never hand out a number that a live (not cancelled) SO already carries
           and not exists (
               select 1 from sales_orders so
                where so.org_id = c.org_id
                  and coalesce(so.status, '') <> 'cancelled'
                  and so.voucher_number ~ ('(^|-)SO-' || c.year || '-0*' || c.number || '$'))
         order by c.number
         limit 1
           for update skip locked;
        if v_free_id is not null then
            delete from voucher_cancelled_numbers where id = v_free_id;
            return v_next;
        end if;
    end if;

    v_seq_id := p_org_id || ':' || coalesce(p_branch_id, '') || ':' || p_type || ':' || p_year;
    insert into voucher_sequences (id, org_id, branch_id, voucher_type, year, last_number)
    values (v_seq_id, p_org_id, p_branch_id, p_type, p_year, 1)
    on conflict (id) do update set last_number = voucher_sequences.last_number + 1
    returning last_number into v_next;
    return v_next;
end;
$function$;
