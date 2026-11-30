alter table public.obz_lines
 add column analysis_waived boolean not null default false,
 add column review_sources jsonb not null default '{}'::jsonb,
 add column depends_on uuid[] not null default '{}'::uuid[];

create or replace function public.obz_line_complete(l public.obz_lines)
returns boolean language sql immutable set search_path='' as $$
 select l.review_sources='{}'::jsonb and (l.analysis_waived or nullif(btrim(l.justification),'') is not null);
$$;

-- Dependencies within each package, based on the existing rubric names.
update public.obz_lines target set depends_on=(
 select coalesce(array_agg(source.id order by source.id),'{}'::uuid[])
 from public.obz_lines source
 where source.center_id=target.center_id and source.id<>target.id and (
  (target.description ~* '(CBS|CSLL|IRPJ|INADIMPL)' and source.category='revenue' and source.description !~* 'INADIMPL')
  or (target.description ~* '(13 SAL|FERIAS|FÉRIAS|DSR|INSS|FGTS|PIS SOBRE FOLHA)' and source.category='expense'
   and source.description ~* '(SALARIOS|SALÁRIOS|COMISS|BONIFICA)' and source.description !~* '(13 SAL|FERIAS|FÉRIAS|DSR|INSS|FGTS)')
 ));

create or replace function public.obz_flag_dependents()
returns trigger language plpgsql security definer set search_path='' as $$
begin
 if new.months is distinct from old.months or new.description is distinct from old.description then
  update public.obz_lines set
   review_sources=review_sources||jsonb_build_object(new.id::text,new.description),
   updated_at=clock_timestamp()
  where center_id=new.center_id and id<>new.id and new.id=any(depends_on);
 end if;
 return new;
end;
$$;
revoke all on function public.obz_flag_dependents() from public,anon,authenticated;
create trigger obz_flag_dependents after update of months,description on public.obz_lines
for each row execute function public.obz_flag_dependents();

create or replace function public.obz_save_line_review(
 p_center uuid,p_line uuid,p_description text,p_months numeric[],
 p_justification text,p_alternative text,p_waived boolean,p_dependencies uuid[],
 p_previous_updated_at timestamptz
) returns void language plpgsql security definer set search_path='' as $$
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
 update public.obz_lines set description=btrim(p_description),months=p_months,
  justification=coalesce(p_justification,''),alternative=coalesce(p_alternative,''),
  analysis_waived=p_waived,depends_on=p_dependencies,review_sources='{}',
  updated_by=auth.uid(),updated_at=clock_timestamp()
 where id=p_line;
end;
$$;
revoke all on function public.obz_save_line_review(uuid,uuid,text,numeric[],text,text,boolean,uuid[],timestamptz) from public,anon;
grant execute on function public.obz_save_line_review(uuid,uuid,text,numeric[],text,text,boolean,uuid[],timestamptz) to authenticated;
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
    'source_key', l.source_key, 'analysis_waived',l.analysis_waived,'review_sources',l.review_sources,'depends_on',l.depends_on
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
CREATE OR REPLACE FUNCTION public.obz_complete_refinement(p_center uuid, p_conclusion text, p_previous bigint)
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
 c public.obz_centers%rowtype;
 previous public.obz_audit%rowtype;
 snapshot jsonb;
 conclusion text := nullif(btrim(p_conclusion), '');
 cycle bigint;
 saved_id bigint;
begin
 select * into c from public.obz_centers where id = p_center for update;
 if not found or auth.uid() is null or c.manager_id is distinct from auth.uid()
    or not public.obz_can_manage(p_center) then
  raise exception 'Somente o responsável designado pode concluir o refinamento';
 end if;
 if c.status not in ('draft', 'changes_requested') then
  raise exception 'Pacote bloqueado para refinamento';
 end if;
 if conclusion is null or length(conclusion) > 6000 then
  raise exception 'Preencha a conclusão do gestor com até 6.000 caracteres';
 end if;

 perform 1 from public.obz_lines where center_id = p_center order by id for share;
 snapshot := public.obz_package_snapshot(p_center);
 if jsonb_array_length(snapshot->'lines') = 0 or exists (
  select 1 from jsonb_array_elements(snapshot->'lines') l
  where coalesce(l->'review_sources','{}'::jsonb)<>'{}'::jsonb or (not coalesce((l->>'analysis_waived')::boolean,false) and nullif(btrim(l->>'justification'), '') is null)
 ) then
  raise exception 'Salve as justificativas de todas as rubricas antes de concluir';
 end if;

 select coalesce(max(id), 0) into cycle from public.obz_audit
 where center_id = p_center and action = 'status' and new_value->>'status' = 'changes_requested';
 select * into previous from public.obz_audit
 where center_id = p_center and action = 'package_refinement' order by id desc limit 1;
 if previous.new_value = jsonb_build_object(
  'snapshot', snapshot, 'conclusion', conclusion, 'cycle', cycle
 ) then
  return previous.id;
 end if;
 if previous.id is distinct from p_previous then
  raise exception 'O histórico foi atualizado. Recarregue o pacote e confira a última rodada';
 end if;
 insert into public.obz_audit(center_id, actor_id, action, new_value)
 values(p_center, auth.uid(), 'package_refinement',
  jsonb_build_object('snapshot', snapshot, 'conclusion', conclusion, 'cycle', cycle))
 returning id into saved_id;
 return saved_id;
end;
$function$
;
CREATE OR REPLACE FUNCTION public.obz_change_status(p_center uuid, p_status text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
 c public.obz_centers%rowtype;
 v_admin boolean;
 v_missing integer;
 v_refinement public.obz_audit%rowtype;
 v_cycle bigint;
begin
 select * into c from public.obz_centers where id=p_center for update;
 if not found then raise exception 'Pacote inexistente'; end if;
 if auth.uid() is null or not public.obz_can_manage(p_center) then raise exception 'Acesso negado'; end if;
 v_admin:=public.obz_is_admin();
 if not (
  (c.status in ('draft','changes_requested') and p_status='submitted'
   and (c.manager_id=auth.uid()))
  or
  (v_admin and
    ((c.status='submitted' and p_status in ('in_review','changes_requested','approved'))
     or (c.status='in_review' and p_status in ('changes_requested','approved'))
     or (c.status='approved' and p_status='changes_requested')
     or (c.status='changes_requested' and p_status='draft')))
 ) then
  raise exception 'Transição de status não permitida';
 end if;
 if v_admin and c.manager_id=auth.uid() and p_status in ('in_review','changes_requested','approved') then
  raise exception 'Segregação de alçadas: não é permitido revisar ou aprovar o próprio pacote';
 end if;
 if p_status='submitted' then
  perform 1 from public.obz_lines where center_id=p_center order by id for share;
  select coalesce(max(id),0) into v_cycle from public.obz_audit
   where center_id=p_center and action='status' and new_value->>'status'='changes_requested';
  select * into v_refinement from public.obz_audit
   where center_id=p_center and action='package_refinement' order by id desc limit 1;
  if v_refinement.id is null
     or (v_refinement.new_value->>'cycle')::bigint is distinct from v_cycle
     or v_refinement.new_value->'snapshot' is distinct from public.obz_package_snapshot(p_center) then
   raise exception 'Conclua o refinamento com a análise e os vínculos atuais antes de submeter';
  end if;
 end if;
 if p_status in ('submitted','approved') then
  if not exists(select 1 from public.obz_lines where center_id=p_center) then
   raise exception 'Pacote sem rubricas não pode ser submetido ou aprovado';
  end if;
  select count(*) into v_missing from public.obz_lines
   where center_id=p_center and not public.obz_line_complete(obz_lines);
  if v_missing>0 then
   raise exception 'Análise incompleta: % rubrica(s) sem justificativa técnica',v_missing;
  end if;
  if not exists(select 1 from public.obz_center_strategy_links
   where center_id=p_center and kr_code is not null) then
   raise exception 'Vincule e salve ao menos um resultado-chave (RK) antes da submissão/aprovação';
  end if;
 end if;
 update public.obz_centers set status=p_status,updated_at=now() where id=p_center;
 insert into public.obz_audit(center_id,actor_id,action,old_value,new_value)
 values(p_center,auth.uid(),'status',jsonb_build_object('status',c.status),jsonb_strip_nulls(jsonb_build_object('status',p_status,'refinement_id',v_refinement.id)));
end; $function$
;