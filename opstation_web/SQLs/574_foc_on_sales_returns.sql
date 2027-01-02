-- 574: free-of-cost (FOC) lines on Sales Return Notes and Sales Return Invoices.
-- Returned FOC goods go back to stock at cost (the SRI posting already values every line at the
-- product's cost) and carry no invoice value (price 0).
alter table public.sales_return_items         add column if not exists is_foc boolean not null default false;
alter table public.sales_return_invoice_items add column if not exists is_foc boolean not null default false;
notify pgrst, 'reload schema';
