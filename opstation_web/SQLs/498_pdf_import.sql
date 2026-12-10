-- 498 — Import from PDF (Sales). Keeps a record of every document read from a PDF, what it
-- became, and the product / customer names the user confirmed, so the same wording matches
-- by itself next time. Safe to run again.

create table if not exists public.import_batches (
  id          text primary key,
  org_id      text not null,
  branch_id   text,
  created_by  text,
  note        text,
  created_at  timestamptz not null default now()
);

create table if not exists public.import_docs (
  id            text primary key,
  batch_id      text references public.import_batches(id) on delete set null,
  org_id        text not null,
  file_name     text,
  file_hash     text,
  doc_type      text,
  doc_no        text,
  doc_date      date,
  customer_text text,
  customer_id   text,
  status        text not null default 'created',   -- created | skipped
  so_id         text,
  extracted     jsonb,
  created_by    text,
  created_at    timestamptz not null default now()
);
create index if not exists import_docs_org_hash_idx on public.import_docs (org_id, file_hash);
create index if not exists import_docs_org_created_idx on public.import_docs (org_id, created_at desc);
create index if not exists import_docs_org_docno_idx on public.import_docs (org_id, customer_id, doc_no);

-- A confirmed answer: this printed text means this product (or customer).
-- scope_customer_id is the customer whose document used that wording ('' = any customer).
create table if not exists public.import_aliases (
  id                text primary key,
  org_id            text not null,
  kind              text not null check (kind in ('product', 'customer')),
  scope_customer_id text not null default '',
  alias_norm        text not null,
  target_id         text not null,
  uses              int  not null default 1,
  created_by        text,
  created_at        timestamptz not null default now(),
  last_used_at      timestamptz not null default now(),
  unique (org_id, kind, scope_customer_id, alias_norm)
);

do $$
declare t text;
begin
  foreach t in array array['import_batches', 'import_docs', 'import_aliases'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('drop policy if exists %I on public.%I', t || '_member', t);
    execute format('create policy %I on public.%I for all using (public._is_org_member(org_id) or public._is_super_admin()) with check (public._is_org_member(org_id) or public._is_super_admin())', t || '_member', t);
  end loop;
end $$;

grant select, insert, update, delete on public.import_batches, public.import_docs, public.import_aliases to authenticated;
notify pgrst, 'reload schema';
select 'pdf import tables ready' as status;
