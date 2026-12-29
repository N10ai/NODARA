-- Receipt and release postings protect one-time stock as well as saved products from hard deletion.
CREATE OR REPLACE FUNCTION public.nodara_wr_delete_with_correction_checked(p_wr_id uuid, p_confirmation text DEFAULT NULL::text, p_expected jsonb DEFAULT NULL::jsonb,p_reason text DEFAULT NULL,p_stock_confirmed boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
 r public.warehouse_receipts%rowtype; o uuid; tx uuid;
 units uuid[]; objects uuid[]; lines uuid[]; releases uuid[]; ships uuid[]; docs uuid[]; links uuid[];
 blockers text[]:='{}'; impact jsonb; cr_info jsonb; ship_info jsonb; d_count int; a_count int; n int; correction jsonb:='[]'; snapshot jsonb; posted_units uuid[]; stock_history boolean; safe_correction boolean; correction_row record;
begin
 select * into r from public.warehouse_receipts where id=p_wr_id for update;
 if r.id is null or auth.uid() is null or not public.is_org_member(r.organization_id) then raise exception 'Receipt access denied' using errcode='42501';end if;
 o:=r.organization_id;
 if exists(select 1 from public.warehouse_receipts where job_id=r.job_id and id<>r.id) then raise exception 'More than one receipt shares this job. Separate them before deletion.';end if;
 select id into tx from public.transactions where organization_id=o and transaction_type='WAREHOUSE_RECEIPT' and domain_record_id=r.id;
 perform 1 from public.cargo_units where organization_id=o and job_id=r.job_id order by id for update;
 select coalesce(array_agg(id order by id),'{}') into units from public.cargo_units where organization_id=o and job_id=r.job_id;
 select coalesce(array_agg(id order by id),'{}') into objects from public.cargo_objects where organization_id=o and ((source_type in ('WR','WAREHOUSE_RECEIPT') and source_id=r.id) or id=any(units) or id in(select cargo_object_id from public.cargo_units where id=any(units)));
 perform 1 from public.cargo_objects where id=any(objects) order by id for update;
 select coalesce(array_agg(id order by id),'{}') into lines from public.cargo_release_lines where organization_id=o and (cargo_unit_id=any(units) or requested_cargo_unit_id=any(units));
 select coalesce(array_agg(distinct z order by z),'{}') into releases from (
  select cargo_release_id z from public.cargo_release_lines where id=any(lines)
  union select transaction_id from public.cargo_assignments where organization_id=o and cargo_object_id=any(objects) and transaction_type='CARGO_RELEASE' and status<>'REMOVED'
  union select case when source_id=r.id then target_id else source_id end from public.operational_links where organization_id=o and active and ((source_id=r.id and target_type='CARGO_RELEASE') or (target_id=r.id and source_type='CARGO_RELEASE'))
 ) s;
 select coalesce(array_agg(distinct z order by z),'{}') into ships from (
  select transaction_id z from public.cargo_assignments where organization_id=o and cargo_object_id=any(objects) and transaction_type='SHIPMENT' and status<>'REMOVED'
  union select case when source_id=r.id then target_id else source_id end from public.operational_links where organization_id=o and active and ((source_id=r.id and target_type='SHIPMENT') or (target_id=r.id and source_type='SHIPMENT'))
 ) s;
 perform 1 from public.cargo_releases where organization_id=o and id=any(releases) order by id for update;
 perform 1 from public.shipments where organization_id=o and id=any(ships) order by id for update;
 perform 1 from public.cargo_release_lines where id=any(lines) order by id for update;
 select coalesce(array_agg(id order by id),'{}') into docs from public.documents where organization_id=o and (warehouse_receipt_id=r.id or job_id=r.job_id or cargo_unit_id=any(units) or transaction_id=tx);
 select coalesce(array_agg(id order by id),'{}') into links from public.operational_links where organization_id=o and ((source_id=r.id and source_type in ('WR','WAREHOUSE_RECEIPT')) or (target_id=r.id and target_type in ('WR','WAREHOUSE_RECEIPT')));
 -- Never erase posted or shared history. Unposted allocations and shipment links may be removed.
 if exists(select 1 from public.cargo_units where id=any(units) and lower(status::text) in ('released','shipped','picked')) then blockers:=array_append(blockers,'Cargo has already been picked or departed. Reverse that movement first.');end if;
 if exists(select 1 from public.cargo_releases where id=any(releases) and (upper(status) not in ('DRAFT','ALLOCATED','READY','CANCELLED','CANCELED') or signed_at is not null or confirmed_at is not null or pod_completed_at is not null)) then blockers:=array_append(blockers,'A linked Cargo Release is posted or signed. Reverse or void it first.');end if;
 if exists(select 1 from public.cargo_release_lines where id=any(lines) and (coalesce(picked_quantity,0)>0 or picked_at is not null or staged_at is not null))
 or exists(select 1 from public.cargo_release_pick_events where cargo_unit_id=any(units) or cargo_release_line_id=any(lines))
 or exists(select 1 from public.cargo_release_evidence where cargo_release_line_id=any(lines))
 or exists(select 1 from public.ftz_disposition_lines where cargo_release_line_id=any(lines))
 then blockers:=array_append(blockers,'Release picking, evidence or disposition history exists. Preserve this record and use the release reversal workflow.');end if;
 if exists(select 1 from public.shipments where id=any(ships) and (upper(status) not in ('DRAFT','BOOKED','CANCELLED','CANCELED') or actual_departure is not null or actual_arrival is not null))
 or exists(select 1 from public.shipment_document_issues where shipment_id=any(ships) and upper(status) in ('ISSUED','VOID'))
 then blockers:=array_append(blockers,'A linked shipment has departed or issued documents. Cancel or void through the shipment workflow.');end if;
 if exists(select 1 from public.ftz_admission_receipts where warehouse_receipt_id=r.id)
 or exists(select 1 from public.ftz_inventory_ledger where cargo_object_id=any(objects))
 or exists(select 1 from public.ftz_inventory_identity_cargo where cargo_object_id=any(objects))
 or exists(select 1 from public.ftz_disposition_lines where cargo_object_id=any(objects))
 or exists(select 1 from public.ftz_admission_reconciliation where cargo_object_id=any(objects))
 then blockers:=array_append(blockers,'FTZ admission or ledger history exists. Use the FTZ correction workflow.');end if;
 -- Only intact, initially posted domestic stock may be corrected automatically.
 select coalesce(array_agg(distinct ce.cargo_object_id order by ce.cargo_object_id),'{}') into posted_units
 from public.cargo_events ce where ce.organization_id=o and ce.event_type='INVENTORY_RECEIVED' and ce.transaction_id=r.id and ce.cargo_object_id=any(units);
 stock_history:=cardinality(posted_units)>0 or exists(select 1 from public.cargo_events ce where ce.organization_id=o and ce.event_type in ('INVENTORY_RECEIVED','INVENTORY_RELEASED') and (ce.cargo_object_id=any(objects) or ce.cargo_object_id=any(units) or (ce.transaction_type in ('WR','WAREHOUSE_RECEIPT') and ce.transaction_id=r.id)))
 or exists(select 1 from public.inventory_movements where cargo_unit_id=any(units)) or exists(select 1 from public.inventory_transactions where cargo_unit_id=any(units)) or exists(select 1 from public.cr_express_receipts where cargo_unit_id=any(units));
 perform 1 from public.inventory_balances b where b.organization_id=o and exists(select 1 from public.cargo_units u where u.id=any(posted_units) and u.inventory_item_id=b.inventory_item_id and u.warehouse_location_id is not distinct from b.warehouse_location_id and u.lot_number is not distinct from b.lot_number) order by b.id for update;
 safe_correction:=cardinality(posted_units)>0
 and cardinality(releases)=0 and cardinality(ships)=0
 and not exists(select 1 from public.cargo_events ce where ce.organization_id=o and (ce.cargo_object_id=any(objects) or ce.cargo_object_id=any(units)) and (ce.event_type='INVENTORY_RELEASED' or (ce.event_type='INVENTORY_RECEIVED' and ce.transaction_id<>r.id) or ce.event_type ilike '%REPACK%' or ce.event_type ilike '%SPLIT%'))
 and not exists(select 1 from public.inventory_movements where cargo_unit_id=any(units))
 and not exists(select 1 from public.inventory_transactions where cargo_unit_id=any(units))
 and not exists(select 1 from public.cargo_location_movements m where m.cargo_unit_id=any(units) and (m.from_location_id is not null or m.movement_type<>'PUTAWAY' or m.reference_id is distinct from r.id))
 and not exists(select 1 from public.cargo_units u where u.id=any(posted_units) and (u.quantity<=0 or u.track_individually or nullif(trim(u.serial_number),'') is not null or u.warehouse_location_id is null or not exists(select 1 from public.nodara_inventory_positions(o,null,null,null,u.id) p where p.stock_role='INVENTORY' and p.regulatory_state='GENERAL' and p.available=p.quantity and p.quantity=u.quantity and p.location_id=u.warehouse_location_id) or not exists(select 1 from public.cargo_events e where e.organization_id=o and e.transaction_id=r.id and e.cargo_object_id=u.id and e.event_type='INVENTORY_RECEIVED' and e.quantity=u.quantity and e.metadata->>'uom'=u.uom and e.metadata->>'location_id'=u.warehouse_location_id::text)))
 and not exists(select 1 from public.cargo_units u where u.id=any(units) and u.quantity>0 and (u.metadata->>'inventory_control_level'='INVENTORY' or u.inventory_item_id is not null) and not u.id=any(posted_units))
 and not exists(select 1 from public.cr_express_receipts e where e.cargo_unit_id=any(units) and (not e.cargo_unit_id=any(posted_units) or e.release_id is not null or e.warehouse_receipt_id<>r.id))
 and not exists(select 1 from (select u.inventory_item_id,u.warehouse_location_id,u.lot_number,sum(u.quantity) q from public.cargo_units u where u.id=any(posted_units) and u.inventory_item_id is not null group by 1,2,3) x where not exists(select 1 from public.inventory_balances b where b.organization_id=o and b.inventory_item_id=x.inventory_item_id and b.warehouse_location_id is not distinct from x.warehouse_location_id and b.lot_number is not distinct from x.lot_number and b.quantity_base>=x.q and b.quantity_reserved=0));
 if stock_history and not safe_correction then blockers:=array_append(blockers,'Posted inventory has downstream activity, reservations, discrepancies or regulated stock. Use the inventory or compliance correction workflow.');end if;
 if safe_correction then
  select coalesce(jsonb_agg(jsonb_build_object('cargo_id',u.id,'inventory_item_id',u.inventory_item_id,'quantity',u.quantity,'uom',u.uom,'location_id',u.warehouse_location_id,'lot',u.lot_number,'balance',(select b.quantity_base from public.inventory_balances b where b.organization_id=o and b.inventory_item_id=u.inventory_item_id and b.warehouse_location_id is not distinct from u.warehouse_location_id and b.lot_number is not distinct from u.lot_number)) order by u.id),'[]') into correction from public.cargo_units u where u.id=any(posted_units);
 end if;
 if exists(select 1 from public.cargo_units u cross join lateral public.nodara_inventory_positions(o,null,null,null,u.id) p where u.id=any(units) and p.regulatory_state<>'GENERAL') then blockers:=array_append(blockers,'Regulated receipt cargo requires compliance correction before deletion.');end if;
 if exists(select 1 from public.operation_reports where organization_id=o and context_id=r.id) or exists(select 1 from public.service_requests where organization_id=o and target_id=r.id) then blockers:=array_append(blockers,'Work reports or service requests are linked. Resolve first.');end if;
 if exists(select 1 from public.cargo_allocations a where a.cargo_unit_id=any(units) and not(a.cargo_release_line_id=any(lines))) then blockers:=array_append(blockers,'Cargo has an allocation belonging to another transaction. Remove that allocation first.');end if;
 if exists(select 1 from public.cargo_units where parent_id=any(units) and not(id=any(units))) or exists(select 1 from public.cargo_objects where parent_cargo_id=any(objects) and not(id=any(objects))) or exists(select 1 from public.cargo_units where cargo_object_id=any(objects) and not(id=any(units))) then blockers:=array_append(blockers,'Some cargo is shared with another receipt. Separate it first.');end if;
 if exists(select 1 from public.cargo_assignments where cargo_object_id=any(objects) and status<>'REMOVED' and transaction_type not in ('WR','WAREHOUSE_RECEIPT','CARGO_RELEASE','SHIPMENT'))
 or exists(select 1 from public.consolidation_container_cargo where cargo_object_id=any(objects))
 or exists(select 1 from public.consolidation_house_sources where warehouse_receipt_id=r.id)
 or exists(select 1 from public.transport_receiving_links where warehouse_receipt_id=r.id)
 or exists(select 1 from public.transport_order_cargo where cargo_unit_id=any(units) or (source_type in ('WR','WAREHOUSE_RECEIPT') and source_id=r.id))
 then blockers:=array_append(blockers,'Cargo belongs to a consolidation or transport movement. Detach it in that module first.');end if;
 if exists(select 1 from public.operational_links where id=any(links) and active and (case when source_id=r.id then target_type else source_type end) not in ('CARGO_RELEASE','SHIPMENT')) then blockers:=array_append(blockers,'A different operational workflow is linked. Remove that link first.');end if;
 if exists(select 1 from public.documents where id=any(docs) and (regulatory or ftz_controlled))
 or exists(select 1 from public.document_links where document_id=any(docs) and ((transaction_id is not null and transaction_id is distinct from tx) or (cargo_object_id is not null and not(cargo_object_id=any(objects))) or entity_id is not null or (context_id is not null and context_id<>r.id and not(context_id=any(objects)) and not(context_id=any(units)))))
 or exists(select 1 from public.documents where id=any(docs) and (entity_id is not null or (transaction_id is not null and transaction_id is distinct from tx)))
 or exists(select 1 from public.signature_requests where document_id=any(docs) or transaction_id=tx or target_id=r.id)
 or exists(select 1 from public.instruction_document_snapshots where document_id=any(docs))
 or exists(select 1 from public.ftz_document_links where document_id=any(docs))
 then blockers:=array_append(blockers,'Protected or shared documents are linked. Resolve them through Documents before deletion.');end if;
 if exists(select 1 from public.charges where job_id=r.job_id)
 or exists(select 1 from public.operational_charges where transaction_id=tx or originating_transaction_id=tx or bill_on_transaction_id=tx or (source_id=r.id and source_type in ('WR','WAREHOUSE_RECEIPT')))
 or exists(select 1 from public.quote_transaction_links where transaction_id=tx)
 or exists(select 1 from public.custody_transfers where warehouse_receipt_id=r.id)
 or exists(select 1 from public.instruction_requests where source_id=r.id and source_type in ('WR','WAREHOUSE_RECEIPT'))
 then blockers:=array_append(blockers,'Billing, instructions or custody history is linked. Resolve it before deletion.');end if;
 select coalesce(jsonb_agg(jsonb_build_object('id',c.id,'number',c.release_number,'status',c.status,'lines_removed',(select count(*) from public.cargo_release_lines l where l.cargo_release_id=c.id and l.id=any(lines)),'lines_kept',(select count(*) from public.cargo_release_lines l where l.cargo_release_id=c.id and not(l.id=any(lines)))) order by c.id),'[]') into cr_info from public.cargo_releases c where c.id=any(releases) and c.organization_id=o;
 select coalesce(jsonb_agg(jsonb_build_object('id',s.id,'number',s.shipment_number,'status',s.status,'lines_removed',(select count(*) from public.cargo_assignments a where a.transaction_type='SHIPMENT' and a.transaction_id=s.id and a.cargo_object_id=any(objects) and a.status<>'REMOVED')) order by s.id),'[]') into ship_info from public.shipments s where s.id=any(ships) and s.organization_id=o;
 select count(*) into a_count from public.cargo_assignments where cargo_object_id=any(objects) or (transaction_type in ('WR','WAREHOUSE_RECEIPT') and transaction_id=r.id);
 impact:=jsonb_build_object('receipt_number',r.receipt_number,'cargo_count',cardinality(units),'cargo_object_count',cardinality(objects),'document_count',cardinality(docs),'assignment_count',a_count,'releases',cr_info,'shipments',ship_info,'stock_correction_required',safe_correction,'stock_correction',correction,'blockers',to_jsonb(blockers),'fingerprint',md5(concat_ws('|',units::text,objects::text,lines::text,docs::text,links::text,cr_info::text,ship_info::text,r.updated_at::text,a_count::text,(select string_agg(id::text||':'||updated_at::text,',' order by id) from public.cargo_units where id=any(units)),(select string_agg(id::text||':'||coalesce(updated_at::text,''),',' order by id) from public.documents where id=any(docs)))));
 if p_confirmation is null then return impact;end if;
 if p_confirmation is distinct from r.receipt_number or p_expected is distinct from impact then raise exception 'The receipt or its dependencies changed. Review the deletion plan again.';end if;
 if cardinality(blockers)>0 then raise exception '%',array_to_string(blockers,' ');end if;
 if nullif(btrim(p_reason),'') is null then raise exception 'Enter a deletion reason';end if;
 if safe_correction and not coalesce(p_stock_confirmed,false) then raise exception 'Confirm this receipt was entered in error or that the stock was physically removed before correcting inventory';end if;
 -- Capture original records and posted stock lineage before removing FK-owned rows.
 snapshot:=jsonb_build_object('receipt',to_jsonb(r),'cargo',(select coalesce(jsonb_agg(to_jsonb(u) order by u.id),'[]') from public.cargo_units u where u.id=any(units)),'stock_events',(select coalesce(jsonb_agg(to_jsonb(e) order by e.id),'[]') from public.cargo_events e where e.organization_id=o and (e.cargo_object_id=any(objects) or (e.transaction_type in ('WR','WAREHOUSE_RECEIPT') and e.transaction_id=r.id))),'putaway',(select coalesce(jsonb_agg(to_jsonb(m) order by m.id),'[]') from public.cargo_location_movements m where m.cargo_unit_id=any(units)),'posting_markers',(select coalesce(jsonb_agg(to_jsonb(e) order by e.cargo_unit_id),'[]') from public.cr_express_receipts e where e.cargo_unit_id=any(units)));
 if safe_correction then
  for correction_row in select id from public.cargo_units where id=any(posted_units) order by id loop
   perform public.inventory_adjust(correction_row.id,0,'WR deletion: '||btrim(p_reason),'Validated receipt correction '||r.receipt_number);
  end loop;
  snapshot:=snapshot||jsonb_build_object('adjustments',(select coalesce(jsonb_agg(to_jsonb(a) order by a.id),'[]') from public.inventory_transactions a where a.cargo_unit_id=any(posted_units)));
  delete from public.cr_express_receipts where organization_id=o and cargo_unit_id=any(posted_units);
 end if;
 -- Remove only lines/links belonging to this receipt; keep CR and shipment headers, other cargo and master records.
 delete from public.cargo_allocations where organization_id=o and cargo_release_line_id=any(lines);
 delete from public.cargo_release_lines where organization_id=o and id=any(lines);
 update public.cargo_releases c set status='DRAFT',updated_at=now() where c.organization_id=o and c.id=any(releases) and c.status in ('ALLOCATED','READY') and not exists(select 1 from public.cargo_release_lines l where l.cargo_release_id=c.id);
 update public.shipments set metadata=coalesce(metadata,'{}')||jsonb_build_object('cargo_review_required',true,'last_removed_wr',r.receipt_number),updated_at=now() where organization_id=o and id=any(ships);
 delete from public.cargo_assignments where organization_id=o and (cargo_object_id=any(objects) or (transaction_type in ('WR','WAREHOUSE_RECEIPT') and transaction_id=r.id));
 -- Recalculate shipment cargo totals only where actual assignment rows were removed.
 update public.shipments sh set pieces=t.pieces,weight=round(t.kg,3),weight_unit='KG',volume_cbm=round(t.cbm,6),updated_at=now()
 from (select s.id,coalesce(sum(c.quantity),0) pieces,coalesce(sum(coalesce(c.calculated_gross_weight_kg,coalesce(c.gross_weight,0)*case when upper(coalesce(c.weight_unit,'KG'))='LB' then 0.45359237 else 1 end*case when upper(coalesce(c.gross_weight_basis,'LINE_TOTAL'))='PER_UNIT' then coalesce(c.quantity,0) else 1 end)),0)::numeric kg,coalesce(sum(coalesce(c.calculated_volume_cbm,c.volume_cbm,0)),0)::numeric cbm
 from public.shipments s left join public.cargo_assignments a on a.transaction_type='SHIPMENT' and a.transaction_id=s.id and a.status<>'REMOVED' and a.organization_id=o left join public.cargo_objects c on c.id=a.cargo_object_id
 where s.organization_id=o and s.id in(select (x->>'id')::uuid from jsonb_array_elements(ship_info) x where (x->>'lines_removed')::integer>0) group by s.id) t where sh.id=t.id and sh.organization_id=o;
 delete from public.cargo_events where organization_id=o and (cargo_object_id=any(objects) or (transaction_type in ('WR','WAREHOUSE_RECEIPT') and transaction_id=r.id));
 delete from public.operational_links where organization_id=o and id=any(links);
 delete from public.operations_request_transactions where organization_id=o and warehouse_receipt_id=r.id;
 delete from public.receipt_lines where organization_id=o and (warehouse_receipt_id=r.id or cargo_unit_id=any(units));
 delete from public.warehouse_space_allocations where organization_id=o and ((transaction_type in ('WR','WAREHOUSE_RECEIPT') and transaction_id=r.id) or handling_unit_id=any(units));
 delete from public.warehouse_visits where organization_id=o and warehouse_receipt_id=r.id;
 -- Keep the attachment record and file for audit, but remove it from active document lists.
 delete from public.document_links where organization_id=o and document_id=any(docs);
 update public.documents set warehouse_receipt_id=null,job_id=null,cargo_unit_id=null,cargo_object_id=null,transaction_id=null,document_group_id=null,is_current=false,status='ARCHIVED',metadata=coalesce(metadata,'{}')||jsonb_build_object('archived_by_wr_deletion',r.id,'former_receipt_number',r.receipt_number),updated_at=now() where organization_id=o and id=any(docs);
 if exists(select 1 from public.documents where id=any(docs) and (warehouse_receipt_id is not null or job_id is not null or transaction_id is not null or cargo_unit_id is not null or is_current)) then raise exception 'Document archival not authorized';end if;
 delete from public.warehouse_receipts where organization_id=o and id=r.id;
 get diagnostics n=row_count;
 if n<>1 then raise exception 'Receipt deletion not authorized';end if;
 delete from public.jobs where organization_id=o and id=r.job_id;
 get diagnostics n=row_count;
 if n<>1 then raise exception 'Job deletion not authorized';end if;
 delete from public.cargo_objects where organization_id=o and id=any(objects);
 if exists(select 1 from public.cargo_objects where id=any(objects)) then raise exception 'Cargo removal not authorized';end if;
 insert into public.wr_deletion_history(organization_id,warehouse_receipt_id,receipt_number,impact) values(o,r.id,r.receipt_number,impact||jsonb_build_object('reason',btrim(p_reason),'stock_confirmed',coalesce(p_stock_confirmed,false),'snapshot',snapshot));
 return impact||jsonb_build_object('deleted',true);
end $function$
;


revoke all on function public.nodara_wr_delete_with_correction_checked(uuid,text,jsonb,text,boolean) from public,anon;
grant execute on function public.nodara_wr_delete_with_correction_checked(uuid,text,jsonb,text,boolean) to authenticated;
-- Compatibility: old clients may still delete eligible unposted receipts, but cannot correct stock without explicit consent.
create or replace function public.nodara_wr_delete_checked(p_wr_id uuid,p_confirmation text default null,p_expected jsonb default null)
returns jsonb language sql security invoker set search_path='' as $$
select public.nodara_wr_delete_with_correction_checked(p_wr_id,p_confirmation,p_expected,'Checked receipt deletion (legacy client)',false)
$$;

