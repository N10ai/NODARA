-- FTZ operator count sheets: inventory is created only from explicitly confirmed physical count.
create table public.ftz_count_batches(
 id uuid primary key, organization_id uuid not null references public.organizations(id), admission_id uuid not null references public.ftz_admissions(id),
 warehouse_receipt_id uuid not null references public.warehouse_receipts(id), fingerprint text not null, result jsonb not null default '{}',
 counted_by uuid not null references auth.users(id), counted_at timestamptz not null default now()
);
create table public.ftz_count_lines(
 id uuid primary key default gen_random_uuid(), organization_id uuid not null references public.organizations(id),
 admission_id uuid not null references public.ftz_admissions(id), warehouse_receipt_id uuid not null references public.warehouse_receipts(id),
 batch_id uuid not null references public.ftz_count_batches(id), expected_line_id uuid not null, expected_snapshot jsonb not null,
 counted_quantity numeric not null check(counted_quantity>=0 and counted_quantity::text not in ('NaN','Infinity','-Infinity')),
 uom text not null, condition text not null check(condition in ('OK','DAMAGE','OTHER')), note text,
 cargo_unit_id uuid, counted_by uuid not null references auth.users(id), counted_at timestamptz not null default now(),
 unique(warehouse_receipt_id,expected_line_id)
);
create index ftz_count_line_admission on public.ftz_count_lines(admission_id,expected_line_id,warehouse_receipt_id);
alter table public.ftz_count_batches enable row level security;
alter table public.ftz_count_lines enable row level security;
create policy ftz_count_batches_read on public.ftz_count_batches for select to authenticated using(public.nodara_is_org_member(organization_id));
create policy ftz_count_lines_read on public.ftz_count_lines for select to authenticated using(public.nodara_is_org_member(organization_id));
revoke all on public.ftz_count_batches,public.ftz_count_lines from public,anon,authenticated;
grant select on public.ftz_count_batches,public.ftz_count_lines to authenticated;

create or replace function public.nodara_ftz_prepare_count(p_admission_id uuid,p_request_id uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare a public.ftz_admissions;w public.warehouse_receipts;v jsonb;n integer;
begin
 select * into a from public.ftz_admissions where id=p_admission_id for update;
 if not found or auth.uid() is null or not public.nodara_is_org_member(a.organization_id) then raise exception 'Admission access denied';end if;
 if a.admission_status in ('CLOSED','CANCELLED') or exists(select 1 from public.ftz_inventory_ledger where admission_id=a.id) then raise exception 'Admission is locked';end if;
 if a.customer_entity_id is null then raise exception 'Choose the admission customer before starting a warehouse count';end if;
 if not exists(select 1 from public.ftz_expected_cargo where admission_id=a.id) then raise exception 'Import expected merchandise first';end if;
 select count(*) into n from public.ftz_admission_receipts ar join public.warehouse_receipts wr on wr.id=ar.warehouse_receipt_id where ar.admission_id=a.id and wr.completed_at is null and wr.status::text not in ('completed','cancelled','closed');
 if n>1 then raise exception 'More than one open WR exists. Choose the specific receipt from Tally-in.';end if;
 if n=1 then
  select wr.* into w from public.ftz_admission_receipts ar join public.warehouse_receipts wr on wr.id=ar.warehouse_receipt_id where ar.admission_id=a.id and wr.completed_at is null and wr.status::text not in ('completed','cancelled','closed');
  return jsonb_build_object('warehouse_receipt_id',w.id,'receipt_number',w.receipt_number,'existing',true);
 end if;
 v:=public.nodara_start_receiving(a.organization_id,p_request_id,'FTZ_ADMISSION',a.admission_number,null,a.id,jsonb_build_object('source','FTZ_COUNT','admission_id',a.id));
 select * into w from public.warehouse_receipts where id=(v->>'warehouse_receipt_id')::uuid and organization_id=a.organization_id for update;
 if not found or w.completed_at is not null or not exists(select 1 from public.ftz_admission_receipts ar where ar.admission_id=a.id and ar.warehouse_receipt_id=w.id) then raise exception 'Count request is no longer available';end if;
 update public.jobs set customer_id=a.customer_entity_id where id=w.job_id and organization_id=a.organization_id;
 update public.warehouse_receipts set expected_source_type='FTZ_ADMISSION',expected_source_id=a.id,identification_status='identified' where id=w.id;
 insert into public.warehouse_receipt_parties(organization_id,warehouse_receipt_id,role,entity_id,display_name)
 select a.organization_id,w.id,'customer',e.id,e.name from public.entities e where e.id=a.customer_entity_id and e.organization_id=a.organization_id
 on conflict(warehouse_receipt_id,role) do nothing;
 insert into public.warehouse_receipt_parties(organization_id,warehouse_receipt_id,role,entity_id,display_name)
 select a.organization_id,w.id,'carrier',e.id,e.name from public.entities e where e.id=a.carrier_entity_id and e.organization_id=a.organization_id
 on conflict(warehouse_receipt_id,role) do nothing;
 return v;
end $$;

create or replace function public.nodara_ftz_count_page(p_admission_id uuid,p_wr_id uuid,p_query text default null,p_offset int default 0,p_limit int default 100)
returns jsonb language plpgsql stable security invoker set search_path='' as $$
declare a public.ftz_admissions;w public.warehouse_receipts;v jsonb;lim int:=least(greatest(coalesce(p_limit,100),1),250);
begin
 select * into a from public.ftz_admissions where id=p_admission_id;
 select * into w from public.warehouse_receipts where id=p_wr_id and organization_id=a.organization_id;
 if a.id is null or w.id is null or not public.nodara_is_org_member(a.organization_id) or not exists(select 1 from public.ftz_admission_receipts ar where ar.admission_id=a.id and ar.warehouse_receipt_id=w.id) then raise exception 'Admission or receipt access denied';end if;
 with base as (
 select e.id,e.line_no,e.part_number,e.description,e.package_type,e.quantity,e.uom,e.updated_at,e.metadata->>'lot_number' lot_number,e.metadata->>'serial_number' serial_number,
 coalesce((select sum(c.counted_quantity) from public.ftz_count_lines c where c.admission_id=a.id and c.expected_line_id=e.id and c.warehouse_receipt_id<>w.id),0) prior_count,
 c.counted_quantity counted_here,c.condition,c.note,c.counted_at
 from public.ftz_expected_cargo e left join public.ftz_count_lines c on c.warehouse_receipt_id=w.id and c.expected_line_id=e.id
 where e.admission_id=a.id and (nullif(btrim(p_query),'') is null or concat_ws(' ',e.line_no::text,e.part_number,e.description,e.metadata->>'lot_number',e.metadata->>'serial_number') ilike '%'||btrim(p_query)||'%')
 ), pg as (select * from base order by line_no,id offset greatest(coalesce(p_offset,0),0) limit lim)
 select jsonb_build_object('rows',coalesce((select jsonb_agg(to_jsonb(pg) order by line_no,id) from pg),'[]'),'total',(select count(*) from base),'counted',(select count(*) from public.ftz_count_lines where admission_id=a.id and warehouse_receipt_id=w.id),'receipt_number',w.receipt_number,'locked',w.completed_at is not null or w.status::text in ('completed','cancelled','closed') or a.admission_status in ('CLOSED','CANCELLED')) into v;
 return v;
end $$;

create or replace function public.nodara_ftz_submit_count(p_admission_id uuid,p_wr_id uuid,p_request_id uuid,p_rows jsonb,p_item_mode text default 'match')
returns jsonb language plpgsql security definer set search_path='' as $$
declare a public.ftz_admissions;w public.warehouse_receipts;e public.ftz_expected_cargo;b public.ftz_count_batches;x jsonb;
 qty numeric;cond text;note text;part text;descv text;pack text;md jsonb;dt jsonb;rows jsonb:='[]';ids uuid[]:='{}';r jsonb;roots jsonb;v_cargo uuid;n int:=0;i int:=0;finger text;cust uuid;
begin
 select * into a from public.ftz_admissions where id=p_admission_id for update;
 if a.id is null or auth.uid() is null or not public.nodara_is_org_member(a.organization_id) then raise exception 'Admission access denied';end if;
 select * into w from public.warehouse_receipts where id=p_wr_id and organization_id=a.organization_id for update;
 if w.id is null or not exists(select 1 from public.ftz_admission_receipts ar where ar.admission_id=a.id and ar.warehouse_receipt_id=w.id) then raise exception 'Choose a linked warehouse receipt';end if;
 if p_request_id is null or p_item_mode is null or jsonb_typeof(p_rows) is distinct from 'array' or jsonb_array_length(p_rows) not between 1 and 1000 or octet_length(p_rows::text)>2*1024*1024 or p_item_mode not in ('match','one_time','create') then raise exception 'Submit 1–1,000 valid counted lines';end if;
 finger:=pg_catalog.md5(p_rows::text||'|'||p_item_mode);
 select * into b from public.ftz_count_batches where id=p_request_id;
 if found then
  if b.organization_id<>a.organization_id or b.admission_id<>a.id or b.warehouse_receipt_id<>w.id or b.fingerprint<>finger then raise exception 'Count request was already used';end if;
  return b.result||jsonb_build_object('retried',true);
 end if;
 if a.admission_status in ('CLOSED','CANCELLED') or exists(select 1 from public.ftz_inventory_ledger where admission_id=a.id) or w.completed_at is not null or w.status::text in ('completed','cancelled','closed') then raise exception 'Count is locked';end if;
 if a.customer_entity_id is null then raise exception 'Save the admission customer before counting';end if;
 select customer_id into cust from public.jobs where id=w.job_id and organization_id=a.organization_id;
 if cust is not null and cust<>a.customer_entity_id then raise exception 'WR customer differs from admission';end if;
 update public.jobs set customer_id=a.customer_entity_id where id=w.job_id and organization_id=a.organization_id and customer_id is null;
 insert into public.warehouse_receipt_parties(organization_id,warehouse_receipt_id,role,entity_id,display_name)
 select a.organization_id,w.id,'customer',ent.id,ent.name from public.entities ent where ent.id=a.customer_entity_id and ent.organization_id=a.organization_id on conflict(warehouse_receipt_id,role) do nothing;
 if exists(select 1 from jsonb_array_elements(p_rows) j(v) group by j.v->>'expected_id' having count(*)>1) then raise exception 'Duplicate count lines';end if;
 insert into public.ftz_count_batches(id,organization_id,admission_id,warehouse_receipt_id,fingerprint,counted_by) values(p_request_id,a.organization_id,a.id,w.id,finger,auth.uid());
 for x in select value from jsonb_array_elements(p_rows) loop
  select * into e from public.ftz_expected_cargo where id=(x->>'expected_id')::uuid and admission_id=a.id and organization_id=a.organization_id for update;
  if not found or (x->>'version')::timestamptz is distinct from e.updated_at then raise exception 'Expected merchandise changed. Reload the count sheet';end if;
  if exists(select 1 from public.ftz_count_lines c where c.warehouse_receipt_id=w.id and c.expected_line_id=e.id) then raise exception 'Line % was already counted on this WR. Correct the physical line in the WR or use a separate receipt for another arrival.',e.line_no;end if;
  if coalesce(x->>'quantity','')!~'^[0-9]+(\.[0-9]+)?$' then raise exception 'Enter an actual count (including 0) for line %',e.line_no;end if;
  qty:=(x->>'quantity')::numeric;
  if qty>1000000000 then raise exception 'Count exceeds supported quantity';end if;
  cond:=upper(coalesce(x->>'condition','OK'));note:=nullif(btrim(x->>'note'),'');
  if cond not in ('OK','DAMAGE','OTHER') or length(coalesce(note,''))>2000 or (cond<>'OK' and note is null) then raise exception 'Add an exception note for line %',e.line_no;end if;
  -- Do not silently duplicate an already-manually-entered product on this WR.
  if qty>0 and exists(select 1 from public.cargo_units c where c.organization_id=a.organization_id and c.job_id=w.job_id and coalesce(c.metadata->>'inventory_control_level','INVENTORY')='INVENTORY' and public.nodara_ftz_match_key(coalesce(nullif(c.part_number,''),c.sku),c.description,c.uom)=public.nodara_ftz_match_key(e.part_number,e.description,e.uom) and coalesce(upper(trim(c.lot_number)),'')=coalesce(upper(trim(e.metadata->>'lot_number')),'') and not exists(select 1 from public.ftz_count_lines cl where cl.cargo_unit_id=c.id)) then raise exception 'Line % is already represented by manually entered WR cargo. Use existing cargo and reconcile instead of counting it twice.',e.line_no;end if;
  insert into public.ftz_count_lines(organization_id,admission_id,warehouse_receipt_id,batch_id,expected_line_id,expected_snapshot,counted_quantity,uom,condition,note,counted_by)
  values(a.organization_id,a.id,w.id,p_request_id,e.id,to_jsonb(e),qty,upper(trim(e.uom)),cond,note,auth.uid());
  if qty=0 then continue;end if;
  md:=coalesce(e.metadata,'{}');part:=nullif(e.part_number,'');descv:=coalesce(nullif(e.description,''),part);
  pack:=upper(coalesce(nullif(e.package_type,''),'PIECE'));
  if pack not in ('PALLET','SKID','CRATE','CARTON','BOX','DRUM','BAG','PIECE','CASE','BUNDLE','ROLL') and not exists(select 1 from public.organization_reference_options where organization_id=a.organization_id and option_group='PACKAGE_TYPE' and active and upper(code)=pack) then pack:='PIECE';end if;
  dt:=jsonb_strip_nulls(jsonb_build_object('commercial',jsonb_build_object('po',md->>'po','so',md->>'so','invoice',md->>'invoice','value',md->>'unit_value','currency',md->>'currency','value_basis','unit'),
   'customs',jsonb_build_object('hts',md->>'hts','origin',md->>'origin','manufacturer',md->>'manufacturer_id','entry',md->>'entry_number','inbond',md->>'inbond','admission',a.admission_number,'zone_status',a.requested_ftz_status),
   'export',jsonb_build_object('schedule_b',md->>'schedule_b','itn',md->>'itn','eccn',md->>'eccn'),
   'hazmat',jsonb_build_object('un',md->>'un','class',md->>'hazard_class','packing_group',md->>'packing_group'),
   'notes',jsonb_build_object('text',note)));
  rows:=rows||jsonb_build_array(jsonb_strip_nulls(jsonb_build_object('key',e.id::text,'source_id',e.id::text,'source_row',e.line_no,'role','INVENTORY','package_type',pack,'uom',upper(trim(e.uom)),'quantity',qty,'part_number',part,'description',descv,'lot',md->>'lot_number','serial',md->>'serial_number','uin',md->>'uin','details',dt)));
  ids:=array_append(ids,e.id);
 end loop;
 if jsonb_array_length(rows)>0 then
  r:=public.nodara_wr_import_cargo(w.id,p_request_id,rows,p_item_mode,'FTZ confirmed count',false);
  if coalesce((r->>'duplicate')::boolean,false) or (r->>'count')::int<>cardinality(ids) then raise exception 'Count import could not be verified';end if;
  roots:=r->'root_ids';i:=0;
  foreach v_cargo in array ids loop
   update public.ftz_count_lines set cargo_unit_id=(roots->>i)::uuid where batch_id=p_request_id and expected_line_id=v_cargo;
   i:=i+1;
  end loop;
 end if;
 insert into public.operational_flags(organization_id,warehouse_receipt_id,cargo_unit_id,flag_type,severity,active,source,notes,created_by)
 select a.organization_id,w.id,c.cargo_unit_id,case when c.condition='DAMAGE' then 'DAMAGE' else 'OTHER' end,'warning',true,'FTZ_COUNT',coalesce(c.note,'Count exception'),auth.uid() from public.ftz_count_lines c where batch_id=p_request_id and condition<>'OK';
 delete from public.ftz_admission_reconciliation where admission_id=a.id;
 update public.ftz_admissions set admission_status='RECEIVING',updated_by=auth.uid(),updated_at=now() where id=a.id;
 r:=jsonb_build_object('counted',jsonb_array_length(p_rows),'cargo_created',cardinality(ids),'zero_count',jsonb_array_length(p_rows)-cardinality(ids),'warehouse_receipt_id',w.id,'receipt_number',w.receipt_number);
 update public.ftz_count_batches set result=r where id=p_request_id;
 perform public.nodara_ftz_record_event(a.id,'PHYSICAL_COUNT_RECORDED','Warehouse count submitted',w.receipt_number||' · '||jsonb_array_length(p_rows)||' confirmed lines','WAREHOUSE_RECEIPT',w.id,jsonb_build_object('batch_id',p_request_id,'result',r));
 return r;
end $$;

create or replace function public.nodara_ftz_resolve_shortages(p_admission_id uuid,p_ids uuid[],p_reference text,p_note text)
returns int language plpgsql security definer set search_path='' as $$
declare a public.ftz_admissions;v uuid;n int:=0;
begin
 select * into a from public.ftz_admissions where id=p_admission_id for update;
 if not found or auth.uid() is null or not public.nodara_is_org_member(a.organization_id) or a.admission_status in ('CLOSED','CANCELLED') then raise exception 'Admission not available';end if;
 if coalesce(cardinality(p_ids),0) not between 1 and 500 or nullif(btrim(p_reference),'') is null or nullif(btrim(p_note),'') is null or length(p_reference)>500 or length(p_note)>4000 then raise exception 'Select shortages and enter the documented reference and explanation';end if;
 foreach v in array p_ids loop
  if not exists(select 1 from public.ftz_admission_reconciliation where id=v and admission_id=a.id and resolution_status='OPEN' and variance_type='SHORT') then raise exception 'Selected shortage changed; refresh reconciliation';end if;
  perform public.nodara_resolve_ftz_variance(v,'Reference: '||btrim(p_reference)||' | '||btrim(p_note));n:=n+1;
 end loop;
 return n;
end $$;

revoke all on function public.nodara_ftz_prepare_count(uuid,uuid),public.nodara_ftz_count_page(uuid,uuid,text,int,int),public.nodara_ftz_submit_count(uuid,uuid,uuid,jsonb,text),public.nodara_ftz_resolve_shortages(uuid,uuid[],text,text) from public,anon;
grant execute on function public.nodara_ftz_prepare_count(uuid,uuid),public.nodara_ftz_count_page(uuid,uuid,text,int,int),public.nodara_ftz_submit_count(uuid,uuid,uuid,jsonb,text),public.nodara_ftz_resolve_shortages(uuid,uuid[],text,text) to authenticated;

-- Operational request packets are drafts/evidence, not CBP filings or inventory authorizations.
create table public.ftz_operator_requests(
 id uuid primary key, organization_id uuid not null references public.organizations(id), admission_id uuid not null references public.ftz_admissions(id),
 request_type text not null check(request_type in ('DISCREPANCY','ACTIVITY_216','PTT','IN_BOND_7512','CUSTOM')),
 title text not null, fields jsonb not null, parties jsonb not null default '{}', context jsonb not null default '{}',
 merchandise jsonb not null default '[]', discrepancies jsonb not null default '[]', count_exceptions jsonb not null default '[]',
 created_by uuid not null references auth.users(id), created_at timestamptz not null default now()
);
create index ftz_request_admission_created on public.ftz_operator_requests(admission_id,created_at desc);
create table public.ftz_operator_templates(
 organization_id uuid not null references public.organizations(id), request_type text not null check(request_type in ('DISCREPANCY','ACTIVITY_216','PTT','IN_BOND_7512','CUSTOM')),
 name text not null, fields jsonb not null default '{}', updated_at timestamptz not null default now(), updated_by uuid not null references auth.users(id),
 primary key(organization_id,request_type,name)
);
alter table public.ftz_operator_requests enable row level security;
alter table public.ftz_operator_templates enable row level security;
create policy ftz_operator_requests_read on public.ftz_operator_requests for select to authenticated using(public.nodara_is_org_member(organization_id));
create policy ftz_operator_templates_read on public.ftz_operator_templates for select to authenticated using(public.nodara_is_org_member(organization_id));
revoke all on public.ftz_operator_requests,public.ftz_operator_templates from public,anon,authenticated;
grant select on public.ftz_operator_requests,public.ftz_operator_templates to authenticated;

create or replace function public.nodara_ftz_save_request(p_admission_id uuid,p_request_id uuid,p_type text,p_title text,p_fields jsonb,p_template_name text default null)
returns uuid language plpgsql security definer set search_path='' as $$
declare a public.ftz_admissions;t text:=upper(trim(p_type));p jsonb:='{}';f jsonb:=coalesce(p_fields,'{}');role text;eid uuid;aid uuid;cid uuid;ent public.entities;ad public.entity_addresses;ct public.entity_contacts;v jsonb;merch jsonb;discs jsonb;counts jsonb;ref text;existing public.ftz_operator_requests;n integer;defaults jsonb:='{}';
begin
 select * into a from public.ftz_admissions where id=p_admission_id for share;
 if a.id is null or auth.uid() is null or not public.nodara_is_org_member(a.organization_id) then raise exception 'Admission access denied';end if;
 if p_request_id is null or t not in ('DISCREPANCY','ACTIVITY_216','PTT','IN_BOND_7512','CUSTOM') or nullif(btrim(p_title),'') is null or length(p_title)>200 or jsonb_typeof(f)<>'object' or octet_length(f::text)>40000 then raise exception 'Enter valid request details';end if;
 select * into existing from public.ftz_operator_requests where id=p_request_id;
 if found then
  if existing.organization_id<>a.organization_id or existing.admission_id<>a.id or existing.request_type<>t or existing.fields<>f or existing.title<>btrim(p_title) then raise exception 'Request ID already used';end if;
  return existing.id;
 end if;
 if t='ACTIVITY_216' and (coalesce(f->>'activity','') not in ('MANIPULATE','MANUFACTURE','EXHIBIT','DESTROY','TEMPORARY_REMOVAL') or nullif(btrim(f->>'activity_location'),'') is null or nullif(btrim(f->>'scope'),'') is null) then raise exception 'Enter the activity, exact location and proposed merchandise/operation';end if;
 if t in ('PTT','IN_BOND_7512') and nullif(btrim(f->>'scope'),'') is null then raise exception 'Describe the merchandise and quantities requested for this specific movement';end if;
 if t='IN_BOND_7512' and coalesce(f->>'inbond_type','') not in ('61','62','63','REVIEW') then raise exception 'Select the proposed in-bond type or review with filer';end if;
 foreach role in array array['customer','carrier','origin','destination','broker'] loop
  eid:=nullif(f->>(role||'_id'),'')::uuid;aid:=nullif(f->>(role||'_address_id'),'')::uuid;cid:=nullif(f->>(role||'_contact_id'),'')::uuid;
  if eid is null then
   if aid is not null or cid is not null then raise exception 'Choose a valid saved party';end if;
   continue;
  end if;
  select * into ent from public.entities where id=eid and organization_id=a.organization_id;
  if not found then raise exception 'Party is outside this workspace';end if;
  v:=jsonb_build_object('id',ent.id,'name',ent.name,'code',ent.code,'email',ent.email,'phone',ent.phone);
  if aid is not null then
   select * into ad from public.entity_addresses where id=aid and entity_id=eid and organization_id=a.organization_id;
   if not found then raise exception 'Address does not belong to the selected party';end if;
   v:=v||jsonb_build_object('address',to_jsonb(ad));
  end if;
  if cid is not null then
   select * into ct from public.entity_contacts where id=cid and entity_id=eid and organization_id=a.organization_id;
   if not found then raise exception 'Contact does not belong to the selected party';end if;
   v:=v||jsonb_build_object('contact',to_jsonb(ct));
  end if;
  p:=p||jsonb_build_object(role,v);
 end loop;
 select count(*) into n from public.ftz_expected_cargo where admission_id=a.id;
 if n>10000 then raise exception 'Admission exceeds request packet limit of 10,000 lines; export merchandise separately';end if;
 select coalesce(jsonb_agg(jsonb_build_object('id',e.id,'line_no',e.line_no,'part_number',e.part_number,'description',e.description,'quantity',e.quantity,'uom',e.uom,'details',e.metadata) order by e.line_no),'[]') into merch from public.ftz_expected_cargo e where e.admission_id=a.id;
 select coalesce(jsonb_agg(jsonb_build_object('id',r.id,'expected_id',e.id,'line_no',e.line_no,'part_number',coalesce(e.part_number,c.part_number,c.sku),'description',coalesce(e.description,c.description),'lot_number',coalesce(e.metadata->>'lot_number',c.lot_number),'expected',r.expected_quantity,'received',r.received_quantity,'variance',r.variance_quantity,'uom',r.quantity_uom,'type',r.variance_type,'status',r.resolution_status,'note',r.resolution_note,'details',coalesce(e.metadata,jsonb_strip_nulls(jsonb_build_object('hts',c.metadata#>>'{wr_details,customs,hts}','origin',c.metadata#>>'{wr_details,customs,origin}','manufacturer_id',c.metadata#>>'{wr_details,customs,manufacturer}','unit_value',case when c.metadata#>>'{wr_details,commercial,value_basis}'='unit' then c.metadata#>>'{wr_details,commercial,value}' end,'currency',c.metadata#>>'{wr_details,commercial,currency}')),'{}'::jsonb),'receipt_number',w.receipt_number) order by e.line_no nulls last,r.created_at),'[]') into discs
 from public.ftz_admission_reconciliation r left join public.ftz_expected_cargo e on e.id=r.expected_cargo_id and e.admission_id=a.id
 left join public.cargo_units c on c.cargo_object_id=r.cargo_object_id and c.organization_id=a.organization_id
 left join public.warehouse_receipts w on w.job_id=c.job_id and w.organization_id=a.organization_id
 where r.admission_id=a.id and r.variance_quantity<>0;
 select coalesce(jsonb_agg(jsonb_build_object('line_no',c.expected_snapshot->>'line_no','part_number',c.expected_snapshot->>'part_number','description',c.expected_snapshot->>'description','expected',c.expected_snapshot->'quantity','counted',c.counted_quantity,'uom',c.uom,'condition',c.condition,'note',c.note,'receipt',w.receipt_number,'counted_at',c.counted_at,'details',c.expected_snapshot->'metadata') order by c.counted_at,c.id),'[]') into counts
 from public.ftz_count_lines c join public.warehouse_receipts w on w.id=c.warehouse_receipt_id where c.admission_id=a.id and (c.condition<>'OK' or c.note is not null or c.counted_quantity<>(c.expected_snapshot->>'quantity')::numeric);
 if t='DISCREPANCY' and jsonb_array_length(discs)=0 and jsonb_array_length(counts)=0 and nullif(btrim(f->>'scope'),'') is null then raise exception 'No recorded discrepancies. Enter the observed discrepancy or count/reconcile first';end if;
 insert into public.ftz_operator_requests(id,organization_id,admission_id,request_type,title,fields,parties,context,merchandise,discrepancies,count_exceptions,created_by)
 values(p_request_id,a.organization_id,a.id,t,btrim(p_title),f,p,jsonb_build_object('admission_number',a.admission_number,'cbp_admission_number',a.cbp_admission_number,'zone_status',a.requested_ftz_status,'zone_site',a.metadata#>>'{authorization,zone_site}','source_reference',a.source_reference,'authorization_reference',a.metadata#>>'{authorization,reference}','status',a.admission_status,'snapshot_at',now()),merch,discs,counts,auth.uid());
 if nullif(btrim(p_template_name),'') is not null then
  if length(p_template_name)>100 then raise exception 'Template name is too long';end if;
  -- Only stable routing/party/default details, never shipment, count, document or authorization numbers.
  select coalesce(jsonb_object_agg(key,value),'{}') into defaults from jsonb_each(f) where key in ('carrier_id','carrier_address_id','carrier_contact_id','origin_id','origin_address_id','origin_contact_id','destination_id','destination_address_id','destination_contact_id','broker_id','broker_address_id','broker_contact_id','origin_firms','destination_firms','scac','origin_port','destination_port','activity','activity_location','inbond_type','activity_details','instructions');
  insert into public.ftz_operator_templates(organization_id,request_type,name,fields,updated_by) values(a.organization_id,t,btrim(p_template_name),defaults,auth.uid())
  on conflict(organization_id,request_type,name) do update set fields=excluded.fields,updated_at=now(),updated_by=auth.uid();
 end if;
 perform public.nodara_ftz_record_event(a.id,'REQUEST_PACKET_CREATED','FTZ draft request created',btrim(p_title),'ADMISSION',a.id,jsonb_build_object('request_id',p_request_id,'request_type',t));
 return p_request_id;
end $$;
revoke all on function public.nodara_ftz_save_request(uuid,uuid,text,text,jsonb,text) from public,anon;
grant execute on function public.nodara_ftz_save_request(uuid,uuid,text,text,jsonb,text) to authenticated;

-- Allow a customer and carrier to be identified before regulatory authorization exists.
create or replace function public.nodara_ftz_set_parties(p_admission_id uuid,p_parties jsonb)
returns boolean language plpgsql security definer set search_path='' as $$
declare a public.ftz_admissions;role text;eid uuid;aid uuid;cid uuid;v jsonb:='{}';cust uuid;car uuid;app uuid;
begin
 select * into a from public.ftz_admissions where id=p_admission_id for update;
 if a.id is null or auth.uid() is null or not public.nodara_is_org_member(a.organization_id) or a.admission_status in ('CLOSED','CANCELLED') then raise exception 'Admission is unavailable';end if;
 if jsonb_typeof(p_parties) is distinct from 'object' or octet_length(p_parties::text)>16000 then raise exception 'Invalid party data';end if;
 foreach role in array array['customer','carrier','applicant','origin','destination','broker'] loop
  eid:=nullif(p_parties->>(role||'_id'),'')::uuid;aid:=nullif(p_parties->>(role||'_address_id'),'')::uuid;cid:=nullif(p_parties->>(role||'_contact_id'),'')::uuid;
  if eid is not null and not exists(select 1 from public.entities where id=eid and organization_id=a.organization_id) or aid is not null and not exists(select 1 from public.entity_addresses where id=aid and entity_id=eid and organization_id=a.organization_id) or cid is not null and not exists(select 1 from public.entity_contacts where id=cid and entity_id=eid and organization_id=a.organization_id) then raise exception 'Select parties, addresses and contacts from this workspace';end if;
  if eid is not null then v:=v||jsonb_build_object(role||'_id',eid,role||'_address_id',aid,role||'_contact_id',cid);end if;
 end loop;
 cust:=nullif(v->>'customer_id','')::uuid;car:=nullif(v->>'carrier_id','')::uuid;app:=nullif(v->>'applicant_id','')::uuid;
 if cust is null then raise exception 'Choose a saved customer';end if;
 if a.authorized_at is not null and a.customer_entity_id is distinct from cust then raise exception 'Authorized customer cannot be changed here. Review the authorization and supporting documents.';end if;
 if exists(select 1 from public.ftz_admission_receipts ar join public.warehouse_receipts w on w.id=ar.warehouse_receipt_id join public.jobs j on j.id=w.job_id where ar.admission_id=a.id and j.customer_id is not null and j.customer_id<>cust) then raise exception 'Linked receipts belong to a different customer';end if;
 update public.ftz_admissions set customer_entity_id=cust,carrier_entity_id=car,applicant_entity_id=app,metadata=coalesce(metadata,'{}')||jsonb_build_object('operator_parties',v),updated_by=auth.uid(),updated_at=now() where id=a.id;
 perform public.nodara_ftz_record_event(a.id,'OPERATOR_PARTIES_SET','Admission parties saved','Customer, carrier and supporting entities identified','ADMISSION',a.id,v);
 return true;
end $$;
revoke all on function public.nodara_ftz_set_parties(uuid,jsonb) from public,anon;
grant execute on function public.nodara_ftz_set_parties(uuid,jsonb) to authenticated;

