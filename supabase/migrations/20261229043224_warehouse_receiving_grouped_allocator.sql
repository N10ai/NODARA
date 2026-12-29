
-- A physical putaway in an ordinary warehouse confirms stock; receipt administration remains independent.
alter table public.cr_express_receipts alter column release_id drop not null;
-- Existing express stock markers provide the same immutability/idempotency as CR verification.
-- A null release_id means stock was received through WR putaway, not through a particular CR.
create or replace function public.nodara_located_stock_ready(p_org uuid,p_cargo uuid)
returns boolean language sql stable set search_path='' as $$
with recursive
 b as (
  select c.*,j.customer_id,w.id wr_id,w.status::text wr_status,w.completed_at,w.compliance_details,
   i.base_uom,coalesce(i.owner_entity_id,i.entity_id) master_owner
  from public.cargo_units c join public.jobs j on j.id=c.job_id and j.organization_id=c.organization_id
  left join public.inventory_items i on i.id=c.inventory_item_id and i.organization_id=c.organization_id
  join lateral (select w.* from public.warehouse_receipts w where w.organization_id=c.organization_id and w.job_id=c.job_id order by (w.id::text=coalesce(c.metadata->>'warehouse_receipt_id','')) desc,w.created_at desc,w.id limit 1) w on true
  where c.id=p_cargo and c.organization_id=p_org and auth.uid() is not null and public.is_org_member(p_org)
 ),
 a as (
  select c.id,c.parent_id,c.organization_id,c.job_id,c.metadata,c.inventory_item_id,c.status::text state,c.processing_status,c.warehouse_location_id,c.current_location_id,c.cargo_object_id,0 depth,array[c.id] path from b c
  union all select c.id,c.parent_id,c.organization_id,c.job_id,c.metadata,c.inventory_item_id,c.status::text,c.processing_status,c.warehouse_location_id,c.current_location_id,c.cargo_object_id,a.depth+1,a.path||c.id
  from a join public.cargo_units c on c.id=a.parent_id and c.organization_id=a.organization_id and c.job_id=a.job_id
  where cardinality(a.path)<32 and not c.id=any(a.path)
 ),
 root as (select a.*,coalesce(a.warehouse_location_id,a.current_location_id) loc from a where parent_id is null),
 tree as (
  select c.id,c.parent_id,c.metadata,c.cargo_object_id,c.inventory_item_id,c.status::text state,array[c.id] path
  from root r join public.cargo_units c on c.id=r.id
  union all select c.id,c.parent_id,c.metadata,c.cargo_object_id,c.inventory_item_id,c.status::text,t.path||c.id
  from tree t join public.cargo_units c on c.parent_id=t.id and c.organization_id=p_org where cardinality(t.path)<32 and not c.id=any(t.path)
 )
 select exists(
 select 1 from b join root r on true join public.warehouse_locations l on l.id=r.loc and l.organization_id=p_org
 where b.wr_status='receiving' and b.completed_at is null and b.customer_id is not null
 and b.quantity>0 and b.quantity::text not in('NaN','Infinity','-Infinity') and nullif(btrim(b.uom),'') is not null
 and b.status::text in ('received','stored') and b.processing_status='processed'
 and coalesce(b.metadata->>'inventory_control_level','UNSPECIFIED')<>'PACKAGING'
 and (b.metadata->>'inventory_control_level'='INVENTORY' or not exists(select 1 from public.cargo_units c where c.parent_id=b.id and c.organization_id=p_org and c.quantity>0))
 and (b.inventory_item_id is null or (upper(btrim(b.base_uom))=upper(btrim(b.uom)) and (b.master_owner is null or b.master_owner=b.customer_id)))
 and (not coalesce(b.track_individually,false) and nullif(btrim(b.serial_number),'') is null or b.quantity=1 and nullif(btrim(b.serial_number),'') is not null)
 and (nullif(b.metadata#>>'{wr_details,stock,expires_on}','') is null or public.nodara_stock_iso_date(b.metadata#>>'{wr_details,stock,expires_on}')>=current_date)
 and (nullif(b.metadata#>>'{wr_details,stock,manufactured_on}','') is null or public.nodara_stock_iso_date(b.metadata#>>'{wr_details,stock,manufactured_on}') is not null)
 and (public.nodara_stock_iso_date(b.metadata#>>'{wr_details,stock,manufactured_on}') is null or public.nodara_stock_iso_date(b.metadata#>>'{wr_details,stock,expires_on}') is null or public.nodara_stock_iso_date(b.metadata#>>'{wr_details,stock,manufactured_on}')<=public.nodara_stock_iso_date(b.metadata#>>'{wr_details,stock,expires_on}'))
 and l.active and l.picking_enabled and not coalesce(l.ftz,false) and not coalesce(l.bonded,false) and not coalesce(l.restricted,false)
 and not exists(select 1 from a where state not in ('received','stored','allocated','picked') or processing_status is distinct from 'processed' or metadata->>'editor_draft'='true' or lower(coalesce(metadata->>'inventory_hold','false'))='true' or metadata#>>'{wr_details,stock,condition}' in ('DAMAGED','QUARANTINE','QC_HOLD') or (depth>0 and (metadata->>'inventory_control_level'='INVENTORY' or inventory_item_id is not null)) or (coalesce(warehouse_location_id,current_location_id) is not null and coalesce(warehouse_location_id,current_location_id) is distinct from r.loc))
 and not exists(select 1 from tree t where t.state not in ('released','shipped','deleted','void','cancelled') and (
  upper(coalesce(nullif(t.metadata#>>'{wr_details,regulatory,regime}',''),'UNSPECIFIED')) not in ('UNSPECIFIED','DOMESTIC')
  or nullif(t.metadata#>>'{wr_details,customs,admission}','') is not null or nullif(t.metadata#>>'{wr_details,customs,zone_status}','') is not null or nullif(t.metadata#>>'{wr_details,customs,inbond}','') is not null or nullif(t.metadata#>>'{wr_details,regulatory,bond_entry}','') is not null
  or exists(select 1 from public.ftz_inventory_identity_cargo f where f.organization_id=p_org and f.cargo_object_id=coalesce(t.cargo_object_id,t.id))))
 and not exists(select 1 from public.ftz_admission_receipts f where f.organization_id=p_org and f.warehouse_receipt_id=b.wr_id)
 and upper(coalesce(nullif(b.compliance_details#>>'{regulatory,regime}',''),'UNSPECIFIED')) in ('DOMESTIC','UNSPECIFIED')
 and nullif(b.compliance_details#>>'{customs,admission}','') is null and nullif(b.compliance_details#>>'{customs,zone_status}','') is null and nullif(b.compliance_details#>>'{customs,inbond}','') is null and nullif(b.compliance_details#>>'{regulatory,bond_entry}','') is null
 and not exists(select 1 from public.receiving_controls c where c.warehouse_receipt_id=b.wr_id and not((c.verified and lower(c.status) not in ('pending','hold')) or lower(c.status) in ('complete','cleared','released')))
 and not exists(select 1 from public.operational_flags f where f.warehouse_receipt_id=b.wr_id and f.active)
 and not exists(select 1 from public.cargo_events e where e.organization_id=p_org and e.cargo_object_id in(b.id,coalesce(b.cargo_object_id,b.id)) and e.event_type='INVENTORY_RECEIVED')
 and not exists(select 1 from public.cr_express_receipts e where e.cargo_unit_id=b.id)
 and not exists(select 1 from public.cargo_release_lines q where q.organization_id=p_org and q.cargo_unit_id=b.id)
 and not exists(with recursive d(id,path) as (select c.id,array[c.id] from public.cargo_units c where c.parent_id=b.id and c.organization_id=p_org union all select c.id,d.path||c.id from d join public.cargo_units c on c.parent_id=d.id and c.organization_id=p_org where cardinality(d.path)<32 and not c.id=any(d.path)) select 1 from d join public.cargo_units c on c.id=d.id where c.metadata->>'inventory_control_level'='INVENTORY' or c.inventory_item_id is not null)
 )
$$;
revoke all on function public.nodara_located_stock_ready(uuid,uuid) from public,anon;
grant execute on function public.nodara_located_stock_ready(uuid,uuid) to authenticated;

create or replace function public.nodara_post_located_stock(p_org uuid,p_cargo uuid,p_release uuid default null)
returns boolean language plpgsql security definer set search_path='' as $$
declare c public.cargo_units; w public.warehouse_receipts; own uuid; anc uuid[]; loc uuid;root uuid;posted uuid;
begin
 if auth.uid() is null or not public.is_org_member(p_org) then raise exception 'Workspace access required';end if;
 select * into c from public.cargo_units where id=p_cargo and organization_id=p_org for update;
 if not found then return false;end if;
 select * into w from public.warehouse_receipts where organization_id=p_org and job_id=c.job_id order by (id::text=coalesce(c.metadata->>'warehouse_receipt_id','')) desc,created_at desc,id limit 1 for update;
 if not found then return false;end if;
 select customer_id into own from public.jobs where id=c.job_id and organization_id=p_org;
 if p_release is not null and not exists(select 1 from public.cargo_releases r where r.id=p_release and r.organization_id=p_org and r.customer_id=own) then return false;end if;
 if not public.nodara_located_stock_ready(p_org,c.id) then return false;end if;
 root:=public.nodara_cargo_root(c.id);
 select coalesce(warehouse_location_id,current_location_id) into loc from public.cargo_units where id=root;
 with recursive a(id,parent_id,path) as (select id,parent_id,array[id] from public.cargo_units where id=c.id union all select p.id,p.parent_id,a.path||p.id from a join public.cargo_units p on p.id=a.parent_id and p.organization_id=p_org where cardinality(a.path)<32 and not p.id=any(a.path))
 select array_agg(id) into anc from a;
 update public.cargo_units set warehouse_location_id=loc,current_location_id=null,metadata=coalesce(metadata,'{}')||jsonb_build_object('inventory_control_level','INVENTORY','editor_draft',false),updated_at=now() where id=c.id;
 insert into public.cr_express_receipts(cargo_unit_id,organization_id,warehouse_receipt_id,customer_id,release_id,quantity,uom,ancestor_ids,verified_by)
 values(c.id,p_org,w.id,own,p_release,c.quantity,c.uom,anc,auth.uid());
 insert into public.cargo_events(organization_id,cargo_object_id,event_type,transaction_type,transaction_id,quantity,performed_by,notes,metadata)
 values(p_org,c.id,'INVENTORY_RECEIVED','WAREHOUSE_RECEIPT',w.id,c.quantity,auth.uid(),w.receipt_number,jsonb_build_object('uom',c.uom,'quantity_before',0,'quantity_after',c.quantity,'location_id',loc,'receipt_mode','PUTAWAY','release_id',p_release))
 on conflict (organization_id,cargo_object_id,transaction_id) where event_type='INVENTORY_RECEIVED' do nothing returning id into posted;
 if posted is null then raise exception 'Stock was already posted; refresh and retry';end if;
 if c.inventory_item_id is not null then
  insert into public.inventory_balances(organization_id,inventory_item_id,warehouse_location_id,lot_number,quantity_base,quantity_reserved)
  values(p_org,c.inventory_item_id,loc,c.lot_number,c.quantity,0)
  on conflict(organization_id,inventory_item_id,warehouse_location_id,lot_number) do update set quantity_base=public.inventory_balances.quantity_base+excluded.quantity_base,updated_at=now();
 end if;
 update public.warehouse_receipts set received_at=coalesce(received_at,now()) where id=w.id;
 insert into public.workflow_events(organization_id,job_id,warehouse_receipt_id,event_type,event_data,actor_id)
 values(p_org,w.job_id,w.id,'EXPRESS_STOCK_VERIFIED',jsonb_build_object('source','PUTAWAY','release_id',p_release,'lines',jsonb_build_array(jsonb_build_object('cargo_unit_id',c.id,'quantity',c.quantity,'uom',c.uom))),auth.uid());
 return true;
end $$;
revoke all on function public.nodara_post_located_stock(uuid,uuid,uuid) from public,anon,authenticated;

CREATE OR REPLACE FUNCTION public.move_cargo_location_atomic(p_cargo_unit_id uuid, p_to_location_id uuid, p_movement_type text DEFAULT 'PUTAWAY'::text, p_reference_type text DEFAULT NULL::text, p_reference_id uuid DEFAULT NULL::uuid, p_notes text DEFAULT NULL::text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare v_org uuid; v_from uuid; v_qty numeric; v_id uuid; v_job uuid; v_completed boolean; v_regulated boolean; v_has_stock boolean; v_root uuid; v_child record;
begin
 select organization_id,job_id into v_org,v_job from public.cargo_units where id=p_cargo_unit_id;
 if not found or auth.uid() is null or not public.is_org_member(v_org) then raise exception 'Cargo unit not found in your workspace';end if;
 v_root:=public.nodara_cargo_root(p_cargo_unit_id);
 if v_root is null then raise exception 'Invalid handling-unit hierarchy';end if;
 p_cargo_unit_id:=v_root;
 select organization_id,coalesce(warehouse_location_id,current_location_id),quantity,job_id into v_org,v_from,v_qty,v_job from public.cargo_units where id=v_root for update;
 if not found or auth.uid() is null or not public.is_org_member(v_org) then raise exception 'Cargo unit not found in your workspace'; end if;
 if p_to_location_id is not null and not exists(select 1 from public.warehouse_locations where id=p_to_location_id and organization_id=v_org and active=true) then raise exception 'Location is not active or belongs to another organization'; end if;

 insert into public.cargo_location_movements(organization_id,cargo_unit_id,from_location_id,to_location_id,movement_type,quantity,reference_type,reference_id,notes)
 values(v_org,p_cargo_unit_id,v_from,p_to_location_id,upper(coalesce(p_movement_type,'MOVE')),v_qty,p_reference_type,p_reference_id,p_notes) returning id into v_id;
 select exists(select 1 from public.warehouse_receipts w where w.organization_id=v_org and w.job_id=v_job and w.status::text='completed') into v_completed;
 if v_completed or exists(select 1 from public.cr_express_receipts e where e.organization_id=v_org and v_root=any(e.ancestor_ids)) then
  with recursive tree(id,path) as (
   select p_cargo_unit_id,array[p_cargo_unit_id] union all select x.id,t.path||x.id from tree t join public.cargo_units x on x.parent_id=t.id and x.organization_id=v_org where not x.id=any(t.path) and cardinality(t.path)<32
  ) select count(*)>0,coalesce(bool_or(p.regulatory_state<>'GENERAL'),false) into v_has_stock,v_regulated from tree t join lateral public.nodara_inventory_positions(v_org,null,null,null,t.id) p on true;
  if v_has_stock and not v_regulated and p_to_location_id is not null then
   perform public.inventory_move(p_cargo_unit_id,p_to_location_id,coalesce(p_movement_type,'MOVE'),p_notes);
   return v_id;
  end if;
  if v_regulated and exists(with recursive t(id) as (select v_root union all select x.id from public.cargo_units x join t on x.parent_id=t.id where x.organization_id=v_org) select 1 from t join lateral public.nodara_inventory_positions(v_org,null,null,null,t.id) p on true where p.regulatory_state='GENERAL') then raise exception 'Mixed regulatory handling unit requires a controlled repack or regulatory move';end if;
  if v_regulated and upper(coalesce(p_reference_type,''))='INVENTORY' then raise exception 'Regulated stock must move through the FTZ or bonded workflow';end if;
  if v_regulated and exists(select 1 from public.warehouse_locations f where f.id=v_from and f.organization_id=v_org and (coalesce(f.ftz,false) or coalesce(f.bonded,false) or coalesce(f.restricted,false)) and not exists(select 1 from public.warehouse_locations t where t.id=p_to_location_id and t.organization_id=v_org and coalesce(t.ftz,false)=coalesce(f.ftz,false) and coalesce(t.bonded,false)=coalesce(f.bonded,false) and coalesce(t.restricted,false)=coalesce(f.restricted,false))) then raise exception 'Regulated location changes require the applicable regulatory workflow';end if;
  if v_has_stock and p_to_location_id is null then raise exception 'Use a controlled inventory move to change a completed stock location';end if;
 end if;
 if v_regulated then
  if exists(with recursive t(id) as (select v_root union all select x.id from public.cargo_units x join t on x.parent_id=t.id where x.organization_id=v_org) select 1 from t join public.cargo_units c on c.id=t.id where c.inventory_item_id is not null and exists(select 1 from public.inventory_balances b where b.organization_id=v_org and b.inventory_item_id=c.inventory_item_id and b.warehouse_location_id is not distinct from c.warehouse_location_id and b.lot_number is not distinct from c.lot_number and b.quantity_base>0)) then raise exception 'Regulated stock with a posted balance must use the FTZ or bonded movement workflow';end if;
 end if;
 update public.cargo_units set warehouse_location_id=p_to_location_id,current_location_id=null where id=v_root;
 with recursive t(id) as (select v_root union all select x.id from public.cargo_units x join t on x.parent_id=t.id where x.organization_id=v_org and x.job_id=v_job)
 update public.cargo_units set warehouse_location_id=p_to_location_id,current_location_id=null where id in(select id from t) and id<>v_root;

 if p_to_location_id is not null and not v_completed then
  for v_child in with recursive t(id,path) as (select v_root,array[v_root] union all select c.id,t.path||c.id from t join public.cargo_units c on c.parent_id=t.id and c.organization_id=v_org and c.job_id=v_job where cardinality(t.path)<32 and not c.id=any(t.path))
    select id from t order by id
  loop
   perform public.nodara_post_located_stock(v_org,v_child.id,null);
  end loop;
 end if;
 return v_id;
end $function$;
CREATE OR REPLACE FUNCTION public.guard_cargo_release_line_allocation()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare v_org uuid; v_status text; c cargo_units%rowtype; v_allocated numeric:=0; v_customer uuid; v_position record;
begin
 if new.cargo_release_id is null or new.cargo_unit_id is null then raise exception 'Cargo Release line requires a release and cargo unit'; end if;
 if new.requested_quantity is null or new.requested_quantity<=0 then raise exception 'Requested quantity must be greater than zero'; end if;
 select organization_id,status,customer_id into v_org,v_status,v_customer from cargo_releases where id=new.cargo_release_id FOR UPDATE;
 if v_org is null then raise exception 'Cargo Release not found'; end if;
 if not exists(select 1 from organization_members where organization_id=v_org and user_id=auth.uid()) then raise exception 'Not authorized for this Cargo Release'; end if;
 if upper(coalesce(v_status,'')) not in ('DRAFT','ALLOCATED','PICKING','READY') then raise exception 'Cargo Release status does not allow allocation changes'; end if;
 select * into c from cargo_units where id=new.cargo_unit_id and organization_id=v_org for update;
 if not found then raise exception 'Cargo unit not found in this workspace'; end if;
 if v_customer is null then raise exception 'Select a saved customer before allocating stock';end if;
 if exists(select 1 from public.cargo_release_lines l where l.cargo_release_id=new.cargo_release_id and l.staged_at is not null) or exists(select 1 from public.cargo_releases r where r.id=new.cargo_release_id and r.signed_at is not null) then raise exception 'Reopen preparation before changing staged allocation';end if;
 if tg_op='UPDATE' and (new.cargo_unit_id is distinct from old.cargo_unit_id or new.cargo_release_id is distinct from old.cargo_release_id or new.requested_quantity<coalesce(old.picked_quantity,0)) then raise exception 'Allocation source and completed picks cannot be overwritten';end if;
 if new.requested_quantity::text in ('NaN','Infinity','-Infinity') then raise exception 'Requested quantity must be finite';end if;
 -- A previously located, processed general item can be received at the moment of its first reservation.
 if tg_op='INSERT' then
  perform public.nodara_post_located_stock(v_org,c.id,new.cargo_release_id);
  select * into c from cargo_units where id=c.id;
 end if;
 select * into v_position from public.nodara_inventory_positions(v_org,null,null,null,c.id);
 if not found then raise exception 'Select an inventory-bearing cargo level, not packaging';end if;
 if v_customer is not null and v_position.owner_id is distinct from v_customer then raise exception 'Cargo belongs to another customer';end if;
 if new.uom is not null and upper(trim(new.uom))<>upper(trim(c.uom)) then raise exception 'Release unit must match the stock unit';end if;
 if v_position.regulatory_state='FTZ_POSTED' then
   if v_position.stock_state<>'REGULATORY' then raise exception 'FTZ cargo requires review before allocation: %',v_position.review_reason;end if;
 else
   if v_position.regulatory_state<>'GENERAL' then raise exception 'Regulatory review required before allocation: %',v_position.regulatory_state;end if;
   if v_position.stock_state not in ('AVAILABLE','PARTIAL','ALLOCATED') then raise exception 'Cargo requires review before allocation: %',v_position.review_reason;end if;
 end if;
 -- Warehouse cargo itself is releasable inventory. inventory_item_id is optional master-data enrichment,
 -- not a prerequisite for allocation. A parent HU with child cargo is a shell only when its quantity
 -- is not independently maintained.
 if exists(select 1 from cargo_units ch where ch.parent_id=c.id and ch.organization_id=v_org)
    and c.inventory_item_id is null and coalesce(c.quantity,0)<=0 then
   raise exception 'Select the inventory-bearing cargo inside this handling unit';
 end if;
 if coalesce((c.metadata->>'inventory_hold')::boolean,false)=true then raise exception 'Cargo is on hold and cannot be allocated'; end if;
 if upper(coalesce(c.status::text,'')) in ('RELEASED','SHIPPED','DELETED','VOID','CANCELLED') or coalesce(c.quantity,0)<=0 then raise exception 'Cargo unit is not available'; end if;
 select coalesce(sum(l.requested_quantity),0) into v_allocated from cargo_release_lines l join cargo_releases r on r.id=l.cargo_release_id
 where l.cargo_unit_id=new.cargo_unit_id and r.organization_id=v_org and upper(r.status) not in ('CANCELLED','CANCELED','VOID','RELEASED','COMPLETED','CLOSED','DELETED') and (tg_op='INSERT' or l.id<>old.id);
 if v_allocated+new.requested_quantity>coalesce(c.quantity,0) then raise exception 'Requested quantity exceeds available inventory. On hand: %, already allocated: %, requested: %',c.quantity,v_allocated,new.requested_quantity; end if;
 new.organization_id:=v_org; new.part_number:=coalesce(new.part_number,c.part_number); new.sku:=coalesce(new.sku,c.sku); new.lot_number:=coalesce(new.lot_number,c.lot_number); new.serial_number:=coalesce(new.serial_number,c.serial_number); new.uom:=coalesce(new.uom,c.uom);
 return new;
end $function$;
CREATE OR REPLACE FUNCTION public.nodara_inventory_positions(p_organization_id uuid, p_customer_id uuid DEFAULT NULL::uuid, p_inventory_item_id uuid DEFAULT NULL::uuid, p_query text DEFAULT NULL::text, p_cargo_unit_id uuid DEFAULT NULL::uuid)
 RETURNS TABLE(cargo_id uuid, root_id uuid, inventory_item_id uuid, owner_id uuid, owner_name text, sku text, part_number text, description text, uom text, lot_number text, serial_number text, uin text, package_type text, handling_unit text, receipt_id uuid, receipt_number text, receipt_status text, received_at timestamp with time zone, age_source text, manufactured_on date, expires_on date, location_id uuid, location_code text, facility text, stock_role text, quantity numeric, reserved numeric, available numeric, stock_state text, regulatory_state text, regime text, admission_reference text, ftz_identity text, ftz_posted_quantity numeric, zone_status text, inbond text, bond_entry text, hts text, origin text, manufacturer text, review_reason text)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
with recursive
authorized as(select p_organization_id org where auth.uid() is not null and public.is_org_member(p_organization_id)),
base as (
 select c.*,j.customer_id as job_customer, w.id wr_id,w.receipt_number,w.status::text wr_status,w.completed_at,w.received_at wr_received,w.started_at wr_started,w.created_at wr_created,w.compliance_details,
 coalesce(c.metadata->>'inventory_control_level','UNSPECIFIED') role,
 i.owner_entity_id master_owner,i.entity_id legacy_owner,i.base_uom master_uom,i.part_number master_part,i.sku master_sku,i.description master_desc
 from authorized a join public.cargo_units c on c.organization_id=a.org
 join public.jobs j on j.id=c.job_id and j.organization_id=c.organization_id
 left join public.inventory_items i on i.id=c.inventory_item_id and i.organization_id=c.organization_id
 left join lateral(select r.* from public.warehouse_receipts r where r.organization_id=c.organization_id and r.job_id=c.job_id order by (r.id::text=coalesce(c.metadata->>'warehouse_receipt_id','')) desc,r.created_at desc,r.id limit 1) w on true
 where c.quantity>0 and c.status::text in ('received','stored','allocated','picked','hold')
 and (p_customer_id is null or j.customer_id=p_customer_id)
 and (p_inventory_item_id is null or c.inventory_item_id=p_inventory_item_id)
 and (p_cargo_unit_id is null or c.id=p_cargo_unit_id)
 and coalesce(c.metadata->>'inventory_control_level','UNSPECIFIED')<>'PACKAGING'
 and (c.metadata->>'inventory_control_level'='INVENTORY' or c.inventory_item_id is not null or nullif(c.sku,'') is not null or nullif(c.part_number,'') is not null or not exists(select 1 from public.cargo_units k where k.organization_id=c.organization_id and k.parent_id=c.id and k.quantity>0))
),
ancestry as (
 select b.id leaf,b.id node,b.parent_id,b.organization_id,b.job_id,b.warehouse_location_id,b.current_location_id,b.metadata,b.status::text node_status,b.cargo_object_id,b.handling_unit_code,b.uin,b.package_type,0 depth,array[b.id] path
 from base b
 union all
 select a.leaf,c.id,c.parent_id,c.organization_id,c.job_id,c.warehouse_location_id,c.current_location_id,c.metadata,c.status::text,c.cargo_object_id,c.handling_unit_code,c.uin,c.package_type,a.depth+1,a.path||c.id
 from ancestry a join public.cargo_units c on c.id=a.parent_id and c.organization_id=a.organization_id and c.job_id=a.job_id
 where a.depth<31 and not c.id=any(a.path)
),
chain as (
 select a.leaf,(array_agg(a.node order by a.depth desc))[1] root_id,
 (array_agg(coalesce(a.uin,a.handling_unit_code,a.package_type) order by a.depth desc))[1] root_code,
 (array_agg(l.id order by a.depth desc))[1] effective_location,
 count(distinct l.id)>1 or (bool_or(a.parent_id is null and l.id is null) and bool_or(l.id is not null)) location_conflict,
 bool_or(a.node_status='hold' or lower(coalesce(a.metadata->>'inventory_hold','false'))='true') held,
 bool_or(a.node_status not in ('received','stored','allocated','picked','hold') or a.metadata->>'editor_draft'='true') ancestor_unavailable,
 bool_or(a.depth>0 and a.metadata->>'inventory_control_level'='INVENTORY') controlled_ancestor,
 bool_or(a.depth>0 and a.metadata->'wr_details'->'regulatory'->>'regime' in ('FTZ','BONDED','IN_BOND','CUSTOMS_HOLD')) regulated_ancestor,
 bool_or(a.depth>0 and a.metadata->'wr_details'->'regulatory'->>'regime'='CUSTOMS_HOLD') customs_hold_ancestor,
 bool_or(a.depth>0 and exists(select 1 from public.ftz_inventory_identity_cargo ic where ic.organization_id=a.organization_id and ic.cargo_object_id=coalesce(a.cargo_object_id,a.node))) ancestor_ftz_identity,
 bool_or(a.parent_id is null) rooted
 from ancestry a left join public.warehouse_locations l on l.organization_id=a.organization_id and l.id=coalesce(a.warehouse_location_id,a.current_location_id)
 group by a.leaf
),
descendant_check as (
 select b.id,exists(
 with recursive descendants(id,path) as (
  select c.id,array[b.id,c.id] from public.cargo_units c where c.organization_id=b.organization_id and c.job_id=b.job_id and c.parent_id=b.id
  union all select c.id,d.path||c.id from descendants d join public.cargo_units c on c.parent_id=d.id and c.organization_id=b.organization_id and c.job_id=b.job_id where cardinality(d.path)<32 and not c.id=any(d.path)
 ) select 1 from descendants d join public.cargo_units c on c.id=d.id where c.quantity>0 and (c.metadata->>'inventory_control_level'='INVENTORY' or (coalesce(c.metadata->>'inventory_control_level','UNSPECIFIED')<>'PACKAGING' and c.inventory_item_id is not null))
 ) overlap from base b
),
alloc as (
 select l.cargo_unit_id,sum(l.requested_quantity) reserved
 from public.cargo_release_lines l join public.cargo_releases r on r.id=l.cargo_release_id and r.organization_id=l.organization_id
 join base b on b.id=l.cargo_unit_id and b.organization_id=l.organization_id
 where upper(r.status) not in ('CANCELLED','CANCELED','VOID','RELEASED','COMPLETED','CLOSED','DELETED')
 group by l.cargo_unit_id
),
enriched as (
 select b.*,ch.root_id,ch.root_code,ch.effective_location,ch.location_conflict,ch.held,ch.ancestor_unavailable,ch.controlled_ancestor,ch.regulated_ancestor,ch.customs_hold_ancestor,ch.ancestor_ftz_identity,ch.rooted,dc.overlap,
 l.code loc_code,l.facility loc_facility,l.active loc_active,l.ftz loc_ftz,l.bonded loc_bonded,l.restricted loc_restricted,l.picking_enabled loc_pickable,
 e.name customer_name,coalesce(a.reserved,0) alloc_qty,
 public.nodara_stock_iso_date(b.metadata#>>'{wr_details,stock,manufactured_on}') mfg,
 public.nodara_stock_iso_date(b.metadata#>>'{wr_details,stock,expires_on}') exp,
 coalesce(nullif(b.metadata#>>'{wr_details,regulatory,regime}',''),nullif(b.compliance_details#>>'{regulatory,regime}',''),'UNSPECIFIED') declared_regime,
 coalesce(nullif(b.metadata#>>'{wr_details,customs,admission}',''),nullif(b.compliance_details#>>'{customs,admission}','')) declared_admission,
 coalesce(nullif(b.metadata#>>'{wr_details,customs,inbond}',''),nullif(b.compliance_details#>>'{customs,inbond}','')) declared_inbond,
 coalesce(nullif(b.metadata#>>'{wr_details,customs,zone_status}',''),nullif(b.compliance_details#>>'{customs,zone_status}','')) declared_zone,
 coalesce(nullif(b.metadata#>>'{wr_details,regulatory,bond_entry}',''),nullif(b.compliance_details#>>'{regulatory,bond_entry}','')) declared_bond_entry,
 f.identities,f.identity_numbers,f.posted_qty,f.admission_numbers,
 exists(select 1 from public.ftz_admission_receipts fr where fr.organization_id=b.organization_id and fr.warehouse_receipt_id=b.wr_id) wr_ftz,
 exists(select 1 from public.cargo_events it where it.organization_id=b.organization_id and it.cargo_object_id=coalesce(b.cargo_object_id,b.id) and it.event_type='INVENTORY_RECEIVED') posted_general,
 exists(select 1 from public.cr_express_receipts ep where ep.organization_id=b.organization_id and ep.cargo_unit_id=b.id and ep.warehouse_receipt_id=b.wr_id and ep.customer_id=b.job_customer and ep.uom=b.uom and ep.quantity>=b.quantity) express_verified
 from base b join chain ch on ch.leaf=b.id join descendant_check dc on dc.id=b.id
 left join alloc a on a.cargo_unit_id=b.id
 left join public.warehouse_locations l on l.id=ch.effective_location and l.organization_id=b.organization_id
 left join public.entities e on e.id=b.job_customer and e.organization_id=b.organization_id
 left join lateral(
  select count(distinct x.id) identities,string_agg(distinct x.identity_number,', ') identity_numbers,
   sum(x.balance) posted_qty,string_agg(distinct x.admission_number,', ') admission_numbers
  from (
   select i.id,i.identity_number,coalesce(fa.cbp_admission_number,fa.admission_number) admission_number,
   coalesce((select sum(le.quantity_delta) from public.ftz_inventory_ledger le where le.organization_id=b.organization_id and le.inventory_identity_id=i.id and le.cargo_object_id=ic.cargo_object_id and upper(trim(le.uom))=upper(trim(b.uom))),0) balance
   from public.ftz_inventory_identity_cargo ic join public.ftz_inventory_identities i on i.id=ic.inventory_identity_id and i.organization_id=b.organization_id join public.ftz_admissions fa on fa.id=i.admission_id and fa.organization_id=b.organization_id
   where ic.organization_id=b.organization_id and ic.cargo_object_id=coalesce(b.cargo_object_id,b.id)
  ) x
 ) f on true
),
qualified as (
 select z.*,
 case
 when z.declared_regime='CUSTOMS_HOLD' or z.customs_hold_ancestor then 'CUSTOMS_HOLD'
 when coalesce(z.identities,0)>0 then case when z.identities=1 and z.posted_qty=z.quantity then 'FTZ_POSTED' else 'FTZ_REVIEW' end
 when z.wr_ftz or z.loc_ftz or z.ancestor_ftz_identity or z.declared_regime='FTZ' or z.declared_admission is not null or z.declared_zone is not null then 'FTZ_PENDING'
 when z.loc_bonded or z.declared_regime in ('BONDED','IN_BOND') or z.declared_bond_entry is not null or (z.declared_inbond is not null and z.declared_regime<>'DOMESTIC') then 'BONDED_REVIEW'
 when z.regulated_ancestor or z.loc_restricted or z.declared_regime not in ('DOMESTIC','UNSPECIFIED') then 'REGULATORY_REVIEW'
 else 'GENERAL' end regulatory,
 case when z.role='INVENTORY' then 'INVENTORY' when z.inventory_item_id is not null and not exists(select 1 from public.cargo_units ch where ch.organization_id=z.organization_id and ch.parent_id=z.id and ch.quantity>0) then 'LEGACY_STOCK' when z.role='UNSPECIFIED' and z.wr_status='completed' and z.inventory_item_id is null and not exists(select 1 from public.cargo_units ch where ch.organization_id=z.organization_id and ch.parent_id=z.id and ch.quantity>0) then 'INVENTORY' else 'UNSPECIFIED' end resolved_role
 from enriched z
),
states as (
 select z.*,
 case
 when not z.rooted or z.controlled_ancestor or z.overlap or z.resolved_role='UNSPECIFIED' then 'REVIEW'
 when z.held or z.metadata#>>'{wr_details,stock,condition}' in ('DAMAGED','QUARANTINE','QC_HOLD') then 'HOLD'
 when z.ancestor_unavailable or z.processing_status<>'processed' or z.metadata->>'editor_draft'='true' or (z.wr_status is distinct from 'completed' and not (z.wr_status='receiving' and z.express_verified)) then 'RECEIVING'
 when z.job_customer is null or (coalesce(z.master_owner,z.legacy_owner) is not null and coalesce(z.master_owner,z.legacy_owner) is distinct from z.job_customer) then 'REVIEW'
 when z.inventory_item_id is not null and (z.master_uom is null or upper(trim(z.master_uom))<>upper(trim(z.uom))) then 'REVIEW'
 when z.exp is not null and z.exp<current_date then 'EXPIRED'
 when z.metadata#>>'{wr_details,stock,expires_on}' is not null and z.exp is null then 'REVIEW'
 when z.mfg is not null and z.exp is not null and z.exp<z.mfg then 'REVIEW'
 when z.location_conflict or z.effective_location is null or z.loc_active is distinct from true or z.loc_pickable is distinct from true then 'LOCATION_REVIEW'
 when z.regulatory<>'GENERAL' then 'REGULATORY'
 when z.inventory_item_id is not null and not exists(select 1 from public.inventory_balances ib where ib.organization_id=z.organization_id and ib.inventory_item_id=z.inventory_item_id and ib.warehouse_location_id is not distinct from z.warehouse_location_id and ib.lot_number is not distinct from z.lot_number and ib.quantity_base>=(
 select coalesce(sum(cc.quantity),z.quantity) from public.cargo_units cc
 where cc.organization_id=z.organization_id and cc.inventory_item_id=z.inventory_item_id and cc.warehouse_location_id is not distinct from z.warehouse_location_id and cc.lot_number is not distinct from z.lot_number
 and cc.quantity>0 and cc.status::text in ('received','stored','allocated','picked','hold') and cc.processing_status='processed'
 and coalesce(cc.metadata->>'inventory_control_level','UNSPECIFIED')<>'PACKAGING' and coalesce(cc.metadata->>'editor_draft','false')<>'true'
 and (exists(select 1 from public.warehouse_receipts ww where ww.organization_id=cc.organization_id and ww.job_id=cc.job_id and ww.status::text='completed') or exists(select 1 from public.cr_express_receipts ep where ep.organization_id=cc.organization_id and ep.cargo_unit_id=cc.id))
 )) then 'BALANCE_REVIEW'
 when z.alloc_qty>=z.quantity then 'ALLOCATED'
 when z.alloc_qty>0 then 'PARTIAL'
 else 'AVAILABLE' end state
 from qualified z
)
select z.id,z.root_id,z.inventory_item_id,z.job_customer,z.customer_name,
 coalesce(z.sku,z.master_sku),coalesce(z.part_number,z.master_part),coalesce(z.description,z.master_desc),z.uom,z.lot_number,z.serial_number,z.uin,z.package_type,z.root_code,
 z.wr_id,z.receipt_number,z.wr_status,coalesce(z.wr_received,z.completed_at,z.wr_started,z.wr_created,z.created_at),
 case when z.wr_received is not null then 'RECEIVED_AT' when z.completed_at is not null then 'COMPLETED_AT' when z.wr_started is not null then 'STARTED_AT' else 'RECORDED_AT' end,
 z.mfg,z.exp,z.effective_location,z.loc_code,z.loc_facility,z.resolved_role,z.quantity,greatest(0,z.alloc_qty),
 case when z.state in ('AVAILABLE','PARTIAL') then greatest(0,z.quantity-z.alloc_qty) else 0 end,
 z.state,z.regulatory,z.declared_regime,coalesce(z.admission_numbers,z.declared_admission),z.identity_numbers,z.posted_qty,z.declared_zone,z.declared_inbond,z.declared_bond_entry,
 z.metadata#>>'{wr_details,customs,hts}',z.metadata#>>'{wr_details,customs,origin}',z.metadata#>>'{wr_details,customs,manufacturer}',
 case z.state
 when 'HOLD' then 'Inventory, condition or parent handling unit is on hold'
 when 'BALANCE_REVIEW' then 'Inventory balance is missing or lower than physical quantity; reconcile before release'
 when 'REVIEW' then case when not z.rooted then 'Invalid containment chain' when z.controlled_ancestor or z.overlap then 'Overlapping stock-control levels' when z.resolved_role='UNSPECIFIED' then 'Choose the inventory-control level' when z.job_customer is null then 'Assign the inventory owner/customer' when z.inventory_item_id is not null and (z.master_uom is null or upper(trim(z.master_uom))<>upper(trim(z.uom))) then 'Stock UOM differs from Part Master' else 'Verify owner, lot or date details' end
 when 'RECEIVING' then 'Complete receiving and process the cargo'
 when 'EXPIRED' then 'Recorded expiration date has passed'
 when 'LOCATION_REVIEW' then case when z.location_conflict then 'Nested location conflicts with outer handling unit; move or reconcile the parent' else 'Assign an active pick-enabled warehouse location' end
 when 'REGULATORY' then case z.regulatory when 'FTZ_POSTED' then 'FTZ stock; use authorized disposition workflow' when 'FTZ_PENDING' then 'FTZ admission / posting review required' when 'FTZ_REVIEW' then 'Physical quantity and FTZ identity ledger require reconciliation' when 'BONDED_REVIEW' then 'Bonded or in-bond review required' else 'Regulatory clearance review required' end
 when 'ALLOCATED' then 'Committed to open release'
 else null end
from states z
where trim(coalesce(p_query,''))='' or strpos(lower(concat_ws(' ',z.sku,z.master_sku,z.part_number,z.master_part,z.description,z.master_desc,z.receipt_number,z.lot_number,z.serial_number,z.uin,z.root_code,z.loc_code,z.customer_name,z.identity_numbers,z.declared_inbond,z.declared_admission,z.declared_bond_entry,z.declared_zone)),lower(left(trim(p_query),200)))>0
$function$;

create or replace function public.nodara_cr_allocator_browser(
 p_id uuid,p_customer uuid default null,p_query text default null,p_wr text default null,p_part text default null,
 p_view text default 'all',p_regime text default 'all',p_strategy text default 'FIFO',p_group text default null,
 p_product text default null,p_offset integer default 0,p_limit integer default 25
) returns jsonb language sql stable set search_path='' as $$
with r as materialized (
 select id,organization_id,customer_id from public.cargo_releases where id=p_id and auth.uid() is not null and public.is_org_member(organization_id)
), base as materialized (
 select p.*,c.handling_unit_code leaf_handling,c.parent_id,c.weight_lb,c.length_in,c.width_in,c.height_in,c.gross_weight_basis,c.dimension_basis,c.metadata,
 coalesce(p.receipt_id::text,'unlinked:'||p.root_id::text) group_key,
 coalesce(p.inventory_item_id::text,case when nullif(trim(coalesce(p.part_number,p.sku,'')),'') is not null then lower(trim(coalesce(p.part_number,p.sku))) else p.cargo_id::text end)||':'||upper(p.uom) product_key,
 case when p.regulatory_state='FTZ_POSTED' and p.stock_state='REGULATORY' then greatest(0,least(p.quantity,coalesce(p.ftz_posted_quantity,0))-p.reserved)
 when p.regulatory_state='GENERAL' then p.available else 0 end posted_available,
 case when p.regulatory_state='GENERAL' and p.receipt_status='receiving' and p.location_id is not null and p.stock_state in ('RECEIVING','REVIEW') then public.nodara_located_stock_ready(r.organization_id,p.cargo_id) else false end located_ready
 from r cross join lateral public.nodara_inventory_positions(r.organization_id,p_customer,null,null,null) p
 join public.cargo_units c on c.id=p.cargo_id and c.organization_id=r.organization_id
 where (coalesce(p_regime,'all')='all' or (p_regime='general' and p.regulatory_state='GENERAL') or (p_regime='regulated' and p.regulatory_state<>'GENERAL'))
 and (nullif(btrim(p_query),'') is null or strpos(lower(concat_ws(' ',p.owner_name,p.receipt_number,p.sku,p.part_number,p.description,p.lot_number,p.serial_number,p.uin,p.handling_unit,c.handling_unit_code,p.location_code,p.admission_reference,p.ftz_identity,p.inbond,p.bond_entry)),lower(left(btrim(p_query),200)))>0)
 and (nullif(btrim(p_wr),'') is null or strpos(lower(coalesce(p.receipt_number,'')),lower(left(btrim(p_wr),200)))>0)
 and (nullif(btrim(p_part),'') is null or strpos(lower(concat_ws(' ',p.part_number,p.sku)),lower(left(btrim(p_part),200)))>0)
 and (p_group is null or coalesce(p.receipt_id::text,'unlinked:'||p.root_id::text)=p_group)
), positions as materialized (
 select b.*,case when located_ready then greatest(0,quantity-reserved) else posted_available end allocatable from base b
), filtered as materialized (
 select * from positions where (p_product is null or product_key=p_product) and case coalesce(p_view,'all') when 'eligible' then allocatable>0 when 'review' then allocatable<=0 else true end
), unit_groups as (
 select group_key,uom,sum(quantity) qty,sum(allocatable) available from filtered group by group_key,uom
), unit_roll as (
 select group_key,jsonb_agg(jsonb_build_object('uom',uom,'quantity',qty,'available',available) order by uom) units from unit_groups group by group_key
), summaries as (
 select f.group_key,f.receipt_id,f.receipt_number,f.owner_id,f.owner_name,min(f.received_at) received_at,min(f.expires_on) expires_on,count(*) line_count,
 count(*) filter(where f.allocatable>0) eligible_count,count(*) filter(where f.allocatable<=0) review_count,count(distinct f.root_id) handling_units,
 count(*) filter(where f.located_ready) located_count, min(f.location_code) first_location,count(distinct f.location_id) locations,ur.units
 from filtered f join unit_roll ur on ur.group_key=f.group_key
 group by f.group_key,f.receipt_id,f.receipt_number,f.owner_id,f.owner_name,ur.units
), group_page as (
 select * from summaries order by (eligible_count>0) desc,case when upper(p_strategy)='FEFO' then expires_on end nulls last,received_at nulls last,group_key
 offset greatest(coalesce(p_offset,0),0) limit least(100,greatest(coalesce(p_limit,25),1))
), line_page as (
 select * from filtered where p_group is not null
 order by (allocatable>0) desc,case when upper(p_strategy)='FEFO' then expires_on end nulls last,received_at nulls last,cargo_id
 offset greatest(coalesce(p_offset,0),0) limit least(100,greatest(coalesce(p_limit,25),1))
)
select jsonb_build_object(
 'groups',case when p_group is null then coalesce((select jsonb_agg(to_jsonb(g) order by (g.eligible_count>0) desc,case when upper(p_strategy)='FEFO' then g.expires_on end nulls last,g.received_at nulls last,g.group_key) from group_page g),'[]') else '[]'::jsonb end,
 'rows',coalesce((select jsonb_agg(to_jsonb(f) order by (f.allocatable>0) desc,case when upper(p_strategy)='FEFO' then f.expires_on end nulls last,f.received_at nulls last,f.cargo_id) from line_page f),'[]'),
 'total',case when p_group is null then (select count(*) from summaries) else (select count(*) from filtered) end,
 'counts',jsonb_build_object('all',(select count(*) from positions),'eligible',(select count(*) from positions where allocatable>0),'review',(select count(*) from positions where allocatable<=0),'located',(select count(*) from positions where located_ready)),
 'customer_id',(select customer_id from r)
)
$$;
revoke all on function public.nodara_cr_allocator_browser(uuid,uuid,text,text,text,text,text,text,text,text,integer,integer) from public,anon;
grant execute on function public.nodara_cr_allocator_browser(uuid,uuid,text,text,text,text,text,text,text,text,integer,integer) to authenticated;

create or replace function public.nodara_enrich_cargo_evidence_document()
returns trigger language plpgsql set search_path='' as $$
declare c public.cargo_units; w uuid; root uuid; loc uuid;
begin
 if upper(coalesce(new.category,''))='PHOTO' and (new.cargo_unit_id is not null or new.cargo_object_id is not null) then
  select * into c from public.cargo_units where organization_id=new.organization_id and (case when new.cargo_unit_id is not null then id=new.cargo_unit_id else cargo_object_id=new.cargo_object_id end) order by created_at desc limit 1;
  if not found then raise exception 'Cargo photo must belong to a cargo item in this workspace';end if;
  if new.cargo_object_id is not null and c.cargo_object_id is distinct from new.cargo_object_id and c.id is distinct from new.cargo_object_id then raise exception 'Cargo photo identifiers do not match';end if;
  if new.warehouse_receipt_id is not null and not exists(select 1 from public.warehouse_receipts wr where wr.id=new.warehouse_receipt_id and wr.organization_id=c.organization_id and wr.job_id=c.job_id) then raise exception 'Cargo photo must belong to the item warehouse receipt';end if;
  select id into w from public.warehouse_receipts where organization_id=c.organization_id and job_id=c.job_id order by (id::text=coalesce(c.metadata->>'warehouse_receipt_id','')) desc,created_at desc,id limit 1;
  root:=public.nodara_cargo_root(c.id);
  select coalesce(warehouse_location_id,current_location_id) into loc from public.cargo_units where id=root;
  new.cargo_unit_id:=c.id; new.cargo_object_id:=coalesce(c.cargo_object_id,new.cargo_object_id);new.job_id:=c.job_id;new.warehouse_receipt_id:=coalesce(new.warehouse_receipt_id,w);
  new.metadata:=coalesce(new.metadata,'{}')||jsonb_build_object('evidence_snapshot',jsonb_build_object('cargo_unit_id',c.id,'cargo_object_id',c.cargo_object_id,'handling_unit_code',c.handling_unit_code,'uin',c.uin,'part_number',c.part_number,'sku',c.sku,'description',c.description,'package_type',c.package_type,'gross_weight_lb',c.weight_lb,'length_in',c.length_in,'width_in',c.width_in,'height_in',c.height_in,'warehouse_location_id',loc,'captured_at',now()));
 end if;
 return new;
end $$;
