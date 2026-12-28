-- Preserve original line totals and derive a unit value with PostgreSQL numeric arithmetic.
create or replace function public.nodara_ftz_value_details(p_details jsonb,p_quantity numeric)
returns jsonb language plpgsql immutable security invoker set search_path='' as $$
declare v jsonb:=coalesce(p_details,'{}');n numeric;
begin
 if jsonb_typeof(v)<>'object' then raise exception 'Invalid merchandise details';end if;
 if v?'line_value' then
  if v?'unit_value' or coalesce(v->>'line_value','')!~'^[0-9]+(\.[0-9]+)?$' or p_quantity<=0 or coalesce(v->>'currency','')!~'^[A-Z]{3}$' then raise exception 'Line value needs a nonnegative total, currency and quantity; enter either unit or total value';end if;
  n:=(v->>'line_value')::numeric;
  v:=v||jsonb_build_object('value_basis','LINE','unit_value',(n/p_quantity)::text);
 elsif v?'unit_value' then v:=v||jsonb_build_object('value_basis','UNIT');end if;
 return v;
end $$;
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
  v_meta:=public.nodara_ftz_value_details(r->'details',v_qty);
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

-- Compact paginated operator tally, with units kept separate and posted receipt quantities immutable.
create or replace function public.nodara_ftz_admission_tally(p_admission_id uuid,p_view text default 'expected',p_offset int default 0,p_limit int default 100)
returns jsonb language plpgsql stable security invoker set search_path='' as $$
declare a public.ftz_admissions%rowtype;result jsonb;posted boolean;
begin
 select * into a from public.ftz_admissions where id=p_admission_id;
 if not found or auth.uid() is null or not public.nodara_is_org_member(a.organization_id) then raise exception 'Admission access denied';end if;
 select exists(select 1 from public.ftz_inventory_ledger where admission_id=a.id and event_type='ADMISSION_POST') into posted;
 with exp as materialized (select * from public.ftz_expected_cargo where admission_id=a.id and organization_id=a.organization_id),
 act as materialized (
 select p.cargo_id,p.cargo_object_id,p.receipt_id,p.receipt_number,p.part_number,p.description,p.lot_number,p.uom,p.quantity,p.location_code,p.control_role,p.stock_state,p.eligible,p.zone_location
 from public.nodara_ftz_actual_cargo(a.id) p where not posted
 union all
 select c.id,l.cargo_object_id,(l.metadata#>>'{control,receipt_id}')::uuid,l.metadata#>>'{control,receipt_number}',l.metadata#>>'{control,part_number}',l.metadata#>>'{control,description}',l.metadata#>>'{control,lot_number}',l.uom,l.quantity_delta,l.metadata#>>'{control,location_code}','INVENTORY','POSTED',true,true
 from public.ftz_inventory_ledger l left join public.cargo_units c on c.cargo_object_id=l.cargo_object_id and c.organization_id=a.organization_id
 where posted and l.admission_id=a.id and l.event_type='ADMISSION_POST'
 ),rec as materialized (
 select r.*,e.line_no,e.part_number expected_part,e.description expected_description,e.metadata->>'lot_number' expected_lot,p.part_number actual_part,p.description actual_description,p.lot_number actual_lot,p.receipt_number,p.cargo_id
 from public.ftz_admission_reconciliation r left join exp e on e.id=r.expected_cargo_id left join act p on p.cargo_object_id=r.cargo_object_id
 where r.admission_id=a.id and r.organization_id=a.organization_id
 ),totals as (
 select uom,sum(eq) expected,sum(aq) received,sum(mq) matched from (
 select upper(trim(uom)) uom,quantity eq,0::numeric aq,0::numeric mq from exp
 union all select upper(trim(uom)),0,quantity,0 from act
 union all select upper(trim(quantity_uom)),0,0,received_quantity from rec where resolution_status='MATCHED'
 ) x group by uom
 ),allrows as (
 select '' sort1,lpad(e.line_no::text,12,'0') sort2,e.id::text sort3,to_jsonb(e) row from exp e where p_view='expected'
 union all select coalesce(p.receipt_number,''),coalesce(p.part_number,''),p.cargo_object_id::text,to_jsonb(p) from act p where p_view='actual'
 union all select case when r.resolution_status='OPEN' then '0' else '1' end,lpad(coalesce(r.line_no,2147483647)::text,12,'0'),r.id::text,to_jsonb(r) from rec r where p_view='reconciliation'
 ),page as (select * from allrows order by sort1,sort2,sort3 offset greatest(0,coalesce(p_offset,0)) limit least(250,greatest(1,coalesce(p_limit,100))))
 select jsonb_build_object('rows',coalesce((select jsonb_agg(row order by case when p_view='expected' then '' else sort1 end,sort2,sort3) from page),'[]'),'total',(select count(*) from allrows),'posted',posted,'expected_count',(select count(*) from exp),'received_count',(select count(*) from act),'reconciliation_count',(select count(*) from rec),'open_variances',(select count(*) from rec where resolution_status='OPEN'),'unready_count',(select count(*) from act where not eligible or not zone_location),'units',coalesce((select jsonb_agg(to_jsonb(t) order by uom) from totals t),'[]')) into result;
 return result;
end $$;
revoke all on function public.nodara_ftz_admission_tally(uuid,text,int,int) from public,anon;
grant execute on function public.nodara_ftz_admission_tally(uuid,text,int,int) to authenticated;

-- Edit/delete a draft source line without losing the original import trace or retaining a stale tally.
create or replace function public.nodara_ftz_change_expected(p_admission_id uuid,p_expected_id uuid,p_row jsonb default null,p_delete boolean default false)
returns boolean language plpgsql security invoker set search_path='' as $$
declare a public.ftz_admissions%rowtype;e public.ftz_expected_cargo%rowtype;v_qty numeric;v_meta jsonb;v_uom text;
begin
 select * into a from public.ftz_admissions where id=p_admission_id for update;
 if not found or auth.uid() is null or not public.nodara_is_org_member(a.organization_id) then raise exception 'Admission access denied';end if;
 if a.admission_status in ('CLOSED','CANCELLED') or exists(select 1 from public.ftz_inventory_ledger where admission_id=a.id) then raise exception 'Posted or cancelled admission cannot be changed';end if;
 select * into e from public.ftz_expected_cargo where id=p_expected_id and admission_id=a.id and organization_id=a.organization_id for update;
 if not found then raise exception 'Expected line not found';end if;
 if p_delete then
  delete from public.ftz_admission_reconciliation where admission_id=a.id;
  delete from public.ftz_expected_cargo where id=e.id;
 else
  if jsonb_typeof(p_row) is distinct from 'object' or length(p_row::text)>30000 or (nullif(btrim(p_row->>'description'),'') is null and nullif(btrim(p_row->>'part_number'),'') is null) or coalesce(p_row->>'quantity','')!~'^[0-9]+(\.[0-9]+)?$' then raise exception 'Enter a description or part and positive quantity';end if;
  v_qty:=(p_row->>'quantity')::numeric;v_uom:=upper(btrim(coalesce(p_row->>'uom','')));v_meta:=public.nodara_ftz_value_details(p_row->'details',v_qty);
  if v_qty<=0 or v_qty>1000000000000 or v_uom!~'^[A-Z0-9][A-Z0-9 ._-]{0,15}$' or jsonb_typeof(v_meta)<>'object' then raise exception 'Invalid merchandise details';end if;
  if v_meta?'unit_value' and (coalesce(v_meta->>'unit_value','')!~'^[0-9]+(\.[0-9]+)?$' or coalesce(v_meta->>'currency','')!~'^[A-Z]{3}$') then raise exception 'Enter a valid value and currency';end if;
  if nullif(v_meta->>'zone_status','') is not null and (v_meta->>'zone_status' not in ('PF','NPF','ZR','DOMESTIC') or (a.requested_ftz_status is not null and a.requested_ftz_status<>v_meta->>'zone_status')) then raise exception 'Zone status differs from the admission';end if;
  delete from public.ftz_admission_reconciliation where admission_id=a.id;
  update public.ftz_expected_cargo set description=left(coalesce(nullif(btrim(p_row->>'description'),''),btrim(p_row->>'part_number')),500),part_number=left(nullif(btrim(p_row->>'part_number'),''),200),package_type=left(nullif(upper(btrim(p_row->>'package_type')),''),50),quantity=v_qty,uom=v_uom,metadata=v_meta||jsonb_build_object('import_request_id',e.metadata->'import_request_id','import_fingerprint',e.metadata->'import_fingerprint','source_row',e.metadata->'source_row'),updated_at=now() where id=e.id;
 end if;
 update public.ftz_admissions set admission_status=case when admission_status in ('RECONCILING','SUSPENSE') then 'RECEIVING' else admission_status end,updated_at=now(),updated_by=auth.uid() where id=a.id;
 perform public.nodara_ftz_record_event(a.id,case when p_delete then 'EXPECTED_LINE_REMOVED' else 'EXPECTED_LINE_CORRECTED' end,'Draft merchandise corrected','Previous reconciliation invalidated','EXPECTED_CARGO',e.id,jsonb_build_object('before',to_jsonb(e),'after',case when p_delete then null else p_row end));
 return true;
end $$;
revoke all on function public.nodara_ftz_change_expected(uuid,uuid,jsonb,boolean) from public,anon;
grant execute on function public.nodara_ftz_change_expected(uuid,uuid,jsonb,boolean) to authenticated;

