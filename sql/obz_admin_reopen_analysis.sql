create or replace function public.obz_reopen_analysis(p_center uuid,p_line uuid default null)
returns void language plpgsql security definer set search_path='' as $$
declare c public.obz_centers%rowtype;
begin
 if auth.uid() is null or public.obz_is_admin() is not true then raise exception 'Somente administrador pode reabrir análise'; end if;
 select * into c from public.obz_centers where id=p_center for update;
 if not found then raise exception 'Pacote inexistente'; end if;
 if p_line is not null and not exists(select 1 from public.obz_lines where id=p_line and center_id=p_center) then raise exception 'Rubrica inexistente no pacote'; end if;
 if c.status not in ('draft','changes_requested') then
  update public.obz_centers set status='changes_requested',updated_at=clock_timestamp() where id=p_center;
  insert into public.obz_audit(center_id,actor_id,action,old_value,new_value) values(p_center,auth.uid(),'status',jsonb_build_object('status',c.status),jsonb_build_object('status','changes_requested','reason','Reabertura pelo administrador'));
 end if;
 if p_line is not null then
  update public.obz_lines set analysis_waived=false,review_sources=review_sources||jsonb_build_object('manual','Reabertura pelo administrador'),updated_by=auth.uid(),updated_at=clock_timestamp() where id=p_line;
 end if;
 insert into public.obz_audit(center_id,line_id,actor_id,action) values(p_center,p_line,auth.uid(),'analysis_reopened');
end;
$$;
revoke all on function public.obz_reopen_analysis(uuid,uuid) from public,anon;
grant execute on function public.obz_reopen_analysis(uuid,uuid) to authenticated;