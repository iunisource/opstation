-- 575: any user of the organisation can save remark templates (they were admin-only because app_config
-- is write-protected for normal users). The function checks org membership, then writes the org-wide row.
create or replace function public.save_remark_templates(p_org_id text, p_value text)
 returns void
 language plpgsql
 security definer
 set search_path to 'public', 'extensions'
as $function$
begin
  perform public._assert_org_access(p_org_id);
  update public.app_config set value = p_value
   where org_id = p_org_id and key = 'org.remark_templates' and (branch_id is null or branch_id = '');
  if not found then
    insert into public.app_config(key, value, org_id) values ('org.remark_templates', p_value, p_org_id);
  end if;
end $function$;
grant execute on function public.save_remark_templates(text, text) to authenticated;
notify pgrst, 'reload schema';
