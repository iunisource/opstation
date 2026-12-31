-- 565: faster global search. Adds "contains" (trigram) indexes on the columns the quick
-- search looks in. Skips any table/column that does not exist. Safe to repeat.

create extension if not exists pg_trgm;

do $$
declare
  r record;
  made int := 0;
begin
  for r in
    select * from (values
      ('products','name'), ('products','sku'),
      ('suppliers','name'),
      ('purchase_invoices','voucher_number'),
      ('purchase_orders','voucher_number'),
      ('purchase_grns','voucher_number'),
      ('purchase_return_invoices','voucher_number'),
      ('stock_transfers','voucher_number'),
      ('production_vouchers','voucher_number'),
      ('sales_return_invoices','voucher_number'),
      ('journal_entries','voucher_number')
    ) as t(tbl, col)
  loop
    if exists (select 1 from information_schema.columns
               where table_schema = 'public' and table_name = r.tbl and column_name = r.col) then
      execute format('create index if not exists %I on public.%I using gin (%I gin_trgm_ops)',
                     'idx_' || r.tbl || '_' || r.col || '_trgm', r.tbl, r.col);
      made := made + 1;
    end if;
  end loop;
  raise notice 'checked/created % trigram indexes', made;
end $$;

select 'ok' as result,
       count(*) as trigram_indexes_now
from pg_indexes
where schemaname = 'public' and indexname like 'idx\_%\_trgm';
