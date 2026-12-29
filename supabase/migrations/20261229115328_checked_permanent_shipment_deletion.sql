-- Checked deletion of unposted shipments; shared receipt inventory stays intact.
create table public.shipment_deletion_history (
 id uuid primary key default gen_random_uuid(), organization_id uuid not null references public.organizations(id),
 shipment_id uuid not null unique, shipment_number text not null, deleted_by uuid not null, deleted_at timestamptz not null default now(),
 reason text not null, snapshot jsonb not null
);
alter table public.shipment_deletion_history enable row level security;
create index shipment_deletion_history_org_date_idx on public.shipment_deletion_history(organization_id,deleted_at desc);
revoke all on public.shipment_deletion_history from public,anon,authenticated;
grant select on public.shipment_deletion_history to authenticated;
create policy shipment_deletion_history_read on public.shipment_deletion_history for select to authenticated using(auth.uid() is not null and public.nodara_is_org_member(organization_id));
create or replace function public.nodara_shipment_delete_checked(p_id uuid,p_expected jsonb default null,p_confirmation text default null,p_reason text default null)
returns jsonb language plpgsql security definer set search_path='' as $$
declare s public.shipments; o uuid; tx uuid; blockers text[]:='{}'; owned uuid[]; snap jsonb; plan jsonb; n int;
begin
 select * into s from public.shipments where id=p_id for update;
 if not found or auth.uid() is null or not public.nodara_is_org_member(s.organization_id) then raise exception 'Shipment access denied' using errcode='42501';end if;
 o:=s.organization_id;
 select id into tx from public.transactions where organization_id=o and transaction_type='SHIPMENT' and domain_record_id=s.id;
 select coalesce(array_agg(id order by id),'{}') into owned from public.cargo_objects where organization_id=o and source_id=s.id and source_type in ('TRANSACTION','SHIPMENT');
 perform 1 from public.cargo_objects where id=any(owned) order by id for update;
 if upper(s.status) not in ('DRAFT','BOOKED','CANCELLED','CANCELED') or s.actual_departure is not null or s.actual_arrival is not null then blockers:=array_append(blockers,'Shipment has progressed beyond booking. Correct the movement before deletion.');end if;
 if exists(select 1 from public.shipment_document_issues where shipment_id=s.id and upper(status) in ('ISSUED','VOID')) then blockers:=array_append(blockers,'Issued or voided shipping documents must be preserved.');end if;
 if exists(select 1 from public.consolidation_houses where shipment_id=s.id) or exists(select 1 from public.consolidation_container_cargo where shipment_id=s.id) then blockers:=array_append(blockers,'Shipment belongs to a consolidation. Detach it first.');end if;
 if exists(select 1 from public.operational_links where organization_id=o and active and ((source_type='SHIPMENT' and source_id=s.id) or (target_type='SHIPMENT' and target_id=s.id))) or exists(select 1 from public.transaction_relationships where organization_id=o and (from_transaction_id=tx or to_transaction_id=tx)) then blockers:=array_append(blockers,'A linked operational transaction exists. Resolve the relationship first.');end if;
 if exists(select 1 from public.warehouse_receipts where organization_id=o and expected_source_id=s.id) or exists(select 1 from public.transport_order_cargo where organization_id=o and source_id=s.id and upper(coalesce(source_type,''))='SHIPMENT') then blockers:=array_append(blockers,'A receipt or transport order relies on this shipment. Resolve first.');end if;
 if exists(select 1 from public.operational_charges where organization_id=o and (transaction_id=tx or originating_transaction_id=tx or bill_on_transaction_id=tx or (source_id=s.id and source_type='SHIPMENT'))) or exists(select 1 from public.quote_transaction_links where transaction_id=tx) or exists(select 1 from public.service_requests where organization_id=o and target_id=s.id) or exists(select 1 from public.operation_reports where organization_id=o and context_id=s.id) or exists(select 1 from public.signature_requests where organization_id=o and (target_id=s.id or transaction_id=tx)) or exists(select 1 from public.instruction_requests where organization_id=o and source_id=s.id) then blockers:=array_append(blockers,'Billing, services, reports, instructions or signature history exists. Resolve it first.');end if;
 if exists(select 1 from public.documents d where d.organization_id=o and d.transaction_id=tx and (d.regulatory or d.ftz_controlled or d.entity_id is not null or d.warehouse_receipt_id is not null or d.cargo_unit_id is not null or (d.cargo_object_id is not null and not d.cargo_object_id=any(owned)) or exists(select 1 from public.document_links l where l.document_id=d.id and (l.transaction_id is distinct from tx or l.entity_id is not null or (l.cargo_object_id is not null and not l.cargo_object_id=any(owned)))))) then blockers:=array_append(blockers,'Protected or shared documents exist. Resolve through Document Studio first.');end if;
 if exists(select 1 from public.cargo_units where cargo_object_id=any(owned))
 or exists(select 1 from public.cargo_objects where parent_cargo_id=any(owned) and not id=any(owned))
 or exists(select 1 from public.cargo_assignments where cargo_object_id=any(owned) and (transaction_type<>'SHIPMENT' or transaction_id<>s.id) and status<>'REMOVED')
 or exists(select 1 from public.cargo_events where (cargo_object_id=any(owned) or from_cargo_id=any(owned) or to_cargo_id=any(owned)) and event_type in ('INVENTORY_RECEIVED','INVENTORY_RELEASED'))
 or exists(select 1 from public.ftz_inventory_identity_cargo where cargo_object_id=any(owned))
 or exists(select 1 from public.ftz_inventory_ledger where cargo_object_id=any(owned))
 or exists(select 1 from public.ftz_admission_reconciliation where cargo_object_id=any(owned))
 or exists(select 1 from public.ftz_disposition_lines where cargo_object_id=any(owned))
 or exists(select 1 from public.consolidation_container_cargo where cargo_object_id=any(owned))
 or exists(select 1 from public.documents where cargo_object_id=any(owned) and transaction_id is distinct from tx)
 or exists(select 1 from public.document_links where cargo_object_id=any(owned) and transaction_id is distinct from tx)
 then blockers:=array_append(blockers,'Shipment-owned cargo has shared, stock or regulatory history. Resolve it before deletion.');end if;
 if exists(select 1 from public.cargo_events where organization_id=o and transaction_id=s.id and transaction_type='SHIPMENT' and event_type in ('INVENTORY_RECEIVED','INVENTORY_RELEASED')) then blockers:=array_append(blockers,'Shipment has posted inventory activity. Correct it first.');end if;
 snap:=jsonb_build_object('shipment',to_jsonb(s),
 'registry',(select to_jsonb(t) from public.transactions t where t.id=tx),
 'assignments',(select coalesce(jsonb_agg(to_jsonb(a) order by a.id),'[]') from public.cargo_assignments a where a.organization_id=o and a.transaction_type='SHIPMENT' and a.transaction_id=s.id),
 'owned_cargo',(select coalesce(jsonb_agg(to_jsonb(c) order by c.id),'[]') from public.cargo_objects c where c.id=any(owned)),
 'owned_events',(select coalesce(jsonb_agg(to_jsonb(e) order by e.id),'[]') from public.cargo_events e where e.cargo_object_id=any(owned)),
 'houses',(select coalesce(jsonb_agg(to_jsonb(h) order by h.id),'[]') from public.shipment_houses h where h.shipment_id=s.id),
 'issues',(select coalesce(jsonb_agg(to_jsonb(d) order by d.id),'[]') from public.shipment_document_issues d where d.shipment_id=s.id),
 'documents',(select coalesce(jsonb_agg(to_jsonb(d) order by d.id),'[]') from public.documents d where d.transaction_id=tx),
 'requests',(select coalesce(jsonb_agg(to_jsonb(t) order by t.id),'[]') from public.operations_request_transactions t where t.shipment_id=s.id),
 'notes',(select coalesce(jsonb_agg(to_jsonb(t) order by t.id),'[]') from public.transaction_notes t where t.organization_id=o and (t.registry_transaction_id=tx or (t.transaction_type='SHIPMENT' and t.transaction_id=s.id))));
 plan:=jsonb_build_object('shipment_number',s.shipment_number,'status',s.status,'assignment_count',jsonb_array_length(snap->'assignments'),'owned_count',cardinality(owned),'document_count',jsonb_array_length(snap->'documents'),'house_count',jsonb_array_length(snap->'houses'),'blockers',to_jsonb(blockers),'fingerprint',md5(snap::text));
 if p_confirmation is null then return plan;end if;
 if p_expected is distinct from plan or p_confirmation is distinct from s.shipment_number then raise exception 'Shipment or dependencies changed. Review again.';end if;
 if cardinality(blockers)>0 then raise exception '%',array_to_string(blockers,' ');end if;
 if nullif(btrim(p_reason),'') is null then raise exception 'Enter a deletion reason';end if;
 insert into public.shipment_deletion_history(organization_id,shipment_id,shipment_number,deleted_by,reason,snapshot) values(o,s.id,s.shipment_number,auth.uid(),btrim(p_reason),snap);
 delete from public.cargo_assignments where organization_id=o and transaction_type='SHIPMENT' and transaction_id=s.id;
 delete from public.operational_links where organization_id=o and ((source_type='SHIPMENT' and source_id=s.id) or (target_type='SHIPMENT' and target_id=s.id));
 delete from public.operations_request_transactions where organization_id=o and shipment_id=s.id;
 update public.operations_requests set shipment_id=null where organization_id=o and shipment_id=s.id;
 delete from public.document_links where organization_id=o and transaction_id=tx;
 update public.documents set transaction_id=null,cargo_object_id=case when cargo_object_id=any(owned) then null else cargo_object_id end,is_current=false,status='ARCHIVED',metadata=coalesce(metadata,'{}')||jsonb_build_object('archived_by_shipment_deletion',s.id,'former_shipment_number',s.shipment_number),updated_at=now() where organization_id=o and transaction_id=tx;
 delete from public.transaction_notes where organization_id=o and transaction_type='SHIPMENT' and transaction_id=s.id;
 delete from public.shipment_document_issues where shipment_id=s.id;
 delete from public.shipment_houses where shipment_id=s.id;
 delete from public.shipments where id=s.id and organization_id=o;
 get diagnostics n=row_count;if n<>1 then raise exception 'Shipment deletion failed';end if;
 delete from public.cargo_objects where organization_id=o and id=any(owned);
 return plan||jsonb_build_object('deleted',true);
end $$;
revoke all on function public.nodara_shipment_delete_checked(uuid,jsonb,text,text) from public,anon;
grant execute on function public.nodara_shipment_delete_checked(uuid,jsonb,text,text) to authenticated;
-- Older browser versions must refresh rather than bypass the checked workflow.
revoke execute on function public.nodara_delete_shipment(uuid) from public,anon,authenticated;
revoke execute on function public.delete_shipments_safe(uuid[]) from public,anon,authenticated;
revoke delete on public.shipments from anon,authenticated;

