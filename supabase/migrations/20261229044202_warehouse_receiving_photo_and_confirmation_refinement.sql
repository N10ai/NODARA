create or replace function public.nodara_post_located_stock(p_org uuid,p_cargo uuid,p_release uuid default null)
returns boolean language plpgsql security definer set search_path='' as $$
declare c public.cargo_units; w public.warehouse_receipts; own uuid; anc uuid[]; loc uuid;root uuid;posted uuid;
begin
 if auth.uid() is null or not public.is_org_member(p_org) then raise exception 'Workspace access required';end if;
 if not public.nodara_located_stock_ready(p_org,p_cargo) then return false;end if;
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
 if v_from is not distinct from p_to_location_id and p_to_location_id is not null
 and not exists(select 1 from public.warehouse_receipts w where w.organization_id=v_org and w.job_id=v_job and w.status::text='completed') then
  for v_child in with recursive t(id,path) as (select v_root,array[v_root] union all select c.id,t.path||c.id from t join public.cargo_units c on c.parent_id=t.id and c.organization_id=v_org and c.job_id=v_job where cardinality(t.path)<32 and not c.id=any(t.path))
   select id from t order by id
  loop perform public.nodara_post_located_stock(v_org,v_child.id,null);end loop;
  return null;
 end if;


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
create or replace function public.nodara_enrich_cargo_evidence_document()
returns trigger language plpgsql set search_path='' as $$
declare c public.cargo_units; w uuid; root uuid; loc uuid;
begin
 if upper(coalesce(new.category,''))='PHOTO' and (new.cargo_unit_id is not null or new.cargo_object_id is not null) then
  select * into c from public.cargo_units where organization_id=new.organization_id and (case when new.cargo_unit_id is not null then id=new.cargo_unit_id else cargo_object_id=new.cargo_object_id end) order by created_at desc limit 1;
  if not found then if new.cargo_unit_id is not null then raise exception 'Cargo photo must belong to a cargo item in this workspace';else return new;end if;end if;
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

-- Repair only exact, unambiguous historical item references. Preserve the original snapshots and files.
with candidates as (
 select d.id document_id,c.id cargo_id,c.cargo_object_id,c.job_id,
  coalesce(d.warehouse_receipt_id,(select case when count(*)=1 then (array_agg(w.id))[1] end from public.warehouse_receipts w where w.organization_id=d.organization_id and w.job_id=c.job_id)) wr_id
 from public.documents d join public.cargo_units c on c.organization_id=d.organization_id and (
  (d.cargo_object_id is not null and c.cargo_object_id=d.cargo_object_id)
  or (d.cargo_object_id is null and d.metadata#>>'{evidence_snapshot,cargo_unit_id}'=c.id::text)
 )
 where d.cargo_unit_id is null and (upper(coalesce(d.category,d.document_type,''))='PHOTO' or upper(coalesce(d.document_type,'')) like '%PHOTO%')
 and (d.job_id is null or d.job_id=c.job_id)
 and (d.warehouse_receipt_id is null or exists(select 1 from public.warehouse_receipts w where w.id=d.warehouse_receipt_id and w.organization_id=d.organization_id and w.job_id=c.job_id))
), exact_matches as (select document_id from candidates group by document_id having count(*)=1)
update public.documents d set cargo_unit_id=c.cargo_id,cargo_object_id=coalesce(d.cargo_object_id,c.cargo_object_id),job_id=coalesce(d.job_id,c.job_id),warehouse_receipt_id=coalesce(d.warehouse_receipt_id,c.wr_id)
from candidates c join exact_matches e on e.document_id=c.document_id where d.id=c.document_id and d.cargo_unit_id is null;
