-- Purchase discount % on products (usual supplier discount, 0-100).
alter table public.products
  add column if not exists purchase_discount numeric not null default 0;
notify pgrst, 'reload schema';
select count(*) as products, max(purchase_discount) as max_disc from public.products;
