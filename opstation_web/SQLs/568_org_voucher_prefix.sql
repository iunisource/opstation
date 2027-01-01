-- 568: Per-organisation voucher code (e.g. TTC, UTC).
-- New vouchers get it in front: TTC-SI-2027-0006. Organisations with no code keep SI-2027-0006.
-- The code is 2 to 5 capital letters, unique across organisations, and cannot be changed once set.

alter table public.orgs add column if not exists voucher_prefix text;

alter table public.orgs drop constraint if exists orgs_voucher_prefix_format;
alter table public.orgs add constraint orgs_voucher_prefix_format
  check (voucher_prefix is null or voucher_prefix ~ '^[A-Z]{2,5}$');

create unique index if not exists orgs_voucher_prefix_uq
  on public.orgs (voucher_prefix) where voucher_prefix is not null;

create or replace function public.orgs_lock_voucher_prefix() returns trigger
language plpgsql as $$
begin
  if new.voucher_prefix is not null then
    new.voucher_prefix := upper(btrim(new.voucher_prefix));
  end if;
  if old.voucher_prefix is not null and new.voucher_prefix is distinct from old.voucher_prefix then
    raise exception 'The voucher code (%) is locked and cannot be changed.', old.voucher_prefix;
  end if;
  return new;
end $$;

drop trigger if exists trg_orgs_lock_voucher_prefix on public.orgs;
create trigger trg_orgs_lock_voucher_prefix
  before update on public.orgs
  for each row execute function public.orgs_lock_voucher_prefix();

-- Lets an org's own admin set the code once (and only while it is empty), without opening the orgs table to edits.
create or replace function public.set_org_voucher_prefix(p_org text, p_prefix text) returns text
language plpgsql security definer set search_path = public as $$
declare v text := upper(btrim(coalesce(p_prefix, '')));
begin
  if v !~ '^[A-Z]{2,5}$' then raise exception 'Use 2 to 5 letters, A to Z only.'; end if;
  if exists (select 1 from orgs where id = p_org and voucher_prefix is not null) then
    raise exception 'This organisation already has a voucher code and it is locked.';
  end if;
  if exists (select 1 from orgs where voucher_prefix = v) then
    raise exception 'The code % is already used by another organisation.', v;
  end if;
  update orgs set voucher_prefix = v where id = p_org and voucher_prefix is null;
  return v;
end $$;

grant execute on function public.set_org_voucher_prefix(text, text) to authenticated;
notify pgrst, 'reload schema';

select id, name, voucher_prefix from public.orgs order by name;
