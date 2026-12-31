-- 564: allow the new menu styles in each person's own pick (run after 563). Safe to repeat.

alter table public.user_menu_prefs drop constraint if exists user_menu_prefs_menu_template_check;
alter table public.user_menu_prefs add constraint user_menu_prefs_menu_template_check
  check (menu_template in ('classic','rail','launchpad','pinned','drawer','dock','tabs'));

select 'ok' as result, count(*) as rows_now from public.user_menu_prefs;
