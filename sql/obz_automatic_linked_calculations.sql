
alter table public.obz_lines add column calculation_enabled boolean not null default false,
 add column calculation_rate numeric not null default 100,add column calculation_divisor numeric not null default 1;
create or replace function public.obz_recalculate(p_center uuid)
returns void language plpgsql security definer set search_path='' as $$
declare target record; values_monthly numeric[];
begin
 if auth.uid() is null or public.obz_can_manage(p_center) is not true then raise exception 'Acesso negado'; end if;
 -- Follow the dependency graph from origins to final calculated rubrics.
 for target in
  with recursive paths as (
   select l.id,l.depends_on,array[l.id] as path,0 as depth from public.obz_lines l where center_id=p_center
   union all
   select p.id,s.depends_on,p.path||s.id,p.depth+1 from paths p
   join public.obz_lines s on s.id=any(p.depends_on)
   where s.center_id=p_center and not s.id=any(p.path)
  )
  select l.*,max(p.depth) as rank from public.obz_lines l join paths p on p.id=l.id
  where l.center_id=p_center and l.calculation_enabled group by l.id order by max(p.depth),l.rubric_number
 loop
  select array_agg(round(coalesce(t.base,0)*target.calculation_rate/100/target.calculation_divisor,2) order by i)
   into values_monthly from generate_series(1,12) i
   cross join lateral(select sum(l.months[i]) as base from public.obz_lines l where l.id=any(target.depends_on) and l.center_id=p_center) t;
  if values_monthly is distinct from target.months then
   update public.obz_lines set months=values_monthly,updated_at=clock_timestamp(),updated_by=auth.uid(),
    review_sources=review_sources||jsonb_build_object('calculation','Valor recalculado automaticamente')
    where id=target.id;
  end if;
 end loop;
end;
$$;
revoke all on function public.obz_recalculate(uuid) from public,anon,authenticated;

create or replace function public.obz_flag_dependents()
returns trigger language plpgsql security definer set search_path='' as $$
begin
 if new.months is distinct from old.months or new.description is distinct from old.description then
  update public.obz_lines set review_sources=review_sources||jsonb_build_object(new.id::text,new.description),updated_at=clock_timestamp()
   where center_id=new.center_id and id<>new.id and new.id=any(depends_on);
  if pg_trigger_depth()=1 then perform public.obz_recalculate(new.center_id); end if;
 end if;
 return new;
end;
$$;

create or replace function public.obz_configure_calculation(
 p_line uuid,p_dependencies uuid[],p_rule text,p_enabled boolean,p_rate numeric,p_divisor numeric,p_previous_updated_at timestamptz
) returns void language plpgsql security definer set search_path='' as $$
declare cid uuid; l public.obz_lines%rowtype; state text;
begin
 if auth.uid() is null or public.obz_is_admin() is not true then raise exception 'Somente administrador pode configurar cálculos'; end if;
 select center_id into cid from public.obz_lines where id=p_line;
 select status into state from public.obz_centers where id=cid for update;
 if not found or state not in ('draft','changes_requested') then raise exception 'Reabra o pacote antes de configurar'; end if;
 perform 1 from public.obz_lines where center_id=cid order by id for update;
 select * into l from public.obz_lines where id=p_line;
 if l.updated_at is distinct from p_previous_updated_at then raise exception 'Rubrica alterada. Recarregue o pacote'; end if;
 if p_dependencies is null or cardinality(p_dependencies)>100 or exists(
  select 1 from unnest(p_dependencies) s where s=p_line or not exists(select 1 from public.obz_lines where id=s and center_id=cid)
 ) then raise exception 'Escolha origens distintas desta rubrica e dentro do mesmo pacote'; end if;
 if p_enabled is null or (p_enabled and cardinality(p_dependencies)=0)
  or p_rate is null or p_rate::text in ('NaN','Infinity','-Infinity') or abs(p_rate)>100000
  or p_divisor is null or p_divisor::text in ('NaN','Infinity','-Infinity') or p_divisor<=0
  or length(coalesce(p_rule,''))>4000 then raise exception 'Confira as origens, percentual, divisor e explicação'; end if;
 if exists(
  with recursive chain as (
   select s.id,s.depends_on,array[s.id] as path from public.obz_lines s where s.id=any(p_dependencies)
   union all
   select s.id,s.depends_on,c.path||s.id from chain c join public.obz_lines s on s.id=any(c.depends_on)
   where not s.id=any(c.path)
  ) select 1 from chain where id=p_line
 ) then raise exception 'Este vínculo cria um ciclo. Escolha uma origem que não dependa desta rubrica'; end if;
 update public.obz_lines set depends_on=p_dependencies,calculation_rule=coalesce(p_rule,''),calculation_enabled=p_enabled,
  calculation_rate=p_rate,calculation_divisor=p_divisor,updated_by=auth.uid(),updated_at=clock_timestamp()
  where id=p_line;
 perform public.obz_recalculate(cid);
end;
$$;
revoke all on function public.obz_configure_calculation(uuid,uuid[],text,boolean,numeric,numeric,timestamptz) from public,anon;
grant execute on function public.obz_configure_calculation(uuid,uuid[],text,boolean,numeric,numeric,timestamptz) to authenticated;

create or replace function public.obz_recalculate(p_center uuid)
returns void language plpgsql security definer set search_path='' as $$
declare target record; values_monthly numeric[];
begin
 if current_setting('obz.recalculating',true)='yes' then return; end if;
 perform set_config('obz.recalculating','yes',true);
 if auth.uid() is null or public.obz_can_manage(p_center) is not true then raise exception 'Acesso negado'; end if;
 -- Follow the dependency graph from origins to final calculated rubrics.
 for target in
  with recursive paths as (
   select l.id,l.depends_on,array[l.id] as path,0 as depth from public.obz_lines l where center_id=p_center
   union all
   select p.id,s.depends_on,p.path||s.id,p.depth+1 from paths p
   join public.obz_lines s on s.id=any(p.depends_on)
   where s.center_id=p_center and not s.id=any(p.path)
  )
  select l.*,max(p.depth) as rank from public.obz_lines l join paths p on p.id=l.id
  where l.center_id=p_center and l.calculation_enabled group by l.id order by max(p.depth),l.rubric_number
 loop
  select array_agg(round(coalesce(t.base,0)*target.calculation_rate/100/target.calculation_divisor,2) order by i)
   into values_monthly from generate_series(1,12) i
   cross join lateral(select sum(l.months[i]) as base from public.obz_lines l where l.id=any(target.depends_on) and l.center_id=p_center) t;
  if values_monthly is distinct from target.months then
   update public.obz_lines set months=values_monthly,updated_at=clock_timestamp(),updated_by=auth.uid(),
    review_sources=review_sources||jsonb_build_object('calculation','Valor recalculado automaticamente')
    where id=target.id;
  end if;
 end loop;
 perform set_config('obz.recalculating','no',true);
end;
$$;

CREATE OR REPLACE FUNCTION public.obz_package_snapshot(p_center uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
 select jsonb_build_object(
  'lines', coalesce((
   select jsonb_agg(jsonb_build_object(
    'id', l.id, 'description', l.description, 'category', l.category,
    'months', l.months, 'justification', l.justification,
    'alternative', l.alternative, 'composition_note', l.composition_note,
    'source_key', l.source_key, 'rubric_number',l.rubric_number,'calculation_rule',l.calculation_rule,'calculation_enabled',l.calculation_enabled,'calculation_rate',l.calculation_rate,'calculation_divisor',l.calculation_divisor, 'analysis_waived',l.analysis_waived,'review_sources',l.review_sources,'depends_on',l.depends_on
   ) order by l.description, l.id)
   from public.obz_lines l where l.center_id = p_center
  ), '[]'::jsonb),
  'strategy', coalesce((
   select jsonb_agg(jsonb_build_object(
    'objective_code', s.objective_code, 'kr_code', s.kr_code, 'portfolio_key', s.portfolio_key
   ) order by s.objective_code, s.kr_code, s.portfolio_key)
   from public.obz_center_strategy_links s where s.center_id = p_center
  ), '[]'::jsonb)
 ) || coalesce((
  select jsonb_build_object('cbs',jsonb_build_object('id',a.id,'projection',a.new_value))
  from public.obz_audit a where a.center_id=p_center and a.action='cbs_projection'
  order by a.id desc limit 1
 ), '{}'::jsonb);
$function$
;