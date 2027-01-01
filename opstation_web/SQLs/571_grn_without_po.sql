-- 571: Receive goods without a purchase order (GRN without PO), per branch.
-- The GRN may now have no PO, and can carry the supplier's challan number.
-- Nothing changes for branches that keep receiving against POs.

alter table public.purchase_grns alter column po_id drop not null;
alter table public.purchase_grns add column if not exists challan_no text;

-- The invoice raised from a GRN copies its po_id, so it must accept no PO too.
do $$
begin
  if exists (select 1 from information_schema.columns
              where table_schema = 'public' and table_name = 'purchase_invoices'
                and column_name = 'po_id' and is_nullable = 'NO') then
    alter table public.purchase_invoices alter column po_id drop not null;
  end if;
end $$;

notify pgrst, 'reload schema';

select table_name, column_name, is_nullable
from information_schema.columns
where table_schema = 'public'
  and ((table_name = 'purchase_grns' and column_name in ('po_id', 'challan_no'))
    or (table_name = 'purchase_invoices' and column_name = 'po_id'))
order by table_name, column_name;
