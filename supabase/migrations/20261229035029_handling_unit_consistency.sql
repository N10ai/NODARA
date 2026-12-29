
-- Physical location authority belongs to the outermost handling unit.
-- Keep historical ledger bucket keys intact until an authorized stock movement.
create or replace function public.nodara_cargo_root(p_id uuid)
returns uuid language sql stable set search_path='' as $$
 with recursive tree as (
  select id,parent_id,organization_id,job_id,array[id] path from public.cargo_units where id=p_id
  union all
  select c.id,c.parent_id,c.organization_id,c.job_id,t.path||c.id from tree t
  join public.cargo_units c on c.id=t.parent_id and c.organization_id=t.organization_id and c.job_id=t.job_id
  where not c.id=any(t.path) and cardinality(t.path)<32
 ) select id from tree where parent_id is null
$$;
revoke all on function public.nodara_cargo_root(uuid) from public,anon;
grant execute on function public.nodara_cargo_root(uuid) to authenticated;

create or replace function public.nodara_guard_cargo_structure()
returns trigger language plpgsql security definer set search_path='' as $$
declare root uuid; root_loc uuid; master record; owner uuid; role text:=coalesce(new.metadata->>'inventory_control_level','UNSPECIFIED'); controlling boolean; structure_changed boolean:=true; location_changed boolean:=true;
begin
 if tg_op='UPDATE' then
  structure_changed:=(old.organization_id,old.job_id,old.parent_id,old.inventory_item_id,old.uom,old.metadata->>'inventory_control_level') is distinct from (new.organization_id,new.job_id,new.parent_id,new.inventory_item_id,new.uom,new.metadata->>'inventory_control_level');
  location_changed:=(old.parent_id,old.warehouse_location_id,old.current_location_id) is distinct from (new.parent_id,new.warehouse_location_id,new.current_location_id);
  if not structure_changed and not location_changed then return new;end if;
 end if;
 -- Serialize structural edits within the job so concurrent parent/child controls cannot overlap.
 perform 1 from public.jobs where id=new.job_id and organization_id=new.organization_id for update;
 if not found then raise exception 'Cargo job does not belong to this workspace';end if;
 if new.parent_id is not null then
  if not exists(select 1 from public.cargo_units p where p.id=new.parent_id and p.organization_id=new.organization_id and p.job_id=new.job_id) then raise exception 'Parent handling unit must belong to the same warehouse job';end if;
  root:=public.nodara_cargo_root(new.parent_id);
  if root is null or root=new.id or exists(
   with recursive a(id,parent_id,path) as (select p.id,p.parent_id,array[p.id] from public.cargo_units p where p.id=new.parent_id union all select p.id,p.parent_id,a.path||p.id from a join public.cargo_units p on p.id=a.parent_id where not p.id=any(a.path) and cardinality(a.path)<32)
   select 1 from a where id=new.id
  ) then raise exception 'Invalid or circular handling-unit hierarchy';end if;
  select coalesce(warehouse_location_id,current_location_id) into root_loc from public.cargo_units where id=root;
  if location_changed and coalesce(new.warehouse_location_id,new.current_location_id) is not null and coalesce(new.warehouse_location_id,new.current_location_id) is distinct from root_loc then
   raise exception 'Contents inherit the outer handling unit location. Move or repack the parent instead.';
  end if;
 end if;
 if not structure_changed then return new;end if;
 if role not in ('INVENTORY','PACKAGING','UNSPECIFIED') then raise exception 'Invalid inventory control role';end if;
 if new.inventory_item_id is not null then
  if role='PACKAGING' then raise exception 'Packaging cannot be linked to a Part Master. Select Inventory at the merchandise level.';end if;
  select i.base_uom,coalesce(i.owner_entity_id,i.entity_id) master_owner into master from public.inventory_items i where i.id=new.inventory_item_id and i.organization_id=new.organization_id;
  select customer_id into owner from public.jobs where id=new.job_id and organization_id=new.organization_id;
  if not found or master.base_uom is null or upper(trim(master.base_uom)) is distinct from upper(trim(new.uom)) then raise exception 'Stock unit must match the selected Part Master base UOM';end if;
  if master.master_owner is not null and master.master_owner is distinct from owner then raise exception 'Part Master belongs to a different inventory owner';end if;
  -- Legacy unspecified rows can still be edited, but new links explicitly control stock.
  new.metadata:=coalesce(new.metadata,'{}')||jsonb_build_object('inventory_control_level','INVENTORY');
  role:='INVENTORY';
 end if;
 controlling:=role='INVENTORY';
 if (controlling or exists(with recursive d(id,path) as (select c.id,array[c.id] from public.cargo_units c where c.parent_id=new.id union all select c.id,d.path||c.id from d join public.cargo_units c on c.parent_id=d.id where not c.id=any(d.path) and cardinality(d.path)<32) select 1 from d join public.cargo_units c on c.id=d.id where c.metadata->>'inventory_control_level'='INVENTORY' or c.inventory_item_id is not null)) and exists(
  with recursive a(id,parent_id,metadata,inventory_item_id,path) as (
   select c.id,c.parent_id,c.metadata,c.inventory_item_id,array[c.id] from public.cargo_units c where c.id=new.parent_id
   union all select c.id,c.parent_id,c.metadata,c.inventory_item_id,a.path||c.id from a join public.cargo_units c on c.id=a.parent_id where not c.id=any(a.path) and cardinality(a.path)<32
  ) select 1 from a where metadata->>'inventory_control_level'='INVENTORY' or inventory_item_id is not null
 ) then raise exception 'The parent already controls inventory. Mark the parent as packaging or keep its contents informational.';end if;
 if controlling and exists(
  with recursive d(id,metadata,inventory_item_id,path) as (
   select c.id,c.metadata,c.inventory_item_id,array[c.id] from public.cargo_units c where c.parent_id=new.id
   union all select c.id,c.metadata,c.inventory_item_id,d.path||c.id from d join public.cargo_units c on c.parent_id=d.id where not c.id=any(d.path) and cardinality(d.path)<32
  ) select 1 from d where metadata->>'inventory_control_level'='INVENTORY' or inventory_item_id is not null
 ) then raise exception 'Contents already control inventory. Keep this outer handling unit as packaging.';end if;
 return new;
end $$;
revoke all on function public.nodara_guard_cargo_structure() from public,anon,authenticated;
create trigger aa_nodara_cargo_structure before insert or update of organization_id,job_id,parent_id,inventory_item_id,uom,metadata,warehouse_location_id,current_location_id on public.cargo_units for each row execute function public.nodara_guard_cargo_structure();

-- A Part Master unit/owner cannot be redefined after it has been used for physical stock.
create or replace function public.nodara_guard_used_master() returns trigger language plpgsql security definer set search_path='' as $$
begin
 if (upper(trim(old.base_uom)),coalesce(old.owner_entity_id,old.entity_id)) is distinct from (upper(trim(new.base_uom)),coalesce(new.owner_entity_id,new.entity_id)) and
 (exists(select 1 from public.cargo_units c where c.inventory_item_id=old.id) or exists(select 1 from public.inventory_balances b where b.inventory_item_id=old.id)) then
 raise exception 'This Part Master is already used by cargo. Create a separate Part Master or reconcile its inventory before changing its unit or owner.';
 end if;
 return new;
end $$;
revoke all on function public.nodara_guard_used_master() from public,anon,authenticated;
create trigger nodara_used_master_guard before update of base_uom,owner_entity_id,entity_id on public.inventory_items for each row execute function public.nodara_guard_used_master();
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
 case when z.role='INVENTORY' then 'INVENTORY' when z.inventory_item_id is not null and not exists(select 1 from public.cargo_units ch where ch.organization_id=z.organization_id and ch.parent_id=z.id and ch.quantity>0) then 'LEGACY_STOCK' else 'UNSPECIFIED' end resolved_role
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
CREATE OR REPLACE FUNCTION public.nodara_cr_line_context(p_id uuid)
 RETURNS TABLE(line_id uuid, location_code text, handling_path text, handling_code text, serialized boolean, inventory_linked boolean, handling_codes text[])
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
with recursive eligible as (
 select l.id,l.cargo_unit_id,l.release_source_warehouse_location_id,r.organization_id,r.status
 from public.cargo_release_lines l join public.cargo_releases r on r.id=l.cargo_release_id and r.organization_id=l.organization_id
 where r.id=p_id and auth.uid() is not null and public.nodara_is_org_member(r.organization_id)
), ancestors as (
 select l.id line_id,c.id,c.parent_id,c.job_id,c.organization_id,c.warehouse_location_id,c.current_location_id,c.handling_unit_code,c.uin,c.package_type,c.serial_number,c.track_individually,c.inventory_item_id,0 depth,array[c.id] path
 from eligible l join public.cargo_units c on c.id=l.cargo_unit_id and c.organization_id=l.organization_id
 union all
 select a.line_id,c.id,c.parent_id,c.job_id,c.organization_id,c.warehouse_location_id,c.current_location_id,c.handling_unit_code,c.uin,c.package_type,c.serial_number,c.track_individually,c.inventory_item_id,a.depth+1,a.path||c.id
 from ancestors a join public.cargo_units c on c.id=a.parent_id and c.organization_id=a.organization_id and c.job_id=a.job_id
 where a.depth<31 and not c.id=any(a.path)
), rolled as (
 select a.line_id,(array_agg(coalesce(a.warehouse_location_id,a.current_location_id) order by a.depth desc))[1] loc,
 string_agg(coalesce(nullif(a.handling_unit_code,''),nullif(a.uin,''),a.package_type), ' / ' order by a.depth desc) handling_path,
 (array_agg(coalesce(nullif(a.handling_unit_code,''),nullif(a.uin,'')) order by a.depth) filter(where coalesce(nullif(a.handling_unit_code,''),nullif(a.uin,'')) is not null))[1] handling_code,
 coalesce(bool_or(coalesce(a.track_individually,false) or nullif(a.serial_number,'') is not null) filter(where depth=0),false) serialized,
 coalesce(bool_or(a.inventory_item_id is not null) filter(where depth=0),false) inventory_linked,
 array_remove(array_agg(upper(nullif(btrim(a.handling_unit_code),''))),null)||array_remove(array_agg(upper(nullif(btrim(a.uin),''))),null) handling_codes
 from ancestors a group by a.line_id
)
select e.id,l.code,t.handling_path,t.handling_code,coalesce(t.serialized,false),coalesce(t.inventory_linked,false),coalesce(t.handling_codes,array[]::text[])
from eligible e left join rolled t on t.line_id=e.id
left join public.warehouse_locations l on l.organization_id=e.organization_id and l.id=coalesce(case when e.status='RELEASED' then e.release_source_warehouse_location_id end,t.loc)
$function$;
CREATE OR REPLACE FUNCTION public.nodara_guard_location_capacity()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare loc public.warehouse_locations%rowtype; occupied_volume numeric:=0; incoming_volume numeric; fits boolean; unit_count numeric:=greatest(1,coalesce(new.quantity,1));
begin
 if new.warehouse_location_id is null then return new; end if;
 select * into loc from public.warehouse_locations where id=new.warehouse_location_id and organization_id=new.organization_id and active=true for update;
 if not found then raise exception 'Storage location is inactive or does not exist.'; end if;
 if new.parent_id is not null then return new; end if;
 if coalesce(loc.length_in,0)<=0 or coalesce(loc.width_in,0)<=0 or coalesce(loc.height_in,0)<=0
 or coalesce(new.length_in,0)<=0 or coalesce(new.width_in,0)<=0 or coalesce(new.height_in,0)<=0 then return new; end if;
 fits:=(new.length_in<=loc.length_in and new.width_in<=loc.width_in and new.height_in<=loc.height_in)
 or (new.length_in<=loc.length_in and new.height_in<=loc.width_in and new.width_in<=loc.height_in)
 or (new.width_in<=loc.length_in and new.length_in<=loc.width_in and new.height_in<=loc.height_in)
 or (new.width_in<=loc.length_in and new.height_in<=loc.width_in and new.length_in<=loc.height_in)
 or (new.height_in<=loc.length_in and new.length_in<=loc.width_in and new.width_in<=loc.height_in)
 or (new.height_in<=loc.length_in and new.width_in<=loc.width_in and new.length_in<=loc.height_in);
 if not fits then raise exception 'Cargo unit dimensions % x % x % in do not fit location % (% x % x % in).',new.length_in,new.width_in,new.height_in,loc.code,loc.length_in,loc.width_in,loc.height_in; end if;
 incoming_volume:=new.length_in*new.width_in*new.height_in*unit_count;
 select coalesce(sum(c.length_in*c.width_in*c.height_in*greatest(1,coalesce(c.quantity,1))),0) into occupied_volume
 from public.cargo_units c where c.warehouse_location_id=new.warehouse_location_id and c.id is distinct from new.id
 and upper(coalesce(c.status::text,'')) not in ('RELEASED','DELETED','CANCELLED','VOID','SHIPPED')
 and coalesce(c.length_in,0)>0 and coalesce(c.width_in,0)>0 and coalesce(c.height_in,0)>0
 and c.parent_id is null;
 if occupied_volume+incoming_volume > loc.length_in*loc.width_in*loc.height_in then
 raise exception 'Cargo does not fit in location %. % physical units require approximately % ft3; approximately % ft3 remains.',loc.code,unit_count,round((incoming_volume/1728)::numeric,1),round(((loc.length_in*loc.width_in*loc.height_in-occupied_volume)/1728)::numeric,1); end if;
 return new;
end $function$;
CREATE OR REPLACE FUNCTION public.inventory_move(p_cargo_unit_id uuid, p_to_location_id uuid, p_reason text DEFAULT NULL::text, p_notes text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_org uuid;
  c cargo_units%rowtype;
  r record;
begin
  select organization_id into v_org
  from cargo_units
  where id=p_cargo_unit_id and public.is_org_member(organization_id);
  if v_org is null then raise exception 'No workspace found'; end if;

  select * into c
  from cargo_units
  where id=public.nodara_cargo_root(p_cargo_unit_id) and organization_id=v_org
  for update;
  if not found then raise exception 'Cargo unit not found'; end if;

  if p_to_location_id is null or not exists(
    select 1 from warehouse_locations
    where id=p_to_location_id and organization_id=v_org and active=true and not coalesce(ftz,false) and not coalesce(bonded,false) and not coalesce(restricted,false)
  ) then raise exception 'Target warehouse location is invalid or inactive'; end if;

  if exists(
    with recursive descendants(id,path) as (
      select c.id,array[c.id] union all select x.id,d.path||x.id from descendants d join cargo_units x on x.parent_id=d.id and x.organization_id=v_org where not x.id=any(d.path) and cardinality(d.path)<32
    ) select 1 from descendants d join lateral public.nodara_inventory_positions(v_org,null,null,null,d.id) p on true
    where p.regulatory_state<>'GENERAL' or p.stock_state in ('RECEIVING','REVIEW','BALANCE_REVIEW')
  ) then raise exception 'Regulated or unposted inventory must use its specific workflow';end if;
  for r in
    with recursive subtree as (
      select id,inventory_item_id,quantity,warehouse_location_id,lot_number,status,processing_status
      from cargo_units where id=c.id and organization_id=v_org
      union all
      select x.id,x.inventory_item_id,x.quantity,x.warehouse_location_id,x.lot_number,x.status,x.processing_status
      from cargo_units x join subtree s on x.parent_id=s.id
      where x.organization_id=v_org
    )
    select inventory_item_id,warehouse_location_id,lot_number,sum(quantity) qty
    from subtree
    where inventory_item_id is not null and coalesce(quantity,0)>0 and status::text in ('received','stored','allocated','picked','hold') and processing_status='processed'
    group by inventory_item_id,warehouse_location_id,lot_number
  loop
    if r.warehouse_location_id is distinct from p_to_location_id then
      update inventory_balances
      set quantity_base=quantity_base-r.qty,updated_at=now()
      where organization_id=v_org
        and inventory_item_id=r.inventory_item_id
        and warehouse_location_id is not distinct from r.warehouse_location_id
        and lot_number is not distinct from r.lot_number
        and quantity_base>=r.qty;
      if not found then raise exception 'Inventory balance is missing or insufficient for this move'; end if;
      delete from inventory_balances
      where organization_id=v_org and inventory_item_id=r.inventory_item_id
        and warehouse_location_id is not distinct from r.warehouse_location_id
        and lot_number is not distinct from r.lot_number
        and quantity_base<=0 and quantity_reserved<=0;
      insert into inventory_balances(organization_id,inventory_item_id,warehouse_location_id,lot_number,quantity_base,quantity_reserved)
      values(v_org,r.inventory_item_id,p_to_location_id,r.lot_number,r.qty,0)
      on conflict (organization_id,inventory_item_id,warehouse_location_id,lot_number)
      do update set quantity_base=inventory_balances.quantity_base+excluded.quantity_base,updated_at=now();
    end if;
  end loop;

  update cargo_units set warehouse_location_id=p_to_location_id,current_location_id=null,updated_at=now() where id=c.id;
  with recursive subtree as (
    select id from cargo_units where id=c.id and organization_id=v_org
    union all
    select x.id from cargo_units x join subtree s on x.parent_id=s.id where x.organization_id=v_org
  )
  update cargo_units set warehouse_location_id=p_to_location_id,current_location_id=null,updated_at=now()
  where id in (select id from subtree) and id<>c.id;

  insert into inventory_transactions(
    organization_id,cargo_unit_id,transaction_type,quantity_before,quantity_after,
    from_location_id,to_location_id,status_before,status_after,reason,notes
  ) values(
    v_org,c.id,'MOVE',c.quantity,c.quantity,c.warehouse_location_id,p_to_location_id,
    c.status::text,c.status::text,p_reason,p_notes
  );

  return jsonb_build_object('id',c.id,'location_id',p_to_location_id);
end;$function$;
CREATE OR REPLACE FUNCTION public.move_cargo_location_atomic(p_cargo_unit_id uuid, p_to_location_id uuid, p_movement_type text DEFAULT 'PUTAWAY'::text, p_reference_type text DEFAULT NULL::text, p_reference_id uuid DEFAULT NULL::uuid, p_notes text DEFAULT NULL::text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare v_org uuid; v_from uuid; v_qty numeric; v_id uuid; v_job uuid; v_completed boolean; v_regulated boolean; v_has_stock boolean; v_root uuid;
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
 return v_id;
end $function$;
CREATE OR REPLACE FUNCTION public.insert_wr_cargo_tree_core(p_org uuid, p_job uuid, p_wr uuid, p_parent uuid, p_node jsonb, p_path text DEFAULT ''::text, p_location uuid DEFAULT NULL::uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare v_root uuid;
begin
  if not exists(select 1 from organization_members where organization_id=p_org and user_id=auth.uid()) then raise exception 'Workspace access required'; end if;
  if not exists(select 1 from warehouse_receipts where id=p_wr and organization_id=p_org and job_id=p_job) then raise exception 'Warehouse receipt not found'; end if;
  v_root:=public.insert_cargo_tree_node(p_org,p_job,p_wr,p_parent,p_node,p_path);
  if p_location is not null then
    update cargo_units set warehouse_location_id=p_location,current_location_id=p_location,updated_at=now() where id=v_root;
    with recursive subtree as (
      select id from cargo_units where id=v_root and organization_id=p_org
      union all select c.id from cargo_units c join subtree s on c.parent_id=s.id where c.organization_id=p_org
    )
    update cargo_units set warehouse_location_id=p_location,current_location_id=p_location,updated_at=now()
    where id in (select id from subtree) and id<>v_root;
  end if;
  return v_root;
end$function$;
CREATE OR REPLACE FUNCTION public.nodara_post_receipt_stock(p_wr_id uuid)
 RETURNS integer
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare w public.warehouse_receipts%rowtype;c record;n integer:=0;posted uuid;
begin
 select * into w from public.warehouse_receipts where id=p_wr_id for update;
 if w.id is null or auth.uid() is null or not public.is_org_member(w.organization_id) then raise exception 'Receipt access denied' using errcode='42501';end if;
 if w.completed_at is distinct from now() or w.status::text<>'completed' then raise exception 'Post inventory only during receipt completion';end if;
 for c in select cu.id,cu.inventory_item_id,cu.quantity,cu.uom,cu.lot_number,cu.warehouse_location_id,cu.status::text status,cu.metadata,i.base_uom,i.owner_entity_id,i.entity_id,j.customer_id
  from public.cargo_units cu join public.jobs j on j.id=cu.job_id and j.organization_id=cu.organization_id
  left join public.inventory_items i on i.id=cu.inventory_item_id and i.organization_id=cu.organization_id
  where cu.organization_id=w.organization_id and cu.job_id=w.job_id and cu.metadata->>'inventory_control_level'='INVENTORY'
  and cu.processing_status='processed' and cu.quantity>0 and coalesce(cu.metadata->>'editor_draft','false')<>'true'
  order by cu.id
 loop
  if c.quantity::text in ('NaN','Infinity','-Infinity') then raise exception 'Inventory quantity must be finite';end if;
  if c.inventory_item_id is not null and (c.base_uom is null or upper(trim(c.base_uom))<>upper(trim(c.uom)) or (coalesce(c.owner_entity_id,c.entity_id) is not null and coalesce(c.owner_entity_id,c.entity_id) is distinct from c.customer_id)) then raise exception 'Inventory master or unit does not match this receipt';end if;
  if exists(select 1 from public.nodara_inventory_positions(w.organization_id,c.customer_id,null,null,c.id) p where p.stock_role='INVENTORY' and p.stock_state='REVIEW' and p.review_reason in ('Invalid containment chain','Overlapping stock-control levels')) then raise exception 'Correct overlapping or invalid inventory-control levels before receipt completion';end if;
  -- An already posted express line retains its original ledger key.
  if not exists(select 1 from public.cargo_events e where e.organization_id=w.organization_id and e.cargo_object_id=c.id and e.transaction_id=w.id and e.event_type='INVENTORY_RECEIVED') then
   update public.cargo_units cu set warehouse_location_id=(select coalesce(p.warehouse_location_id,p.current_location_id) from public.cargo_units p where p.id=public.nodara_cargo_root(c.id)),current_location_id=null
   where cu.id=c.id and cu.parent_id is not null returning warehouse_location_id into c.warehouse_location_id;
   if not found then select warehouse_location_id into c.warehouse_location_id from public.cargo_units where id=c.id;end if;
  end if;
  posted:=null;
  insert into public.cargo_events(organization_id,cargo_object_id,event_type,transaction_type,transaction_id,quantity,performed_by,notes,metadata)
  values(w.organization_id,c.id,'INVENTORY_RECEIVED','WAREHOUSE_RECEIPT',w.id,c.quantity,auth.uid(),w.receipt_number,jsonb_build_object('uom',c.uom,'quantity_before',0,'quantity_after',c.quantity,'location_id',c.warehouse_location_id))
  on conflict (organization_id,cargo_object_id,transaction_id) where event_type='INVENTORY_RECEIVED' do nothing returning id into posted;
  if posted is not null then
   if c.inventory_item_id is not null then
    insert into public.inventory_balances(organization_id,inventory_item_id,warehouse_location_id,lot_number,quantity_base,quantity_reserved)
    values(w.organization_id,c.inventory_item_id,c.warehouse_location_id,c.lot_number,c.quantity,0)
    on conflict(organization_id,inventory_item_id,warehouse_location_id,lot_number) do update set quantity_base=public.inventory_balances.quantity_base+excluded.quantity_base,updated_at=now();
   end if;
   n:=n+1;
  end if;
 end loop;
 return n;
end $function$;

revoke all on function public.move_cargo_location_atomic(uuid,uuid,text,text,uuid,text) from public,anon;
grant execute on function public.move_cargo_location_atomic(uuid,uuid,text,text,uuid,text) to authenticated;

create or replace function public.nodara_guard_direct_cargo_location() returns trigger language plpgsql set search_path='' as $$
begin
 if current_user in ('authenticated','anon') and (old.warehouse_location_id,old.current_location_id) is distinct from (new.warehouse_location_id,new.current_location_id) then
  if (old.parent_id is null and exists(select 1 from public.cargo_units c where c.parent_id=old.id)) or
     (exists(select 1 from public.warehouse_receipts w where w.job_id=old.job_id and w.organization_id=old.organization_id and w.status::text='completed' and w.completed_at is distinct from now())) then
   raise exception 'Use the handling-unit location action to move cargo and preserve its stock balance.';
  end if;
 end if;
 return new;
end $$;
revoke all on function public.nodara_guard_direct_cargo_location() from public,anon,authenticated;
create trigger ab_nodara_direct_location before update of warehouse_location_id,current_location_id on public.cargo_units for each row execute function public.nodara_guard_direct_cargo_location();
