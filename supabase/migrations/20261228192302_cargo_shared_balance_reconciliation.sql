-- Require the shared balance key to cover all completed physical lines, not each line independently.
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
 (array_agg(l.id order by a.depth) filter(where l.id is not null))[1] effective_location,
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
 select b.*,ch.root_id,ch.root_code,ch.effective_location,ch.held,ch.ancestor_unavailable,ch.controlled_ancestor,ch.regulated_ancestor,ch.customs_hold_ancestor,ch.ancestor_ftz_identity,ch.rooted,dc.overlap,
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
 exists(select 1 from public.cargo_events it where it.organization_id=b.organization_id and it.cargo_object_id=coalesce(b.cargo_object_id,b.id) and it.event_type='INVENTORY_RECEIVED') posted_general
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
 when z.ancestor_unavailable or z.processing_status<>'processed' or z.metadata->>'editor_draft'='true' or z.wr_status is distinct from 'completed' then 'RECEIVING'
 when z.job_customer is null or (coalesce(z.master_owner,z.legacy_owner) is not null and coalesce(z.master_owner,z.legacy_owner) is distinct from z.job_customer) then 'REVIEW'
 when z.inventory_item_id is not null and (z.master_uom is null or upper(trim(z.master_uom))<>upper(trim(z.uom))) then 'REVIEW'
 when z.exp is not null and z.exp<current_date then 'EXPIRED'
 when z.metadata#>>'{wr_details,stock,expires_on}' is not null and z.exp is null then 'REVIEW'
 when z.mfg is not null and z.exp is not null and z.exp<z.mfg then 'REVIEW'
 when z.effective_location is null or z.loc_active is distinct from true or z.loc_pickable is distinct from true then 'LOCATION_REVIEW'
 when z.regulatory<>'GENERAL' then 'REGULATORY'
 when z.inventory_item_id is not null and not exists(select 1 from public.inventory_balances ib where ib.organization_id=z.organization_id and ib.inventory_item_id=z.inventory_item_id and ib.warehouse_location_id is not distinct from z.warehouse_location_id and ib.lot_number is not distinct from z.lot_number and ib.quantity_base>=(
 select coalesce(sum(cc.quantity),z.quantity) from public.cargo_units cc
 where cc.organization_id=z.organization_id and cc.inventory_item_id=z.inventory_item_id and cc.warehouse_location_id is not distinct from z.warehouse_location_id and cc.lot_number is not distinct from z.lot_number
 and cc.quantity>0 and cc.status::text in ('received','stored','allocated','picked','hold') and cc.processing_status='processed'
 and coalesce(cc.metadata->>'inventory_control_level','UNSPECIFIED')<>'PACKAGING' and coalesce(cc.metadata->>'editor_draft','false')<>'true'
 and exists(select 1 from public.warehouse_receipts ww where ww.organization_id=cc.organization_id and ww.job_id=cc.job_id and ww.status::text='completed')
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
 when 'LOCATION_REVIEW' then 'Assign an active pick-enabled warehouse location'
 when 'REGULATORY' then case z.regulatory when 'FTZ_POSTED' then 'FTZ stock; use authorized disposition workflow' when 'FTZ_PENDING' then 'FTZ admission / posting review required' when 'FTZ_REVIEW' then 'Physical quantity and FTZ identity ledger require reconciliation' when 'BONDED_REVIEW' then 'Bonded or in-bond review required' else 'Regulatory clearance review required' end
 when 'ALLOCATED' then 'Committed to open release'
 else null end
from states z
where trim(coalesce(p_query,''))='' or strpos(lower(concat_ws(' ',z.sku,z.master_sku,z.part_number,z.master_part,z.description,z.master_desc,z.receipt_number,z.lot_number,z.serial_number,z.uin,z.root_code,z.loc_code,z.customer_name,z.identity_numbers,z.declared_inbond,z.declared_admission,z.declared_bond_entry,z.declared_zone)),lower(left(trim(p_query),200)))>0
$function$;


