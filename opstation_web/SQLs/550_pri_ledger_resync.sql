-- 550: Purchase Return Invoice — keep the ledger in step when prices are edited
-- after an unlock.
--
-- Background: a PRI posts once (Dr Accounts Payable at the invoice value, Cr Inventory at FIFO
-- cost, the gap to Purchase Price Variance). Unlock -> edit prices -> lock again did NOT change
-- that entry, so the supplier balance stayed on the old amount.
--
-- This function rewrites ONLY the Accounts Payable line and the variance line of the PRI's
-- posted entry to the invoice's current total. The inventory line (FIFO, driven by quantity)
-- and the stock consumption are not touched. The entry must stay balanced or nothing changes.
-- The web app calls it after an issued PRI is locked again. Safe to run again.

create or replace function public.pri_sync_ledger(p_id text)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  v record; e record;
  v_credit numeric; v_fifo numeric := 0; v_diff numeric;
  v_ap text; v_apn text; v_var text; v_varn text; v_party text;
  v_dr numeric; v_cr numeric; v_old_ap numeric := 0;
begin
  select * into v from purchase_return_invoices where id = p_id;
  if not found then raise exception 'PRI % not found', p_id; end if;
  if not (public._is_org_admin(v.org_id) or public._is_super_admin()) then
    raise exception 'Only admins can re-sync a Purchase Return Invoice';
  end if;
  if coalesce(v.is_voided,false) then return format('PRI %s is voided, nothing to do', v.voucher_number); end if;
  if not coalesce(v.is_locked,false) then raise exception 'Lock PRI % first', v.voucher_number; end if;

  select * into e from journal_entries
   where org_id = v.org_id and reference_type = 'purchase_return_cogs' and reference_id = p_id and status = 'posted'
   limit 1;
  if not found then return format('PRI %s has no posted entry yet, nothing to re-sync', v.voucher_number); end if;

  v_credit := round(coalesce(v.grand_total,0), 2);

  select coalesce(sum(credit),0) into v_fifo from journal_lines
   where entry_id = e.id and description = 'Inventory returned to supplier';
  select coalesce(sum(debit),0) into v_old_ap from journal_lines
   where entry_id = e.id and description = 'Supplier credit for returned goods';

  select account_id, account_name, party_id into v_ap, v_apn, v_party from journal_lines
   where entry_id = e.id and description = 'Supplier credit for returned goods' limit 1;
  if v_ap is null then
    select id, name into v_ap, v_apn from chart_of_accounts where org_id = v.org_id and code = '2110';
    v_party := v.supplier_id;
  end if;
  select id, name into v_var, v_varn from chart_of_accounts where org_id = v.org_id and code = '5160';

  if v_old_ap = v_credit then
    return format('PRI %s ledger already matches %s', v.voucher_number, v_credit);
  end if;

  delete from journal_lines
   where entry_id = e.id and description in ('Supplier credit for returned goods', 'Purchase price variance on return');

  if v_credit <> 0 then
    insert into journal_lines(id,entry_id,org_id,branch_id,account_id,debit,credit,description,line_order,account_type,account_name,party_id)
    values ('jl_'||replace(gen_random_uuid()::text,'-',''), e.id, v.org_id, e.branch_id, v_ap, v_credit, 0,
            'Supplier credit for returned goods', 0, 'liability', v_apn, v_party);
  end if;
  v_diff := v_credit - v_fifo;
  if v_diff <> 0 then
    insert into journal_lines(id,entry_id,org_id,branch_id,account_id,debit,credit,description,line_order,account_type,account_name)
    values ('jl_'||replace(gen_random_uuid()::text,'-',''), e.id, v.org_id, e.branch_id, v_var,
            case when v_diff < 0 then -v_diff else 0 end, case when v_diff > 0 then v_diff else 0 end,
            'Purchase price variance on return', 2, 'expense', v_varn);
  end if;

  select coalesce(sum(debit),0), coalesce(sum(credit),0) into v_dr, v_cr from journal_lines where entry_id = e.id;
  if abs(v_dr - v_cr) > 0.01 then
    raise exception 'PRI % would be unbalanced (Dr % vs Cr %), nothing changed', v.voucher_number, v_dr, v_cr;
  end if;
  return format('PRI %s ledger updated: supplier credit %s -> %s, FIFO %s, variance %s', v.voucher_number, v_old_ap, v_credit, v_fifo, v_diff);
end $$;

revoke all on function public.pri_sync_ledger(text) from public, anon;
grant execute on function public.pri_sync_ledger(text) to authenticated;
notify pgrst, 'reload schema';
select 'pri_sync_ledger ready' as result;
