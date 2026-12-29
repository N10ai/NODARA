-- Line-level physical receiving for ordinary inventory. Administrative WR completion is separate.
create table if not exists public.cr_express_receipts (
 cargo_unit_id uuid primary key references public.cargo_units(id) on delete restrict,
 organization_id uuid not null, warehouse_receipt_id uuid not null references public.warehouse_receipts(id) on delete restrict,
 customer_id uuid not null, release_id uuid not null, quantity numeric not null check(quantity>0),
 uom text not null, ancestor_ids uuid[] not null, verified_at timestamptz not null default now(), verified_by uuid not null
);
alter table public.cr_express_receipts enable row level security;
drop policy if exists cr_express_receipts_read on public.cr_express_receipts;
create policy cr_express_receipts_read on public.cr_express_receipts for select to authenticated using(public.is_org_member(organization_id));
revoke all on public.cr_express_receipts from public,anon,authenticated;
grant select on public.cr_express_receipts to authenticated;
create index if not exists cr_express_receipts_org_wr_idx on public.cr_express_receipts(organization_id,warehouse_receipt_id);

-- Protect verified stock from direct WR form edits; canonical inventory RPCs still own stock movements.
create or replace function public.nodara_cr_express_stock_guard() returns trigger language plpgsql set search_path='' as $$
begin
 if current_user in ('authenticated','anon') then
  if tg_op='INSERT' then
   if exists(select 1 from public.cr_express_receipts e where e.organization_id=new.organization_id and e.cargo_unit_id=new.parent_id) then raise exception 'Express-received inventory is already controlled; use an inventory operation';end if;
   return new;
  end if;
  if exists(select 1 from public.cr_express_receipts e where e.organization_id=old.organization_id and old.id=any(e.ancestor_ids)) then
   if tg_op='DELETE' then raise exception 'Verified stock cannot be deleted; use an inventory correction';end if;
   if (old.organization_id,old.job_id,old.parent_id,old.quantity,old.uom,old.package_type,old.inventory_item_id,old.warehouse_location_id,old.current_location_id,old.status,old.processing_status,old.lot_number,old.serial_number,old.track_individually,old.metadata->>'inventory_control_level',old.metadata->>'editor_draft') is distinct from (new.organization_id,new.job_id,new.parent_id,new.quantity,new.uom,new.package_type,new.inventory_item_id,new.warehouse_location_id,new.current_location_id,new.status,new.processing_status,new.lot_number,new.serial_number,new.track_individually,new.metadata->>'inventory_control_level',new.metadata->>'editor_draft') then raise exception 'Verified stock is protected; use an inventory operation to change its quantity, control level, or location';end if;
  end if;
 end if;
 if tg_op='DELETE' then return old;end if;return new;
end $$;
drop trigger if exists trg_cr_express_stock_guard on public.cargo_units;
create trigger trg_cr_express_stock_guard before insert or update or delete on public.cargo_units for each row execute function public.nodara_cr_express_stock_guard();

create or replace function public.nodara_cr_express_owner_guard() returns trigger language plpgsql set search_path='' as $$
begin
 if new.customer_id is distinct from old.customer_id and exists(select 1 from public.cr_express_receipts e join public.warehouse_receipts w on w.id=e.warehouse_receipt_id and w.organization_id=e.organization_id where e.organization_id=old.organization_id and w.job_id=old.id) then raise exception 'Customer cannot change after physical stock verification';end if;
 return new;
end $$;
drop trigger if exists trg_cr_express_owner_guard on public.jobs;
create trigger trg_cr_express_owner_guard before update of customer_id on public.jobs for each row execute function public.nodara_cr_express_owner_guard();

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
 when z.effective_location is null or z.loc_active is distinct from true or z.loc_pickable is distinct from true then 'LOCATION_REVIEW'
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
 when 'LOCATION_REVIEW' then 'Assign an active pick-enabled warehouse location'
 when 'REGULATORY' then case z.regulatory when 'FTZ_POSTED' then 'FTZ stock; use authorized disposition workflow' when 'FTZ_PENDING' then 'FTZ admission / posting review required' when 'FTZ_REVIEW' then 'Physical quantity and FTZ identity ledger require reconciliation' when 'BONDED_REVIEW' then 'Bonded or in-bond review required' else 'Regulatory clearance review required' end
 when 'ALLOCATED' then 'Committed to open release'
 else null end
from states z
where trim(coalesce(p_query,''))='' or strpos(lower(concat_ws(' ',z.sku,z.master_sku,z.part_number,z.master_part,z.description,z.master_desc,z.receipt_number,z.lot_number,z.serial_number,z.uin,z.root_code,z.loc_code,z.customer_name,z.identity_numbers,z.declared_inbond,z.declared_admission,z.declared_bond_entry,z.declared_zone)),lower(left(trim(p_query),200)))>0
$function$;

-- List all actionable receipt/position blockers, not merely the first stock-state reason.
create or replace function public.nodara_cr_receipt_review(p_id uuid,p_wr uuid)
returns jsonb language plpgsql stable security invoker set search_path='' as $$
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
end $$;

-- Existing receipt: verifies complete physical quantities of selected clean leaf lines, posts and reserves atomically.
create or replace function public.nodara_cr_quick_receive_existing(p_id uuid,p_wr uuid,p_request uuid,p_lines jsonb,p_location uuid,p_confirmed boolean)
returns jsonb language plpgsql security definer set search_path='' as $$
declare r public.cargo_releases;w public.warehouse_receipts;c public.cargo_units;review jsonb; x jsonb;y jsonb;cid uuid;loc uuid;root uuid;anc uuid[];q numeric;alloc numeric;result jsonb;batch jsonb:='[]';fp text;
begin
 r:=public.nodara_cr_lock_open(p_id);
 if p_request is null or p_confirmed is distinct from true or jsonb_typeof(p_lines) is distinct from 'array' or jsonb_array_length(p_lines) not between 1 and 250 then raise exception 'Confirm the physical count and select 1–250 lines';end if;
 fp:=md5(p_wr::text||p_lines::text||coalesce(p_location::text,''));
 select metadata into result from public.cargo_release_activity where cargo_release_id=r.id and event_type='EXPRESS_RECEIVED' and metadata->>'request_id'=p_request::text;
 if found then if result->>'fingerprint'<>fp then raise exception 'Request was already used';end if;return result||jsonb_build_object('retried',true);end if;
 perform public.nodara_cr_assert_preparation(r.id);
 select * into w from public.warehouse_receipts where id=p_wr and organization_id=r.organization_id for update;
 if not found then raise exception 'Warehouse receipt unavailable';end if;
 perform 1 from public.cargo_units where organization_id=r.organization_id and job_id=w.job_id order by id for update;
 review:=public.nodara_cr_receipt_review(r.id,w.id);
 if jsonb_array_length(review->'blockers')>0 then raise exception '%',review->'blockers'->>0;end if;
 if exists(select 1 from jsonb_array_elements(p_lines) e group by e->>'cargo_id' having count(*)>1) then raise exception 'Duplicate verification lines';end if;
 for x in select value from jsonb_array_elements(p_lines) order by value->>'cargo_id' loop
  cid:=(x->>'cargo_id')::uuid;q:=(x->>'physical_quantity')::numeric;alloc:=(x->>'allocate_quantity')::numeric;
  select e into y from jsonb_array_elements(review->'lines') e where e->>'cargo_id'=cid::text;
  if not found or coalesce((y->>'quick_possible')::boolean,false) is not true then raise exception 'Line is not eligible for express verification: %',coalesce(y->'problems'->>0,'review stock status');end if;
  select * into c from public.cargo_units where id=cid and organization_id=r.organization_id and job_id=w.job_id;
  if q is distinct from c.quantity or alloc is null or alloc<=0 or alloc>q or alloc::text in('NaN','Infinity','-Infinity') then raise exception 'Physically verify the full recorded quantity before receiving; allocation must be positive and no more than the verified count';end if;
  loc:=coalesce((y->>'location_id')::uuid,p_location);
  if not exists(select 1 from public.warehouse_locations l where l.id=loc and l.organization_id=r.organization_id and l.active and l.picking_enabled and not coalesce(l.ftz,false) and not coalesce(l.bonded,false) and not coalesce(l.restricted,false)) then raise exception 'Choose an actual eligible general warehouse location';end if;
  select array_agg(value::uuid) into anc from jsonb_array_elements_text(y->'ancestors');
  select id into root from public.cargo_units where id=any(anc) and parent_id is null;
  -- Root assignment is required for later WR completion; never overwrite an existing actual location.
  update public.cargo_units set warehouse_location_id=loc,updated_at=now() where id=root and coalesce(warehouse_location_id,current_location_id) is null;
  update public.cargo_units set warehouse_location_id=coalesce(warehouse_location_id,loc),metadata=coalesce(metadata,'{}')||jsonb_build_object('inventory_control_level','INVENTORY','editor_draft',false),updated_at=now() where id=cid;
  select * into c from public.cargo_units where id=cid;
  insert into public.cr_express_receipts(cargo_unit_id,organization_id,warehouse_receipt_id,customer_id,release_id,quantity,uom,ancestor_ids,verified_by) values(cid,r.organization_id,w.id,r.customer_id,r.id,q,c.uom,anc,auth.uid());
  insert into public.cargo_events(organization_id,cargo_object_id,event_type,transaction_type,transaction_id,quantity,performed_by,notes,metadata)
  values(r.organization_id,cid,'INVENTORY_RECEIVED','WAREHOUSE_RECEIPT',w.id,q,auth.uid(),w.receipt_number,jsonb_build_object('uom',c.uom,'quantity_before',0,'quantity_after',q,'location_id',c.warehouse_location_id,'receipt_mode','CR_EXPRESS','release_id',r.id));
  if c.inventory_item_id is not null then
   insert into public.inventory_balances(organization_id,inventory_item_id,warehouse_location_id,lot_number,quantity_base,quantity_reserved)
   values(r.organization_id,c.inventory_item_id,c.warehouse_location_id,c.lot_number,q,0)
   on conflict(organization_id,inventory_item_id,warehouse_location_id,lot_number) do update set quantity_base=public.inventory_balances.quantity_base+excluded.quantity_base,updated_at=now();
  end if;
  batch:=batch||jsonb_build_array(jsonb_build_object('cargo_unit_id',cid,'quantity',alloc,'uom',c.uom,'mode','add'));
 end loop;
 perform public.nodara_cr_allocate_batch(r.id,batch);
 update public.warehouse_receipts set received_at=coalesce(received_at,now()) where id=w.id;
 insert into public.workflow_events(organization_id,job_id,warehouse_receipt_id,event_type,event_data,actor_id) values(r.organization_id,w.job_id,w.id,'EXPRESS_STOCK_VERIFIED',jsonb_build_object('release_id',r.id,'lines',batch),auth.uid());
 result:=jsonb_build_object('request_id',p_request,'fingerprint',fp,'receipt_id',w.id,'receipt_number',w.receipt_number,'positions',jsonb_array_length(batch));
 perform public.nodara_cr_event(r.id,'EXPRESS_RECEIVED','Physically verified general stock received and reserved; WR remains open',result);
 return result;
end $$;

-- New unrecorded general cargo: create a minimal real WR, post through canonical receipt stock and reserve.
create or replace function public.nodara_cr_quick_create(p_id uuid,p_request uuid,p_location uuid,p_lines jsonb,p_reference text,p_confirmed boolean)
returns jsonb language plpgsql security definer set search_path='' as $$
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
 perform public.nodara_cr_allocate_batch(r.id,batch);
 insert into public.workflow_events(organization_id,job_id,warehouse_receipt_id,event_type,event_data,actor_id) values(r.organization_id,j,w,'EXPRESS_RECEIPT_COMPLETED',jsonb_build_object('release_id',r.id,'lines',batch,'commercial_parties_unprovided',true),auth.uid());
 result:=jsonb_build_object('request_id',p_request,'fingerprint',fp,'receipt_id',w,'receipt_number',wrno,'positions',jsonb_array_length(batch));
 perform public.nodara_cr_event(r.id,'EXPRESS_CREATED','New physically verified general stock received and reserved',result);
 return result;
end $$;

-- A single human confirmation can record actual picking and staging, without bypassing serialized or FTZ verification.
create or replace function public.nodara_cr_pick_stage_all(p_id uuid,p_confirmed boolean)
returns jsonb language plpgsql security definer set search_path='' as $$
declare r public.cargo_releases; l record; p record;
begin
 r:=public.nodara_cr_lock_open(p_id);
 if p_confirmed is distinct from true then raise exception 'Confirm every allocated quantity is physically picked and staged';end if;
 if not exists(select 1 from public.cargo_release_lines where cargo_release_id=r.id) then raise exception 'Allocate stock first';end if;
 if not exists(select 1 from public.cargo_release_lines where cargo_release_id=r.id and staged_at is null) then return jsonb_build_object('id',r.id,'existing',true);end if;
 perform public.nodara_cr_assert_preparation(r.id);
 for l in select cl.*,c.track_individually,c.serial_number as cargo_serial from public.cargo_release_lines cl join public.cargo_units c on c.id=cl.cargo_unit_id where cl.cargo_release_id=r.id and cl.organization_id=r.organization_id order by cl.id loop
  select * into p from public.nodara_inventory_positions(r.organization_id,r.customer_id,null,null,l.cargo_unit_id);
  if not found or p.regulatory_state<>'GENERAL' or p.stock_state not in ('AVAILABLE','PARTIAL','ALLOCATED') or l.track_individually or nullif(l.cargo_serial,'') is not null or l.pick_exception is not null or l.requested_quantity>p.quantity then raise exception 'Use the normal picking workflow for regulated, serialized, held or exception cargo';end if;
  if l.requested_quantity>coalesce(l.picked_quantity,0) then perform public.nodara_cr_pick(l.id,l.requested_quantity-coalesce(l.picked_quantity,0),'MANUAL',null,null);end if;
 end loop;
 return public.nodara_stage_cargo_release(r.id);
end $$;

revoke all on function public.nodara_cr_receipt_review(uuid,uuid),public.nodara_cr_quick_receive_existing(uuid,uuid,uuid,jsonb,uuid,boolean),public.nodara_cr_quick_create(uuid,uuid,uuid,jsonb,text,boolean),public.nodara_cr_pick_stage_all(uuid,boolean),public.nodara_cr_express_stock_guard(),public.nodara_cr_express_owner_guard() from public,anon;
grant execute on function public.nodara_cr_receipt_review(uuid,uuid),public.nodara_cr_quick_receive_existing(uuid,uuid,uuid,jsonb,uuid,boolean),public.nodara_cr_quick_create(uuid,uuid,uuid,jsonb,text,boolean),public.nodara_cr_pick_stage_all(uuid,boolean) to authenticated;
