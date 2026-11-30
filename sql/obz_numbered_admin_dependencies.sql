alter table public.obz_lines add column rubric_number integer, add column calculation_rule text not null default '';
with numbered as (
 select id,row_number() over(partition by center_id order by description,id)::integer as n from public.obz_lines
) update public.obz_lines l set rubric_number=n.n from numbered n where n.id=l.id;
alter table public.obz_lines alter column rubric_number set not null;
create unique index obz_rubric_number_unique on public.obz_lines(center_id,rubric_number);
create or replace function public.obz_assign_rubric_number()
returns trigger language plpgsql set search_path='' as $$
begin
 perform 1 from public.obz_centers where id=new.center_id for update;
 if new.rubric_number is null then
  select coalesce(max(rubric_number),0)+1 into new.rubric_number from public.obz_lines where center_id=new.center_id;
 end if;
 return new;
end;
$$;
create trigger obz_assign_rubric_number before insert on public.obz_lines for each row execute function public.obz_assign_rubric_number();
CREATE OR REPLACE FUNCTION public.obz_save_line_review(p_center uuid, p_line uuid, p_description text, p_months numeric[], p_justification text, p_alternative text, p_waived boolean, p_dependencies uuid[], p_previous_updated_at timestamp with time zone)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare c public.obz_centers%rowtype; l public.obz_lines%rowtype;
begin
 select * into c from public.obz_centers where id=p_center for update;
 if not found or auth.uid() is null or public.obz_can_manage(p_center) is not true
  or (not public.obz_is_admin() and c.manager_id is distinct from auth.uid()) then
  raise exception 'Acesso negado ao pacote';
 end if;
 if c.status not in ('draft','changes_requested') then raise exception 'Pacote bloqueado para edição'; end if;
 perform 1 from public.obz_lines where center_id=p_center order by id for update;
 select * into l from public.obz_lines where id=p_line and center_id=p_center;
 if not found then raise exception 'Rubrica inexistente'; end if;
 if l.updated_at is distinct from p_previous_updated_at then raise exception 'A rubrica mudou. Recarregue o pacote.'; end if;
 if nullif(btrim(p_description),'') is null or length(p_description)>500 then raise exception 'Informe a descrição com até 500 caracteres'; end if;
 if p_waived is null or length(coalesce(p_justification,''))>4000 or length(coalesce(p_alternative,''))>4000
  or (not p_waived and nullif(btrim(p_justification),'') is null and not (l.analysis_waived and p_months=l.months and p_description=l.description)) then raise exception 'Preencha a justificativa ou dispense a análise'; end if;
 if array_ndims(p_months) is distinct from 1 or cardinality(p_months) is distinct from 12 or exists(
  select 1 from unnest(p_months) value where value is null or value::text in ('NaN','Infinity','-Infinity') or value<>round(value,2)
 ) then raise exception 'Informe os 12 valores mensais com até duas casas decimais'; end if;
 if p_dependencies is null or cardinality(p_dependencies)>100 or exists(
  select 1 from unnest(p_dependencies) source where source=p_line or not exists(
   select 1 from public.obz_lines where id=source and center_id=p_center
  )
 ) then raise exception 'Vínculo inválido'; end if;

 if not public.obz_is_admin() and p_dependencies is distinct from l.depends_on then
  raise exception 'Somente administrador pode configurar vínculos';
 end if;
 update public.obz_lines set description=btrim(p_description),months=p_months,
  justification=coalesce(p_justification,''),alternative=coalesce(p_alternative,''),
  analysis_waived=p_waived,depends_on=p_dependencies,review_sources='{}',
  updated_by=auth.uid(),updated_at=clock_timestamp()
 where id=p_line;
end;
$function$
;

create or replace function public.obz_configure_rubric(
 p_line uuid,p_dependencies uuid[],p_rule text,p_previous_updated_at timestamptz
) returns void language plpgsql security definer set search_path='' as $$
declare cid uuid; c public.obz_centers%rowtype; l public.obz_lines%rowtype;
begin
 if auth.uid() is null or public.obz_is_admin() is not true then raise exception 'Somente administrador pode configurar vínculos e cálculos'; end if;
 select center_id into cid from public.obz_lines where id=p_line;
 select * into c from public.obz_centers where id=cid for update;
 if not found or c.status not in ('draft','changes_requested') then raise exception 'Pacote bloqueado para configuração'; end if;
 select * into l from public.obz_lines where id=p_line for update;
 if l.updated_at is distinct from p_previous_updated_at then raise exception 'Rubrica alterada. Recarregue o pacote'; end if;
 if p_dependencies is null or cardinality(p_dependencies)>100 or exists(
  select 1 from unnest(p_dependencies) source where source=p_line or not exists(select 1 from public.obz_lines where id=source and center_id=cid)
 ) then raise exception 'Selecione somente rubricas deste pacote'; end if;
 if length(coalesce(p_rule,''))>4000 then raise exception 'Regra limitada a 4000 caracteres'; end if;
 update public.obz_lines set depends_on=p_dependencies,calculation_rule=coalesce(p_rule,''),
  updated_by=auth.uid(),updated_at=clock_timestamp() where id=p_line;
end;
$$;
revoke all on function public.obz_configure_rubric(uuid,uuid[],text,timestamptz) from public,anon;
grant execute on function public.obz_configure_rubric(uuid,uuid[],text,timestamptz) to authenticated;

do $$ declare def text; begin select pg_get_functiondef('public.obz_package_snapshot(uuid)'::regprocedure) into def; def:=replace(def,'''source_key'', l.source_key,','''source_key'', l.source_key, ''rubric_number'',l.rubric_number,''calculation_rule'',l.calculation_rule,'); execute def; end $$;