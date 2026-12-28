-- Draft admission merchandise import. Original source columns stay in metadata.
create or replace function public.nodara_ftz_import_expected(p_admission_id uuid,p_rows jsonb,p_request_id uuid)
returns jsonb language plpgsql security invoker set search_path='' as $$
declare a public.ftz_admissions%rowtype;v_line int;v_count int:=0;r jsonb;v_qty numeric;v_uom text;v_meta jsonb;v_fp text;v_previous text;
begin
 select * into a from public.ftz_admissions where id=p_admission_id for update;
 if not found or auth.uid() is null or not public.nodara_is_org_member(a.organization_id) then raise exception 'Admission access denied';end if;
 if a.admission_status in ('CLOSED','CANCELLED') or exists(select 1 from public.ftz_inventory_ledger where admission_id=a.id) then raise exception 'Posted or cancelled admissions cannot be imported';end if;
 if p_request_id is null or jsonb_typeof(p_rows) is distinct from 'array' or jsonb_array_length(p_rows) not between 1 and 1000 or length(p_rows::text)>2000000 then raise exception 'Import 1 to 1,000 rows at a time';end if;
 v_fp:=md5(p_rows::text);
 select e.metadata->>'import_fingerprint' into v_previous from public.ftz_expected_cargo e where e.admission_id=a.id and e.metadata->>'import_request_id'=p_request_id::text limit 1;
 if found then
  if v_previous is distinct from v_fp then raise exception 'This import request was already used with different data';end if;
  return jsonb_build_object('count',(select count(*) from public.ftz_expected_cargo e where e.admission_id=a.id and e.metadata->>'import_request_id'=p_request_id::text),'existing',true);
 end if;
 if exists(select 1 from public.ftz_expected_cargo where admission_id=a.id and metadata->>'import_fingerprint'=v_fp) then raise exception 'This spreadsheet was already imported into the admission';end if;
 select coalesce(max(line_no),0) into v_line from public.ftz_expected_cargo where admission_id=a.id;
 for r in select value from jsonb_array_elements(p_rows) loop
  v_count:=v_count+1;
  if jsonb_typeof(r)<>'object' or length(r::text)>30000 then raise exception 'Invalid import row %',v_count;end if;
  if nullif(btrim(r->>'description'),'') is null and nullif(btrim(r->>'part_number'),'') is null then raise exception 'Row %: description or part number required',v_count;end if;
  if coalesce(r->>'quantity','') !~ '^[0-9]+(\.[0-9]+)?$' then raise exception 'Row %: quantity must be a positive number',v_count;end if;
  v_qty:=(r->>'quantity')::numeric;v_uom:=upper(btrim(coalesce(r->>'uom','')));
  if v_qty<=0 or v_qty>1000000000000 or v_uom!~'^[A-Z0-9][A-Z0-9 ._-]{0,15}$' then raise exception 'Row %: invalid quantity or UOM',v_count;end if;
  v_meta:=coalesce(r->'details','{}'::jsonb);
  if jsonb_typeof(v_meta)<>'object' or length(v_meta::text)>18000 then raise exception 'Row %: invalid details',v_count;end if;
  if v_meta?'unit_value' and (coalesce(v_meta->>'unit_value','') !~ '^[0-9]+(\.[0-9]+)?$' or coalesce(v_meta->>'currency','') !~ '^[A-Z]{3}$') then raise exception 'Row %: a nonnegative unit value and currency are required together',v_count;end if;
  if nullif(v_meta->>'zone_status','') is not null and (v_meta->>'zone_status' not in ('PF','NPF','ZR','DOMESTIC') or (a.requested_ftz_status is not null and a.requested_ftz_status<>v_meta->>'zone_status')) then raise exception 'Row %: use a separate admission for a different zone status',v_count;end if;
  if v_meta?'custom' and jsonb_typeof(v_meta->'custom')<>'object' then raise exception 'Row %: invalid custom fields',v_count;end if;
  insert into public.ftz_expected_cargo(organization_id,admission_id,line_no,description,part_number,package_type,quantity,uom,metadata,created_by)
  values(a.organization_id,a.id,v_line+v_count,left(coalesce(nullif(btrim(r->>'description'),''),btrim(r->>'part_number')),500),left(nullif(btrim(r->>'part_number'),''),200),left(nullif(upper(btrim(r->>'package_type')),''),50),v_qty,v_uom,v_meta||jsonb_build_object('import_request_id',p_request_id,'import_fingerprint',v_fp,'source_row',coalesce(r->>'source_row',v_count::text)),auth.uid());
 end loop;
 -- A changed expectation invalidates the prior tally. The prior outcome remains in the activity event.
 if exists(select 1 from public.ftz_admission_reconciliation where admission_id=a.id) then
  perform public.nodara_ftz_record_event(a.id,'RECONCILIATION_INVALIDATED','Expectation changed','Re-run receiving reconciliation','ADMISSION',a.id,jsonb_build_object('previous_rows',(select count(*) from public.ftz_admission_reconciliation where admission_id=a.id)));
  delete from public.ftz_admission_reconciliation where admission_id=a.id;
 end if;
 update public.ftz_admissions set updated_at=now(),updated_by=auth.uid(),admission_status=case when admission_status in ('RECONCILING','SUSPENSE') then 'RECEIVING' else admission_status end where id=a.id;
 perform public.nodara_ftz_record_event(a.id,'EXPECTED_CARGO_IMPORTED','Expected merchandise imported',v_count||' line(s)','ADMISSION',a.id,jsonb_build_object('request_id',p_request_id,'count',v_count));
 return jsonb_build_object('count',v_count);
end $$;
revoke all on function public.nodara_ftz_import_expected(uuid,jsonb,uuid) from public,anon;
grant execute on function public.nodara_ftz_import_expected(uuid,jsonb,uuid) to authenticated;
create or replace function public.nodara_ftz_import_admissions(p_organization_id uuid,p_rows jsonb,p_request_id uuid)
returns jsonb language plpgsql security invoker set search_path='' as $$
declare g record;v_id uuid;v_result jsonb;v_list jsonb:='[]'::jsonb;v_fp text;
begin
 if auth.uid() is null or not public.nodara_is_org_member(p_organization_id) then raise exception 'Workspace access denied';end if;
 if p_request_id is null or jsonb_typeof(p_rows) is distinct from 'array' or jsonb_array_length(p_rows) not between 1 and 1000 or length(p_rows::text)>2000000 then raise exception 'Import 1 to 1,000 rows';end if;
 if exists(select 1 from jsonb_array_elements(p_rows) r where nullif(btrim(r->>'admission_number'),'') is null or length(r->>'admission_number')>200 or coalesce(r->>'zone_status','') not in ('PF','NPF','ZR','DOMESTIC')) then raise exception 'Every admission row needs an admission number and zone status (PF, NPF, ZR or DOMESTIC)';end if;
 v_fp:=md5(p_rows::text);
 for g in select btrim(r->>'admission_number') number,min(r->>'zone_status') zone,min(nullif(r->>'source_reference','')) ref,count(distinct r->>'zone_status') statuses,count(distinct nullif(r->>'source_reference','')) refs,jsonb_agg(r order by ord) rows from jsonb_array_elements(p_rows) with ordinality j(r,ord) group by btrim(r->>'admission_number') loop
  if g.statuses<>1 or g.refs>1 then raise exception 'Admission % has inconsistent header information',g.number;end if;
  select id into v_id from public.ftz_admissions where organization_id=p_organization_id and admission_number=g.number for update;
  if found then
   if not exists(select 1 from public.ftz_admissions where id=v_id and metadata->>'import_request_id'=p_request_id::text and metadata->>'import_fingerprint'=v_fp) then raise exception 'Admission % already exists; open it to add cargo',g.number;end if;
  else
   v_id:=public.nodara_create_ftz_admission(p_organization_id,g.number,g.ref,g.zone);
   update public.ftz_admissions set metadata=coalesce(metadata,'{}')||jsonb_build_object('import_request_id',p_request_id,'import_fingerprint',v_fp) where id=v_id;
  end if;
  v_result:=public.nodara_ftz_import_expected(v_id,g.rows,p_request_id);
  v_list:=v_list||jsonb_build_array(jsonb_build_object('id',v_id,'admission_number',g.number,'count',v_result->'count'));
 end loop;
 return jsonb_build_object('admissions',v_list,'count',jsonb_array_length(v_list));
end $$;
revoke all on function public.nodara_ftz_import_admissions(uuid,jsonb,uuid) from public,anon;
grant execute on function public.nodara_ftz_import_admissions(uuid,jsonb,uuid) to authenticated;

