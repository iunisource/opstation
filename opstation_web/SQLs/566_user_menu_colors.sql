-- 566: each person's own menu colours (background, text, icons). No row = the standard navy.
-- Safe to run more than once.

create table if not exists public.user_theme_prefs (
  user_id    text primary key,
  menu_bg    text check (menu_bg   is null or menu_bg   ~ '^[0-9A-Fa-f]{6}$'),
  menu_text  text check (menu_text is null or menu_text ~ '^[0-9A-Fa-f]{6}$'),
  menu_icon  text check (menu_icon is null or menu_icon ~ '^[0-9A-Fa-f]{6}$'),
  updated_at timestamptz not null default now()
);

alter table public.user_theme_prefs enable row level security;

drop policy if exists user_theme_prefs_own on public.user_theme_prefs;
create policy user_theme_prefs_own on public.user_theme_prefs
  for all to authenticated
  using      (user_id = (select auth.uid())::text)
  with check (user_id = (select auth.uid())::text);

grant select, insert, update, delete on public.user_theme_prefs to authenticated;

select 'ok' as result, count(*) as rows_now from public.user_theme_prefs;
