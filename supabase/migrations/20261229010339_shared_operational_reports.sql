-- Shared work evidence. Reports are independent of inventory movement and accounting custody.
create table public.operation_reports(
 id uuid primary key, organization_id uuid not null references public.organizations(id),
 context_type text not null check(context_type in ('WR','CARGO_RELEASE','SHIPMENT','CONSOLIDATION','FTZ_ADMISSION')),
 context_id uuid not null, kind text not null check(kind in ('VERIFICATION','REPACK','LOAD','INSPECTION','SERVICE_SUMMARY')),
 title text not null, status text not null default 'DRAFT' check(status in ('DRAFT','CONFIRMED')),
 payload jsonb not null default '{}', revision integer not null default 1, created_by uuid not null references auth.users(id),
 created_at timestamptz not null default now(), updated_at timestamptz not null default now(),
 confirmed_by uuid references auth.users(id), confirmed_at timestamptz
);
create index operation_reports_context on public.operation_reports(organization_id,context_type,context_id,updated_at desc);
create table public.operation_report_templates(
 id uuid primary key default gen_random_uuid(), organization_id uuid not null references public.organizations(id),
 name text not null, kind text not null check(kind in ('VERIFICATION','REPACK','LOAD','INSPECTION','SERVICE_SUMMARY')),
 config jsonb not null, created_by uuid not null references auth.users(id), updated_at timestamptz not null default now(),
 unique(organization_id,kind,name)
);
alter table public.operation_reports enable row level security;
alter table public.operation_report_templates enable row level security;
create policy operation_reports_select on public.operation_reports for select to authenticated using(public.nodara_is_org_member(organization_id));
create policy operation_templates_select on public.operation_report_templates for select to authenticated using(public.nodara_is_org_member(organization_id));
revoke all on public.operation_reports,public.operation_report_templates from public,anon,authenticated;
grant select on public.operation_reports,public.operation_report_templates to authenticated;

-- Only domain records belonging to the caller's organization can anchor reports or work logs.
create or replace function public.nodara_ops_context(p_type text,p_id uuid)
returns jsonb language plpgsql stable security invoker set search_path='' as $$
declare o uuid;c uuid;n text;s text;target text;
begin
 case p_type
 when 'WR' then select w.organization_id,j.customer_id,w.receipt_number,w.status::text into o,c,n,s from public.warehouse_receipts w left join public.jobs j on j.id=w.job_id and j.organization_id=w.organization_id where w.id=p_id;target:='WAREHOUSE_RECEIPT';
 when 'CARGO_RELEASE' then select organization_id,customer_id,release_number,status into o,c,n,s from public.cargo_releases where id=p_id;target:='CARGO_RELEASE';
 when 'SHIPMENT' then select organization_id,customer_id,shipment_number,status into o,c,n,s from public.shipments where id=p_id;target:='SHIPMENT';
 when 'CONSOLIDATION' then select organization_id,null::uuid,consolidation_number,status into o,c,n,s from public.consolidations where id=p_id;target:='CONSOLIDATION';
 when 'FTZ_ADMISSION' then select organization_id,customer_entity_id,admission_number,admission_status into o,c,n,s from public.ftz_admissions where id=p_id;target:='FTZ_ADMISSION';
 else raise exception 'Unsupported operational context';
 end case;
 if o is null or auth.uid() is null or not public.nodara_is_org_member(o) then raise exception 'Record access denied';end if;
 return jsonb_build_object('org',o,'customer',c,'reference',n,'status',s,'target_type',target);
end $$;
revoke all on function public.nodara_ops_context(text,uuid) from public,anon;
grant execute on function public.nodara_ops_context(text,uuid) to authenticated;

-- Snapshot inventory-control lines, not outer packages or nested equivalents. Reject ambiguous receipt structures.
create or replace function public.nodara_ops_wr_snapshot(p_wr_id uuid)
returns jsonb language plpgsql stable security invoker set search_path='' as $$
declare w public.warehouse_receipts;v jsonb;bad int;n int;
begin
 perform public.nodara_ops_context('WR',p_wr_id);
 select * into w from public.warehouse_receipts where id=p_wr_id;
 if (select count(*) from public.warehouse_receipts where organization_id=w.organization_id and job_id=w.job_id)>1 then raise exception 'This job contains multiple receipts. Use a separately validated physical count sheet.';end if;
 with recursive base as materialized (select * from public.cargo_units c where c.organization_id=w.organization_id and c.job_id=w.job_id and coalesce(c.metadata->>'editor_draft','false')<>'true' and (c.processing_status='processed' or c.status::text='received') and c.quantity>0),
 tree as (
 select b.*, array[b.id] path, false controlled, case when upper(b.package_type)='PALLET' then coalesce(nullif(b.metadata->>'import_source_id',''),b.handling_unit_code,b.description) else null end pallet
 from base b where b.parent_id is null
 union all
 select b.*,t.path||b.id,t.controlled or t.metadata->>'inventory_control_level'='INVENTORY',coalesce(t.pallet,case when upper(b.package_type)='PALLET' then coalesce(nullif(b.metadata->>'import_source_id',''),b.handling_unit_code,b.description) end)
 from base b join tree t on b.parent_id=t.id where not b.id=any(t.path)
 ),counts as (select count(*) filter(where coalesce(metadata->>'inventory_control_level','') not in ('PACKAGING','INVENTORY') or (controlled and metadata->>'inventory_control_level'='INVENTORY')) bad,count(*) total from tree)
 select (select counts.bad+(select count(*) from base)-counts.total from counts),
 coalesce(jsonb_agg(jsonb_build_object('id',id,'sku',sku,'part_number',part_number,'description',description,'lot',lot_number,'serial',serial_number,'po',metadata#>>'{wr_details,commercial,po}','so',metadata#>>'{wr_details,commercial,so}','invoice',metadata#>>'{wr_details,commercial,invoice}','pallet',pallet,'quantity',quantity,'uom',uom,'package_type',package_type,'condition','OK','note','') order by id) filter(where metadata->>'inventory_control_level'='INVENTORY' and not controlled),'[]') into bad,v from tree;
 select count(*) into n from public.cargo_units where organization_id=w.organization_id and job_id=w.job_id and (metadata->>'editor_draft'='true' or processing_status is distinct from 'processed' and status::text<>'received');
 if bad>0 or n>0 then raise exception 'Receipt has unclassified, overlapping, orphaned or unfinished cargo; review the packing structure or use a verified manual count.';end if;
 if jsonb_array_length(v)>1000 then raise exception 'This receipt exceeds 1,000 control lines. Use separate verified schedules.';end if;
 return jsonb_build_object('rows',v,'completed',w.completed_at is not null,'snapshot_at',now());
end $$;
revoke all on function public.nodara_ops_wr_snapshot(uuid) from public,anon;
grant execute on function public.nodara_ops_wr_snapshot(uuid) to authenticated;

-- Always group quantities by UOM; unknown required keys cannot silently match.
create or replace function public.nodara_ops_compare(p_expected jsonb,p_actual jsonb,p_keys text[])
returns jsonb language plpgsql immutable security invoker set search_path='' as $$
declare v jsonb;
begin
 if coalesce(cardinality(p_keys),0) not between 1 and 7 or exists(select 1 from unnest(p_keys) k where k not in ('item','sku','part_number','description','po','so','invoice','pallet','lot','serial')) then raise exception 'Choose valid comparison fields';end if;
 with input as (
 select 'E' side,x,ord from jsonb_array_elements(p_expected) with ordinality a(x,ord)
 union all select 'A',x,ord from jsonb_array_elements(p_actual) with ordinality a(x,ord)
 ), prepared as (
 select side,x,ord,upper(btrim(coalesce(x->>'uom',''))) unit, (x->>'quantity')::numeric qty,
 (select jsonb_agg(upper(btrim(coalesce(case when k='item' then coalesce(nullif(x->>'sku',''),nullif(x->>'part_number',''),nullif(x->>'description','')) else x->>k end,''))) order by pos) from unnest(p_keys) with ordinality u(k,pos)) dims
 from input
 ), keyed as (
 select *,exists(select 1 from jsonb_array_elements_text(dims) d where d='') missing,
 case when unit='' or exists(select 1 from jsonb_array_elements_text(dims) d where d='') then jsonb_build_array(dims,unit,side,ord) else jsonb_build_array(dims,unit) end key
 from prepared
 ),totals as (
 select key,dims,unit,bool_or(missing or unit='') missing,coalesce(sum(qty) filter(where side='E'),0) expected,coalesce(sum(qty) filter(where side='A'),0) actual,
 count(*) filter(where side='E') expected_lines,count(*) filter(where side='A') actual_lines,
 count(*) filter(where side='A' and coalesce(x->>'condition','OK')<>'OK') condition_exceptions,
 string_agg(distinct nullif(x->>'note',''),'; ') notes
 from keyed group by key,dims,unit
 )
 select coalesce(jsonb_agg(jsonb_build_object('dimensions',dims,'uom',unit,'expected',expected,'actual',actual,'variance',actual-expected,'expected_lines',expected_lines,'actual_lines',actual_lines,'condition_exceptions',condition_exceptions,'notes',notes,'status',case when missing then 'UNMAPPED' when actual>expected then 'OVERAGE' when actual<expected then 'SHORTAGE' when condition_exceptions>0 then 'EXCEPTION' else 'MATCHED' end) order by dims,unit,key),'[]') into v from totals;
 return v;
end $$;
revoke all on function public.nodara_ops_compare(jsonb,jsonb,text[]) from public,anon;
grant execute on function public.nodara_ops_compare(jsonb,jsonb,text[]) to authenticated;

create or replace function public.nodara_ops_save_template(p_org uuid,p_kind text,p_name text,p_config jsonb)
returns uuid language plpgsql security definer set search_path='' as $$
declare v uuid;
begin
 if auth.uid() is null or not public.nodara_is_org_member(p_org) or nullif(btrim(p_name),'') is null or length(p_name)>120 or jsonb_typeof(p_config) is distinct from 'object' or octet_length(p_config::text)>50000 then raise exception 'Invalid template';end if;
 -- only reusable mapping/presentation configuration, never actual counts or transaction evidence
 p_config:=jsonb_build_object('groups',p_config->'groups','columns',p_config->'columns','mapping',p_config->'mapping','title',left(coalesce(p_config->>'title',''),120),'instructions',left(coalesce(p_config->>'instructions',''),1500));
 insert into public.operation_report_templates(organization_id,kind,name,config,created_by) values(p_org,p_kind,btrim(p_name),p_config,auth.uid())
 on conflict(organization_id,kind,name) do update set config=excluded.config,updated_at=now() returning id into v;
 return v;
end $$;
revoke all on function public.nodara_ops_save_template(uuid,text,text,jsonb) from public,anon;
grant execute on function public.nodara_ops_save_template(uuid,text,text,jsonb) to authenticated;

-- Report is saved in same transaction as optional counted stock import. Only an EMPTY open non-FTZ receipt can be populated here.
create or replace function public.nodara_ops_save_report(p_type text,p_context uuid,p_id uuid,p_version int,p_kind text,p_title text,p_payload jsonb,p_confirm boolean default false,p_create_stock boolean default false)
returns jsonb language plpgsql security definer set search_path='' as $$
declare ctx jsonb;o uuid;r public.operation_reports;w public.warehouse_receipts;p jsonb;actual jsonb;expected jsonb;keys text[];x jsonb;d text;qty numeric;idx int:=0;rows jsonb:='[]';parents jsonb:='{}';pallet text;k text;pk text;v jsonb;sid text;result jsonb;mode text;
begin
 ctx:=public.nodara_ops_context(p_type,p_context);o:=(ctx->>'org')::uuid;
 if p_id is null or nullif(btrim(p_title),'') is null or length(p_title)>160 or jsonb_typeof(p_payload) is distinct from 'object' or octet_length(p_payload::text)>2000000 then raise exception 'Invalid report';end if;
 if upper(ctx->>'status') in ('CANCELLED','CANCELED') then raise exception 'Cancelled record';end if;
 perform pg_advisory_xact_lock(hashtextextended(p_id::text,0));
 select * into r from public.operation_reports where id=p_id for update;
 if r.id is not null and (r.organization_id<>o or r.context_type<>p_type or r.context_id<>p_context or r.kind<>p_kind) then raise exception 'Report access denied';end if;
 if r.id is not null and r.status='CONFIRMED' then
  if p_confirm and r.payload->>'submission_fingerprint'=md5(p_payload::text||p_title||p_create_stock::text) then return to_jsonb(r)||jsonb_build_object('retried',true);end if;
  raise exception 'Confirmed reports are immutable. Create a new report for corrections.';
 end if;
 if (r.id is null and p_version is not null) or (r.id is not null and r.revision is distinct from p_version) then raise exception 'Report changed; reopen the current version';end if;
 p:=p_payload-'comparison'-'stock_import'-'submission_fingerprint';
 -- Only real files attached to this exact transaction qualify as evidence.
 for d in select jsonb_array_elements_text(coalesce(p->'evidence','[]')) union select jsonb_array_elements_text(coalesce(p->'sources','[]')) loop
  if not exists(select 1 from public.documents doc where doc.id=d::uuid and doc.organization_id=o and doc.is_current and upper(doc.status)='ACTIVE' and split_part(doc.storage_path,'/',1)=o::text and exists(select 1 from storage.objects so where so.bucket_id='nodara-documents' and so.name=doc.storage_path) and ((p_type='WR' and doc.warehouse_receipt_id=p_context) or exists(select 1 from public.document_links l where l.organization_id=o and l.document_id=doc.id and l.context_type=p_type and l.context_id=p_context))) then raise exception 'Source/evidence file is not attached or active on this transaction';end if;
 end loop;
 if p_kind='VERIFICATION' then
  expected:=coalesce(p->'expected','[]');actual:=coalesce(p->'actual','[]');mode:=coalesce(p->>'mode','MANUAL');
  if mode not in ('MANUAL','WR','DOCUMENT') then raise exception 'Invalid count source';end if;
  if mode='WR' then
   if p_type<>'WR' then raise exception 'WR snapshot requires a receipt';end if;
   v:=public.nodara_ops_wr_snapshot(p_context);if p_confirm and actual is distinct from v->'rows' then raise exception 'Current WR cargo changed. Refresh and recheck the count.';end if;actual:=v->'rows';p:=p||jsonb_build_object('actual',actual,'actual_snapshot',v-'rows');
  end if;
  if jsonb_typeof(expected)<>'array' or jsonb_typeof(actual)<>'array' or jsonb_array_length(expected)>1000 or jsonb_array_length(actual)>1000 then raise exception 'Maximum 1,000 lines per schedule';end if;
  keys:=array(select jsonb_array_elements_text(coalesce(p->'groups','["item"]')));
  if p_confirm then
   if jsonb_array_length(expected)=0 or jsonb_array_length(actual)=0 or p->>'coverage_confirmed' is distinct from 'true' then raise exception 'Confirm complete actual coverage (including explicit zero counts) and review both schedules';end if;
   for x in select value from jsonb_array_elements(expected) union all select value from jsonb_array_elements(actual) loop
    qty:=nullif(x->>'quantity','')::numeric;
    if qty is null or qty::text in ('NaN','Infinity','-Infinity') or qty<0 or qty>1000000000 or coalesce(x->>'uom','') !~ '^[A-Za-z0-9][A-Za-z0-9 ._/-]{0,29}$' or coalesce(nullif(btrim(x->>'sku'),''),nullif(btrim(x->>'part_number'),''),nullif(btrim(x->>'description'),'')) is null then raise exception 'Every line requires an identifier, explicit quantity and UOM';end if;
   end loop;
   p:=p||jsonb_build_object('comparison',public.nodara_ops_compare(expected,actual,keys));
  end if;
  if p_create_stock then
   if not p_confirm or mode<>'MANUAL' or p_type<>'WR' then raise exception 'Only a confirmed physical manual count can create WR cargo';end if;
   select * into w from public.warehouse_receipts where id=p_context and organization_id=o for update;
   if w.completed_at is not null or lower(w.status::text) in ('completed','closed','cancelled','canceled') or exists(select 1 from public.cargo_units where job_id=w.job_id and organization_id=o) or exists(select 1 from public.ftz_admission_receipts where warehouse_receipt_id=w.id) or w.expected_source_type='FTZ_ADMISSION' then raise exception 'Use the existing cargo or the FTZ count workflow; stock generation needs an empty open non-FTZ receipt';end if;
   for x in select value from jsonb_array_elements(actual) loop
    qty:=(x->>'quantity')::numeric;if qty=0 then continue;end if;idx:=idx+1;k:='count-'||idx;pallet:=nullif(btrim(x->>'pallet'),'');pk:=null;
    if pallet is not null then
     if not(parents?pallet) then pk:='pallet-'||idx;parents:=parents||jsonb_build_object(pallet,pk);rows:=rows||jsonb_build_array(jsonb_build_object('key',pk,'source_id',left(pallet,200),'role','PACKAGING','package_type','PALLET','quantity',1,'uom','PLT','description',pallet,'source_row',idx));else pk:=parents->>pallet;end if;
    end if;
    rows:=rows||jsonb_build_array(jsonb_build_object('key',k,'parent_key',pk,'source_row',idx,'source_id',left(coalesce(x->>'id',k),200),'role','INVENTORY','package_type',upper(coalesce(nullif(x->>'package_type',''),'PIECE')),'quantity',qty,'uom',upper(x->>'uom'),'sku',x->>'sku','part_number',x->>'part_number','description',x->>'description','lot',x->>'lot','serial',x->>'serial','details',jsonb_build_object('commercial',jsonb_build_object('po',x->>'po','so',x->>'so','invoice',x->>'invoice'),'notes',jsonb_build_object('text',concat_ws(' · ',nullif(x->>'condition','OK'),nullif(x->>'note',''))))));
   end loop;
   if jsonb_array_length(rows)=0 then raise exception 'All counts are zero. Save the discrepancy report without creating cargo.';end if;
   result:=public.nodara_wr_import_cargo(w.id,p_id,rows,'match','Physical verification report',false);
   if result->>'duplicate'='true' then raise exception 'Physical cargo already exists';end if;
   p:=p||jsonb_build_object('stock_import',result);
  end if;
 elsif p_create_stock then raise exception 'This report does not move inventory';
 end if;
 if p_confirm and p_kind in ('REPACK','LOAD') then
  if jsonb_typeof(coalesce(p->'rows','[]'))<>'array' or jsonb_array_length(coalesce(p->'rows','[]'))=0 or jsonb_array_length(p->'rows')>1000 then raise exception 'Record at least one actual work line (max 1,000)';end if;
  for x in select value from jsonb_array_elements(p->'rows') loop
   qty:=nullif(x->>'quantity','')::numeric;
   if qty is null or qty::text in ('NaN','Infinity','-Infinity') or qty<=0 or qty>1000000000 or coalesce(x->>'uom','') !~ '^[A-Za-z0-9][A-Za-z0-9 ._/-]{0,29}$' then raise exception 'Work lines require positive quantities and UOM';end if;
   if p_kind='LOAD' and coalesce(nullif(btrim(x->>'container'),''),nullif(btrim(p->>'container'),'')) is null then raise exception 'Record the equipment/container number for each load line or report';end if;
  end loop;
 end if;
 if p_kind='SERVICE_SUMMARY' then
  select coalesce(jsonb_agg(to_jsonb(z) order by z.created_at),'[]') into v from (select id,request_number,service_id,metadata,instructions,status,commercial_disposition,completed_quantity,completed_unit,completed_at,estimated_rate,currency,charge_id,completion_evidence,created_at from public.service_requests where organization_id=o and target_type=ctx->>'target_type' and target_id=p_context and completed_quantity is not null and status not in ('CANCELLED','DECLINED')) z;
  p:=p||jsonb_build_object('services',v);
 end if;
 p:=p||jsonb_build_object('context_reference',ctx->>'reference','submission_fingerprint',md5(p_payload::text||p_title||p_create_stock::text));
 insert into public.operation_reports(id,organization_id,context_type,context_id,kind,title,status,payload,created_by,confirmed_by,confirmed_at)
 values(p_id,o,p_type,p_context,p_kind,btrim(p_title),case when p_confirm then 'CONFIRMED' else 'DRAFT' end,p,auth.uid(),case when p_confirm then auth.uid() end,case when p_confirm then now() end)
 on conflict(id) do update set title=excluded.title,status=excluded.status,payload=excluded.payload,revision=operation_reports.revision+1,updated_at=now(),confirmed_by=excluded.confirmed_by,confirmed_at=excluded.confirmed_at
 returning * into r;
 return to_jsonb(r);
end $$;
revoke all on function public.nodara_ops_save_report(text,uuid,uuid,int,text,text,jsonb,boolean,boolean) from public,anon;
grant execute on function public.nodara_ops_save_report(text,uuid,uuid,int,text,text,jsonb,boolean,boolean) to authenticated;

-- Record actual services and supplies against the existing service-request and charge model.
-- This RPC records performance and a pending pricing decision rather than automatically invoicing.
create or replace function public.nodara_ops_log_service(p_type text,p_context uuid,p_id uuid,p_data jsonb)
returns jsonb language plpgsql security definer set search_path='' as $$
declare ctx jsonb;o uuid;r public.service_requests;sid uuid;q numeric;rate numeric;unit text;disposition text;name text;currency text;ev text;performed timestamptz;
begin
 ctx:=public.nodara_ops_context(p_type,p_context);o:=(ctx->>'org')::uuid;
 if p_id is null or jsonb_typeof(p_data) is distinct from 'object' or octet_length(p_data::text)>50000 or upper(ctx->>'status') in ('CANCELLED','CANCELED') then raise exception 'Invalid service log';end if;
 perform pg_advisory_xact_lock(hashtextextended(p_id::text,0));
 select * into r from public.service_requests where id=p_id;
 if r.id is not null then if r.organization_id=o and r.target_id=p_context and r.target_type=ctx->>'target_type' and r.metadata->>'work_fingerprint'=md5(p_data::text) then return to_jsonb(r)||jsonb_build_object('retried',true);end if;raise exception 'Service request ID already used';end if;
 sid:=nullif(p_data->>'service_id','')::uuid;q:=nullif(p_data->>'quantity','')::numeric;rate:=nullif(p_data->>'rate','')::numeric;unit:=upper(btrim(coalesce(p_data->>'unit','')));disposition:=coalesce(p_data->>'disposition','PENDING');name:=nullif(btrim(p_data->>'name'),'');currency:=upper(coalesce(p_data->>'currency','USD'));performed:=coalesce(nullif(p_data->>'performed_at','')::timestamptz,now());
 if q is null or q::text in ('NaN','Infinity','-Infinity') or q<=0 or q>1000000000 or unit !~ '^[A-Z0-9][A-Z0-9 ._/-]{0,29}$' or currency !~ '^[A-Z]{3}$' or performed>now()+interval '5 minutes' or (rate is not null and (rate<0 or rate::text in ('NaN','Infinity','-Infinity') or rate>1000000000)) or disposition not in ('PENDING','BILLABLE','INCLUDED','NO_CHARGE') then raise exception 'Invalid actual service quantities, rate or disposition';end if;
 if sid is not null then select c.name into name from public.service_catalog c where c.id=sid and c.organization_id=o and c.active;if not found then raise exception 'Service is not available in this organization';end if;end if;
 if name is null or length(name)>160 then raise exception 'Name the performed service';end if;
 if disposition='BILLABLE' and (sid is null or rate is null) then raise exception 'Billable work requires a catalog service and approved rate. Use pricing pending instead.';end if;
 for ev in select jsonb_array_elements_text(coalesce(p_data->'evidence','[]')) loop
  if not exists(select 1 from public.documents d where d.id=ev::uuid and d.organization_id=o and d.is_current and upper(d.status)='ACTIVE' and split_part(d.storage_path,'/',1)=o::text and exists(select 1 from storage.objects so where so.bucket_id='nodara-documents' and so.name=d.storage_path) and ((p_type='WR' and d.warehouse_receipt_id=p_context) or exists(select 1 from public.document_links l where l.organization_id=o and l.document_id=d.id and l.context_type=p_type and l.context_id=p_context))) then raise exception 'Work evidence must be attached to this transaction';end if;
 end loop;
 insert into public.service_requests(id,organization_id,request_number,customer_id,service_id,target_type,target_id,requested_by_type,requested_by,instructions,status,commercial_disposition,estimated_quantity,estimated_unit,estimated_rate,estimated_amount,currency,completed_quantity,completed_unit,completed_at,completion_evidence,metadata)
 values(p_id,o,'SR-'||upper(substr(replace(p_id::text,'-',''),1,16)),nullif(ctx->>'customer','')::uuid,sid,ctx->>'target_type',p_context,'EMPLOYEE',auth.uid(),left(coalesce(p_data->>'notes',''),4000),case when disposition='PENDING' then 'PRICING_REQUIRED' when disposition='BILLABLE' then 'APPROVED' else 'COMPLETED' end,disposition,q,unit,rate,case when rate is not null then q*rate end,currency,q,unit,performed,coalesce(p_data->'evidence','[]'),jsonb_build_object('service_name',name,'performed_by',auth.uid(),'performed_at',performed,'handling_unit_reference',left(coalesce(p_data->>'cargo_ref',''),250),'materials',left(coalesce(p_data->>'materials',''),2000),'work_fingerprint',md5(p_data::text),'source','OPERATIONS_WORK_LOG')) returning * into r;
 return to_jsonb(r);
end $$;
revoke all on function public.nodara_ops_log_service(text,uuid,uuid,jsonb) from public,anon;
grant execute on function public.nodara_ops_log_service(text,uuid,uuid,jsonb) to authenticated;

create or replace function public.nodara_ops_price_work(p_type text,p_context uuid,p_id uuid,p_service uuid,p_rate numeric,p_currency text,p_disposition text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare ctx jsonb;o uuid;r public.service_requests;performed timestamptz;nm text;
begin
 ctx:=public.nodara_ops_context(p_type,p_context);o:=(ctx->>'org')::uuid;
 if upper(ctx->>'status') in ('CANCELLED','CANCELED') then raise exception 'Cancelled transaction';end if;
 select * into r from public.service_requests where id=p_id and organization_id=o and target_id=p_context and target_type=ctx->>'target_type' for update;
 if r.id is null or r.metadata->>'source' is distinct from 'OPERATIONS_WORK_LOG' or r.completed_quantity is null or r.status in ('CANCELLED','DECLINED') then raise exception 'Performed work is unavailable';end if;
 if r.charge_id is not null then return to_jsonb(r)||jsonb_build_object('retried',true);end if;
 if r.status='COMPLETED' then raise exception 'Work has been finalized. Use an authorized accounting correction.';end if;
 if p_disposition not in ('BILLABLE','INCLUDED','NO_CHARGE') or p_currency !~ '^[A-Z]{3}$' or (p_rate is not null and (p_rate<0 or p_rate>1000000000 or p_rate::text in ('NaN','Infinity','-Infinity'))) then raise exception 'Invalid commercial decision';end if;
 if p_service is not null then select name into nm from public.service_catalog where id=p_service and organization_id=o and active;if not found then raise exception 'Service not available';end if;end if;
 if p_disposition='BILLABLE' and (p_service is null or p_rate is null) then raise exception 'Choose a catalog service and approved rate';end if;
 performed:=r.completed_at;
 update public.service_requests set service_id=p_service,commercial_disposition=p_disposition,estimated_rate=p_rate,estimated_amount=case when p_disposition='BILLABLE' then completed_quantity*p_rate else 0 end,currency=p_currency,status='APPROVED',metadata=metadata||jsonb_build_object('service_name',coalesce(nm,metadata->>'service_name'),'pricing_confirmed_by',auth.uid(),'pricing_confirmed_at',now()) where id=r.id;
 r:=public.nodara_complete_service_request(r.id,r.completed_quantity,r.completed_unit,r.completion_evidence);
 update public.service_requests set completed_at=performed where id=r.id returning * into r;
 if r.charge_id is not null then update public.operational_charges set performed_at=performed where id=r.charge_id and organization_id=o;end if;
 return to_jsonb(r);
end $$;
revoke all on function public.nodara_ops_price_work(text,uuid,uuid,uuid,numeric,text,text) from public,anon;
grant execute on function public.nodara_ops_price_work(text,uuid,uuid,uuid,numeric,text,text) to authenticated;
