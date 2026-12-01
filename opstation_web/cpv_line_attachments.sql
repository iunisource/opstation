-- Payment Voucher: files / photos against each line (shown when Go Paperless is on).
-- Re-runnable. Run once in the Supabase SQL editor.

-- 1. A stable key per line (lines are re-written on every save, so line ids change).
alter table public.cpv_voucher_lines add column if not exists att_key text;

-- 2. The files.
create table if not exists public.cpv_line_files (
  id          text primary key,
  org_id      text not null,
  voucher_id  text not null,
  att_key     text not null,
  path        text not null,
  file_name   text not null default '',
  mime        text not null default '',
  size_bytes  integer not null default 0,
  created_by  text,
  created_at  timestamptz not null default now()
);
create index if not exists cpv_line_files_voucher_idx on public.cpv_line_files (voucher_id);

alter table public.cpv_line_files enable row level security;
drop policy if exists "Tenant scoped" on public.cpv_line_files;
create policy "Tenant scoped" on public.cpv_line_files for all to authenticated
  using ((select is_super_admin()) or org_id = (select current_user_org_id()))
  with check ((select is_super_admin()) or org_id = (select current_user_org_id()));

drop policy if exists block_retailers on public.cpv_line_files;
create policy block_retailers on public.cpv_line_files as restrictive for all to authenticated
  using ((select current_user_role()) is distinct from 'retailer')
  with check ((select current_user_role()) is distinct from 'retailer');

-- 3. Private bucket, files kept under <org_id>/<voucher_id>/<att_key>/
insert into storage.buckets (id, name, public) values ('cpv-proofs', 'cpv-proofs', false)
on conflict (id) do nothing;

drop policy if exists cpv_proofs_rw on storage.objects;
create policy cpv_proofs_rw on storage.objects for all to authenticated
using (bucket_id = 'cpv-proofs' and ((select is_super_admin()) or (storage.foldername(name))[1] = (select current_user_org_id())))
with check (bucket_id = 'cpv-proofs' and ((select is_super_admin()) or (storage.foldername(name))[1] = (select current_user_org_id())));
