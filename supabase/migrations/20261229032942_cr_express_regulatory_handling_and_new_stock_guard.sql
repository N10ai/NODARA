CREATE OR REPLACE FUNCTION public.nodara_cr_receipt_review(p_id uuid, p_wr uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
declare r public.cargo_releases; w public.warehouse_receipts;j public.jobs;hard text[]:='{}';warn text[]:='{}';ls jsonb;drafts int;locs int;unspecified int;linked int;missing_parties int;
begin
 select * into r from public.cargo_releases where id=p_id and auth.uid() is not null and public.is_org_member(organization_id);
 if not found then raise exception 'Cargo release access denied';end if;
 select * into w from public.warehouse_receipts where id=p_wr and organization_id=r.organization_id;
 if not found then raise exception 'Warehouse receipt unavailable';end if;
 select * into j from public.jobs where id=w.job_id and organization_id=r.organization_id;
 if j.customer_id is distinct from r.customer_id or j.customer_id is null then hard:=array_append(hard,'Receipt customer must match the release customer.');end if;
 if w.status::text<>'receiving' or w.completed_at is not null then hard:=array_append(hard,'Express verification is for open receipts. Completed historical stock needs inventory review before correction.');end if;
 if exists(select 1 from public.ftz_admission_receipts where organization_id=r.organization_id and warehouse_receipt_id=w.id) then hard:=array_append(hard,'Linked FTZ admission: complete admission and inventory posting before allocation.');end if;
 if upper(coalesce(nullif(w.compliance_details#>>'{regulatory,regime}',''),'UNSPECIFIED')) not in ('DOMESTIC','UNSPECIFIED') or nullif(w.compliance_details#>>'{customs,zone_status}','') is not null or nullif(w.compliance_details#>>'{customs,admission}','') is not null or nullif(w.compliance_details#>>'{customs,inbond}','') is not null or nullif(w.compliance_details#>>'{regulatory,bond_entry}','') is not null then hard:=array_append(hard,'Receipt has customs or regulatory details requiring the normal compliance workflow.');end if;
 if exists(select 1 from public.receiving_controls where warehouse_receipt_id=w.id and not((verified and lower(status) not in ('pending','hold')) or lower(status) in ('complete','cleared','released'))) then hard:=array_append(hard,'Resolve pending receiving compliance controls.');end if;
 if exists(select 1 from public.operational_flags where warehouse_receipt_id=w.id and active) then hard:=array_append(hard,'Resolve open receiving exceptions.');end if;
 if exists(select 1 from public.warehouse_visits where warehouse_receipt_id=w.id and direction='inbound' and time_in is not null and driver_id_verified is distinct from true) then hard:=array_append(hard,'Verify checked-in inbound driver ID.');end if;
 select count(*) into linked from public.transport_receiving_links where warehouse_receipt_id=w.id and status<>'CANCELLED';
 if linked>0 then hard:=array_append(hard,'Linked transport order requires receipt quantity reconciliation.');end if;
 select count(*) filter(where processing_status is distinct from 'processed' or metadata->>'editor_draft'='true'),count(*) filter(where parent_id is null and coalesce(warehouse_location_id,current_location_id) is null),count(*) filter(where coalesce(metadata->>'inventory_control_level','UNSPECIFIED')='UNSPECIFIED') into drafts,locs,unspecified from public.cargo_units where organization_id=r.organization_id and job_id=w.job_id;
 select count(*) into missing_parties from (values('shipper'),('consignee')) as roles(role) where not exists(select 1 from public.warehouse_receipt_parties p where p.warehouse_receipt_id=w.id and lower(p.role)=roles.role and nullif(btrim(p.display_name),'') is not null);
 if drafts>0 then warn:=array_append(warn,drafts||' unfinished cargo line(s); these can remain in receiving while other verified cargo is released.');end if;
 if locs>0 then warn:=array_append(warn,locs||' root cargo unit(s) missing locations; select the actual general storage/staging location for verified cargo.');end if;
 if unspecified>0 then warn:=array_append(warn,unspecified||' cargo line(s) with an unspecified inventory-control level.');end if;
 if missing_parties>0 then warn:=array_append(warn,'Shipper/consignee details incomplete; not a blocker for physically verified general cargo.');end if;
 if w.status::text='receiving' then warn:=array_append(warn,'Full WR administration can remain open. Only explicitly verified stock is posted.');end if;
 with recursive positions as materialized (
  select p.*,c.parent_id,c.processing_status,c.metadata,c.track_individually,c.handling_unit_code,c.inventory_item_id master_id,i.base_uom,i.owner_entity_id,i.entity_id,
  exists(select 1 from public.cargo_units ch where ch.organization_id=c.organization_id and ch.parent_id=c.id and ch.quantity>0) has_children
  from public.nodara_inventory_positions(r.organization_id,j.customer_id,null,null,null) p join public.cargo_units c on c.id=p.cargo_id and c.organization_id=r.organization_id left join public.inventory_items i on i.id=c.inventory_item_id and i.organization_id=r.organization_id
  where p.receipt_id=w.id
 ), chain as (
  select p.cargo_id leaf,c.id,c.parent_id,c.metadata,c.status::text status,c.processing_status,c.warehouse_location_id,c.current_location_id,array[c.id] path
  from positions p join public.cargo_units c on c.id=p.cargo_id
  union all
  select a.leaf,c.id,c.parent_id,c.metadata,c.status::text,c.processing_status,c.warehouse_location_id,c.current_location_id,a.path||c.id
  from chain a join public.cargo_units c on c.id=a.parent_id and c.organization_id=r.organization_id and c.job_id=w.job_id where cardinality(a.path)<32 and not c.id=any(a.path)
 ), flags as (
  select a.leaf,bool_or(a.parent_id is null) rooted,bool_or(a.id<>a.leaf and a.metadata->>'inventory_control_level'='INVENTORY') overlap,
  bool_or(a.status='hold' or lower(coalesce(a.metadata->>'inventory_hold','false'))='true' or a.metadata#>>'{wr_details,stock,condition}' in ('DAMAGED','QUARANTINE','QC_HOLD')) held,
  bool_or(a.status not in ('received','stored','allocated','picked','hold') or a.metadata->>'editor_draft'='true' or a.processing_status is distinct from 'processed') unfinished,
  array_agg(a.id) ancestry
  from chain a group by a.leaf
 ), reasons as (
  select p.*,f.ancestry, array_remove(array[
   case when p.regulatory_state<>'GENERAL' then 'Regulatory stock: '||p.regulatory_state||'. Follow the admission/clearance workflow.' end,
   case when exists(select 1 from positions sibling where sibling.root_id=p.root_id and sibling.regulatory_state<>'GENERAL') then 'Handling unit contains regulated stock; segregate and verify through the normal workflow.' end,
   case when not f.rooted or f.overlap then 'Correct overlapping or invalid inventory levels.' end,
   case when f.held then 'Cargo or containing package is on hold / damaged.' end,
   case when f.unfinished then 'Finish or remove the draft cargo line in the WR; do not treat a placeholder as received.' end,
   case when p.has_children then 'Select a physical leaf inventory line, not a containing package.' end,
   case when p.stock_role='UNSPECIFIED' and p.has_children then 'Confirm the inventory-control level.' end,
   case when p.master_id is not null and (p.base_uom is null or upper(btrim(p.base_uom))<>upper(btrim(p.uom))) then 'Stock UOM '||coalesce(p.uom,'(missing)')||' differs from Part Master UOM '||coalesce(p.base_uom,'(missing)')||'; reconcile the quantity/unit, do not convert automatically.' end,
   case when coalesce(p.owner_entity_id,p.entity_id) is not null and coalesce(p.owner_entity_id,p.entity_id) is distinct from j.customer_id then 'Part Master belongs to another customer.' end,
   case when p.quantity<=0 or p.quantity::text in('NaN','Infinity','-Infinity') or nullif(btrim(p.uom),'') is null then 'Confirm positive quantity and unit.' end,
   case when p.track_individually or nullif(p.serial_number,'') is not null then 'Serialized stock requires individual verification.' end,
   case when p.expires_on<current_date or (nullif(p.metadata#>>'{wr_details,stock,expires_on}','') is not null and p.expires_on is null) or (p.manufactured_on is not null and p.expires_on is not null and p.expires_on<p.manufactured_on) then 'Expired or invalid stock dates require review.' end,
   case when p.location_id is not null and not exists(select 1 from public.warehouse_locations l where l.organization_id=r.organization_id and l.id=p.location_id and l.active and l.picking_enabled and not coalesce(l.ftz,false) and not coalesce(l.bonded,false) and not coalesce(l.restricted,false)) then 'Assigned location is not an active general pick-enabled location.' end,
   case when exists(select 1 from public.cargo_events e where e.organization_id=r.organization_id and e.cargo_object_id in (p.cargo_id,coalesce((select cargo_object_id from public.cargo_units where id=p.cargo_id),p.cargo_id)) and e.event_type='INVENTORY_RECEIVED') or exists(select 1 from public.cargo_release_lines l where l.organization_id=r.organization_id and l.cargo_unit_id=p.cargo_id) then 'Stock has already been posted or allocated; do not receive it again.' end
  ]::text[],null) problems
  from positions p join flags f on f.leaf=p.cargo_id
 )
 select coalesce(jsonb_agg(jsonb_build_object('cargo_id',p.cargo_id,'part_number',p.part_number,'sku',p.sku,'description',p.description,'quantity',p.quantity,'uom',p.uom,'handling',coalesce(p.handling_unit_code,p.handling_unit),'location_id',p.location_id,'location_code',p.location_code,'stock_state',p.stock_state,'regulatory_state',p.regulatory_state,'review_reason',p.review_reason,'problems',to_jsonb(p.problems),'stock_role',p.stock_role,'quick_possible',cardinality(hard)=0 and cardinality(p.problems)=0 and p.available=0,'missing_location',p.location_id is null,'ancestors',to_jsonb(p.ancestry)) order by p.cargo_id),'[]') into ls from reasons p;
 return jsonb_build_object('receipt_number',w.receipt_number,'receipt_id',w.id,'wr_status',w.status,'blockers',to_jsonb(hard),'warnings',to_jsonb(warn),'lines',ls);
end $function$;

CREATE OR REPLACE FUNCTION public.nodara_cr_quick_create(p_id uuid, p_request uuid, p_location uuid, p_lines jsonb, p_reference text, p_confirmed boolean)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare r public.cargo_releases;w uuid;j uuid;cid uuid;line jsonb;q numeric;u text;description text;pkg text;part text;batch jsonb:='[]';result jsonb;wrno text;fp text;
begin
 r:=public.nodara_cr_lock_open(p_id);
 if r.customer_id is null or p_request is null or p_confirmed is distinct from true or jsonb_typeof(p_lines) is distinct from 'array' or jsonb_array_length(p_lines) not between 1 and 100 then raise exception 'Select a customer and confirm 1–100 physically received unrecorded lines';end if;
 fp:=md5(p_location::text||p_lines::text||coalesce(p_reference,''));
 select metadata into result from public.cargo_release_activity where cargo_release_id=r.id and event_type='EXPRESS_CREATED' and metadata->>'request_id'=p_request::text;
 if found then if result->>'fingerprint'<>fp then raise exception 'Request was already used';end if;return result||jsonb_build_object('retried',true);end if;
 perform public.nodara_cr_assert_preparation(r.id);
 if not exists(select 1 from public.warehouse_locations l where l.id=p_location and l.organization_id=r.organization_id and l.active and l.picking_enabled and not coalesce(l.ftz,false) and not coalesce(l.bonded,false) and not coalesce(l.restricted,false)) then raise exception 'Select an actual active general warehouse staging or storage location';end if;
 insert into public.jobs(organization_id,job_number,customer_id,description,created_by,status,reference)
 values(r.organization_id,'J-'||to_char(clock_timestamp(),'YYMMDD-HH24MISS')||'-'||substr(gen_random_uuid()::text,1,8),r.customer_id,'Express receiving for '||r.release_number,auth.uid(),'open',nullif(btrim(p_reference),'')) returning id into j;
 insert into public.warehouse_receipts(organization_id,job_id,receipt_number,status,started_at,received_at,received_by,identification_status,processing_status,expected_snapshot)
 values(r.organization_id,j,'','receiving',now(),now(),auth.uid(),'identified','pending',jsonb_build_object('express_general_receiving',true,'cargo_release_id',r.id,'reference',nullif(btrim(p_reference),''))) returning id,receipt_number into w,wrno;
 for line in select value from jsonb_array_elements(p_lines) loop
  q:=(line->>'quantity')::numeric;u:=upper(btrim(line->>'uom'));description:=nullif(btrim(line->>'description'),'');pkg:=upper(coalesce(nullif(btrim(line->>'package_type'),''),'PIECE'));part:=nullif(btrim(line->>'part_number'),'');
  if description is null or length(description)>1000 or q is null or q<=0 or q::text in('NaN','Infinity','-Infinity') or nullif(u,'') is null or length(u)>20 or length(pkg)>30 then raise exception 'Enter a real description, positive count and stock unit for each line';end if;
  insert into public.cargo_units(organization_id,job_id,description,package_type,quantity,uom,part_number,status,processing_status,warehouse_location_id,metadata)
  values(r.organization_id,j,description,pkg,q,u,part,'received','processed',p_location,jsonb_build_object('inventory_control_level','INVENTORY','editor_draft',false,'wr_details',jsonb_build_object('regulatory',jsonb_build_object('regime','DOMESTIC')))) returning id into cid;
  batch:=batch||jsonb_build_array(jsonb_build_object('cargo_unit_id',cid,'quantity',q,'uom',u,'mode','add'));
 end loop;
 update public.warehouse_receipts set status='completed',completed_at=now(),processing_status='completed' where id=w;
 perform public.nodara_post_receipt_stock(w);
 insert into public.cr_express_receipts(cargo_unit_id,organization_id,warehouse_receipt_id,customer_id,release_id,quantity,uom,ancestor_ids,verified_by) select c.id,r.organization_id,w,r.customer_id,r.id,c.quantity,c.uom,array[c.id],auth.uid() from public.cargo_units c where c.organization_id=r.organization_id and c.job_id=j;
 perform public.nodara_cr_allocate_batch(r.id,batch);
 insert into public.workflow_events(organization_id,job_id,warehouse_receipt_id,event_type,event_data,actor_id) values(r.organization_id,j,w,'EXPRESS_RECEIPT_COMPLETED',jsonb_build_object('release_id',r.id,'lines',batch,'commercial_parties_unprovided',true),auth.uid());
 result:=jsonb_build_object('request_id',p_request,'fingerprint',fp,'receipt_id',w,'receipt_number',wrno,'positions',jsonb_array_length(batch));
 perform public.nodara_cr_event(r.id,'EXPRESS_CREATED','New physically verified general stock received and reserved',result);
 return result;
end $function$;

