-- 563: each person's own menu style (follows them to any computer).
-- "Use organization default" = no row. Safe to run more than once.

create table if not exists public.user_menu_prefs (
  user_id       text primary key,
  menu_template text not null check (menu_template in ('classic','rail','launchpad')),
  updated_at    timestamptz not null default now()
);

alter table public.user_menu_prefs enable row level security;

drop policy if exists user_menu_prefs_own on public.user_menu_prefs;
create policy user_menu_prefs_own on public.user_menu_prefs
  for all to authenticated
  using      (user_id = (select auth.uid())::text)
  with check (user_id = (select auth.uid())::text);

grant select, insert, update, delete on public.user_menu_prefs to authenticated;

select 'ok' as result, count(*) as rows_now from public.user_menu_prefs;
