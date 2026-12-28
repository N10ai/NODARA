-- Receipt and release postings protect one-time stock as well as saved products from hard deletion.
CREATE OR REPLACE FUNCTION public.nodara_wr_delete_checked(p_wr_id uuid, p_confirmation text DEFAULT NULL::text, p_expected jsonb DEFAULT NULL::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare
 r public.warehouse_receipts%rowtype; o uuid; tx uuid;
 units uuid[]; objects uuid[]; lines uuid[]; releases uuid[]; ships uuid[]; docs uuid[]; links uuid[];
 blockers text[]:='{}'; impact jsonb; cr_info jsonb; ship_info jsonb; d_count int; a_count int; n int;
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
 if exists(select 1 from public.cargo_events ce where ce.organization_id=o and ce.event_type in ('INVENTORY_RECEIVED','INVENTORY_RELEASED') and (ce.cargo_object_id=any(objects) or ce.cargo_object_id=any(units) or (ce.transaction_type in ('WR','WAREHOUSE_RECEIPT') and ce.transaction_id=r.id)))
 or exists(select 1 from public.inventory_movements where cargo_unit_id=any(units))
 or exists(select 1 from public.inventory_transactions where cargo_unit_id=any(units))
 or exists(select 1 from public.inventory_balances b join public.cargo_units u on u.inventory_item_id=b.inventory_item_id and u.organization_id=b.organization_id and u.warehouse_location_id is not distinct from b.warehouse_location_id and u.lot_number is not distinct from b.lot_number where u.id=any(units) and (b.quantity_base<>0 or b.quantity_reserved<>0))
 then blockers:=array_append(blockers,'Posted inventory balances or movement history exist. Reverse the stock movement first.');end if;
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
 impact:=jsonb_build_object('receipt_number',r.receipt_number,'cargo_count',cardinality(units),'cargo_object_count',cardinality(objects),'document_count',cardinality(docs),'assignment_count',a_count,'releases',cr_info,'shipments',ship_info,'blockers',to_jsonb(blockers),'fingerprint',md5(concat_ws('|',units::text,objects::text,lines::text,docs::text,links::text,cr_info::text,ship_info::text,r.updated_at::text,a_count::text,(select string_agg(id::text||':'||updated_at::text,',' order by id) from public.cargo_units where id=any(units)),(select string_agg(id::text||':'||coalesce(updated_at::text,''),',' order by id) from public.documents where id=any(docs)))));
 if p_confirmation is null then return impact;end if;
 if p_confirmation is distinct from r.receipt_number or p_expected is distinct from impact then raise exception 'The receipt or its dependencies changed. Review the deletion plan again.';end if;
 if cardinality(blockers)>0 then raise exception '%',array_to_string(blockers,' ');end if;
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
 insert into public.wr_deletion_history(organization_id,warehouse_receipt_id,receipt_number,impact) values(o,r.id,r.receipt_number,impact);
 return impact||jsonb_build_object('deleted',true);
end $function$
;

