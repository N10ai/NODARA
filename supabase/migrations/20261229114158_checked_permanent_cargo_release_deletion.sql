-- Checked permanent cargo release deletion. No existing records are deleted by this migration.
-- No existing records are deleted by this migration.
create table public.cr_deletion_history (
 id uuid primary key default gen_random_uuid(),
 organization_id uuid not null references public.organizations(id),
 cargo_release_id uuid not null unique,release_number text not null,
 deleted_by uuid not null,deleted_at timestamptz not null default now(),
 reason text not null,posted boolean not null,snapshot jsonb not null
);
create index cr_deletion_history_org_date_idx on public.cr_deletion_history(organization_id,deleted_at desc);
alter table public.cr_deletion_history enable row level security;
revoke all on public.cr_deletion_history from public,anon,authenticated;
grant select on public.cr_deletion_history to authenticated;
create policy cr_deletion_history_read on public.cr_deletion_history for select to authenticated using(auth.uid() is not null and public.nodara_is_org_member(organization_id));

create or replace function public.nodara_cr_delete_checked(p_id uuid,p_expected jsonb default null,p_confirmation text default null,p_reason text default null,p_return_confirmed boolean default false)
returns jsonb language plpgsql security definer set search_path='' as $$
declare r public.cargo_releases; o uuid; tx uuid; blockers text[]:='{}'; plan jsonb; snap jsonb; posted boolean; needs_return boolean; n integer;
begin
 select * into r from public.cargo_releases where id=p_id for update;
 if not found or auth.uid() is null or not public.nodara_is_org_member(r.organization_id) then raise exception 'Cargo release access denied' using errcode='42501';end if;
 o:=r.organization_id;
 select id into tx from public.transactions where organization_id=o and transaction_type='CARGO_RELEASE' and domain_record_id=r.id;
 perform 1 from public.cargo_release_lines where cargo_release_id=r.id and organization_id=o order by id for update;
 posted:=r.confirmed_at is not null or upper(r.status) in ('RELEASED','COMPLETED','CLOSED') or exists(select 1 from public.cargo_events where organization_id=o and transaction_type='CARGO_RELEASE' and transaction_id=r.id and event_type='INVENTORY_RELEASED');
 needs_return:=not posted and upper(r.status) not in ('CANCELLED','CANCELED') and (r.signed_at is not null or exists(select 1 from public.cargo_release_lines where cargo_release_id=r.id and organization_id=o and (coalesce(picked_quantity,0)>0 or staged_at is not null)) or exists(select 1 from public.cargo_release_pick_events where cargo_release_id=r.id and organization_id=o and reversed_at is null));
 if exists(select 1 from public.ftz_dispositions where cargo_release_id=r.id) or exists(select 1 from public.ftz_disposition_lines d join public.cargo_release_lines l on l.id=d.cargo_release_line_id where l.cargo_release_id=r.id) or exists(select 1 from public.ftz_inventory_ledger where organization_id=o and reference_id=r.id) or exists(select 1 from public.nodara_ftz_release_control(r.id) x where x.is_ftz) then blockers:=array_append(blockers,'FTZ disposition or ledger history exists. Use the compliance correction workflow.');end if;
 if exists(select 1 from public.cargo_release_lines l cross join lateral public.nodara_inventory_positions(o,null,null,null,l.cargo_unit_id) p where l.cargo_release_id=r.id and l.organization_id=o and p.regulatory_state<>'GENERAL') then blockers:=array_append(blockers,'Regulated cargo requires compliance correction before deletion.');end if;
 if exists(select 1 from public.transaction_relationships t where t.organization_id=o and (t.from_transaction_id=tx or t.to_transaction_id=tx) and not exists(select 1 from public.operational_links ol join public.transactions src on src.domain_record_id=ol.source_id and src.organization_id=o where ol.organization_id=o and ol.target_id=r.id and ol.target_type='CARGO_RELEASE' and ol.source_type in ('WR','WAREHOUSE_RECEIPT') and ol.relationship='RELEASED_TO' and ol.metadata->>'derived_from'='cargo_release_lines' and t.from_transaction_id=src.id and t.to_transaction_id=tx)) then blockers:=array_append(blockers,'A transaction registry relationship exists. Detach or correct it first.');end if;
 if exists(select 1 from public.operational_links where organization_id=o and active and ((source_type='CARGO_RELEASE' and source_id=r.id) or (target_type='CARGO_RELEASE' and target_id=r.id)) and not (target_type='CARGO_RELEASE' and target_id=r.id and source_type in ('WR','WAREHOUSE_RECEIPT') and relationship='RELEASED_TO' and metadata->>'derived_from'='cargo_release_lines')) then blockers:=array_append(blockers,'A downstream or manually linked transaction exists. Detach or correct it first.');end if;
 if exists(select 1 from public.warehouse_receipts where organization_id=o and expected_source_id=r.id) or exists(select 1 from public.transport_order_cargo where organization_id=o and source_id=r.id and upper(coalesce(source_type,'')) in ('CR','CARGO_RELEASE')) then blockers:=array_append(blockers,'A return receipt or transport movement uses this release. Correct it first.');end if;
 if exists(select 1 from public.operational_charges where organization_id=o and (transaction_id=tx or originating_transaction_id=tx or bill_on_transaction_id=tx or (source_id=r.id and source_type in ('CR','CARGO_RELEASE')))) or exists(select 1 from public.quote_transaction_links where transaction_id=tx) or exists(select 1 from public.service_requests where organization_id=o and target_id=r.id) then blockers:=array_append(blockers,'Billing, quote or service history is linked. Resolve it before deletion.');end if;
 if exists(select 1 from public.operation_reports where organization_id=o and context_id=r.id) or exists(select 1 from public.signature_requests where organization_id=o and (target_id=r.id or transaction_id=tx)) or exists(select 1 from public.instruction_requests where organization_id=o and source_id=r.id) then blockers:=array_append(blockers,'A work report, external signature or instruction record is linked. Resolve it before deletion.');end if;
 if exists(select 1 from public.documents d where d.organization_id=o and d.transaction_id=tx and (d.regulatory or d.ftz_controlled or d.entity_id is not null or d.warehouse_receipt_id is not null or d.cargo_unit_id is not null or d.cargo_object_id is not null or exists(select 1 from public.document_links l where l.document_id=d.id and (l.transaction_id is distinct from tx or l.entity_id is not null or l.cargo_object_id is not null)))) then blockers:=array_append(blockers,'Protected or shared documents exist. Resolve them through Document Studio first.');end if;
 if exists(select 1 from public.cargo_objects where organization_id=o and source_id=r.id and source_type='TRANSACTION') or exists(select 1 from public.warehouse_space_allocations where organization_id=o and transaction_type in ('CR','CARGO_RELEASE') and transaction_id=r.id) then blockers:=array_append(blockers,'Release-owned cargo or space reservations exist. Resolve those first.');end if;
 snap:=jsonb_build_object('release',to_jsonb(r),
 'lines',(select coalesce(jsonb_agg(to_jsonb(l) order by l.id),'[]') from public.cargo_release_lines l where l.cargo_release_id=r.id and l.organization_id=o),
 'evidence',(select coalesce(jsonb_agg(to_jsonb(e) order by e.id),'[]') from public.cargo_release_evidence e where e.cargo_release_id=r.id and e.organization_id=o),
 'documents',(select coalesce(jsonb_agg(to_jsonb(d) order by d.id),'[]') from public.documents d where d.transaction_id=tx and d.organization_id=o),
 'links',(select coalesce(jsonb_agg(to_jsonb(l) order by l.id),'[]') from public.operational_links l where l.organization_id=o and ((source_type='CARGO_RELEASE' and source_id=r.id) or (target_type='CARGO_RELEASE' and target_id=r.id))),
 'picks',(select coalesce(jsonb_agg(to_jsonb(p) order by p.id),'[]') from public.cargo_release_pick_events p where p.cargo_release_id=r.id and p.organization_id=o),
 'activity',(select coalesce(jsonb_agg(to_jsonb(a) order by a.id),'[]') from public.cargo_release_activity a where a.cargo_release_id=r.id and a.organization_id=o),
 'assignments',(select coalesce(jsonb_agg(to_jsonb(a) order by a.id),'[]') from public.cargo_assignments a where a.organization_id=o and a.transaction_type='CARGO_RELEASE' and a.transaction_id=r.id),
 'requests',(select coalesce(jsonb_agg(to_jsonb(a) order by a.id),'[]') from public.operations_request_transactions a where a.organization_id=o and a.cargo_release_id=r.id),
 'notes',(select coalesce(jsonb_agg(to_jsonb(t) order by t.id),'[]') from public.transaction_notes t where t.organization_id=o and (t.registry_transaction_id=tx or (t.transaction_type='CARGO_RELEASE' and t.transaction_id=r.id))),
 'allocations',(select coalesce(jsonb_agg(to_jsonb(a) order by a.id),'[]') from public.cargo_allocations a join public.cargo_release_lines l on l.id=a.cargo_release_line_id where l.cargo_release_id=r.id),
 'registry',(select to_jsonb(t) from public.transactions t where t.id=tx),
 'registry_relationships',(select coalesce(jsonb_agg(to_jsonb(t) order by t.id),'[]') from public.transaction_relationships t where t.from_transaction_id=tx or t.to_transaction_id=tx),
 'registry_activity',(select coalesce(jsonb_agg(to_jsonb(t) order by t.id),'[]') from public.transaction_activity_events t where t.transaction_id=tx),
 'registry_calculations',(select coalesce(jsonb_agg(to_jsonb(t) order by t.id),'[]') from public.calculation_snapshots t where t.transaction_id=tx),
 'stock_events',(select coalesce(jsonb_agg(to_jsonb(e) order by e.id),'[]') from public.cargo_events e where e.organization_id=o and e.transaction_type='CARGO_RELEASE' and e.transaction_id=r.id));
 plan:=jsonb_build_object('release_number',r.release_number,'status',r.status,'posted',posted,'return_required',needs_return,'line_count',jsonb_array_length(snap->'lines'),'evidence_count',jsonb_array_length(snap->'evidence'),'document_count',jsonb_array_length(snap->'documents'),'link_count',jsonb_array_length(snap->'links'),'blockers',to_jsonb(blockers),'fingerprint',md5(snap::text));
 if p_confirmation is null then return plan;end if;
 if p_confirmation is distinct from r.release_number or p_expected is distinct from plan then raise exception 'Record or dependencies changed. Review deletion again.';end if;
 if cardinality(blockers)>0 then raise exception '%',array_to_string(blockers,' ');end if;
 if nullif(btrim(p_reason),'') is null then raise exception 'Enter a deletion reason';end if;
 if needs_return and not coalesce(p_return_confirmed,false) then raise exception 'Confirm picked or staged cargo has physically returned to location';end if;
 insert into public.cr_deletion_history(organization_id,cargo_release_id,release_number,deleted_by,reason,posted,snapshot) values(o,r.id,r.release_number,auth.uid(),btrim(p_reason),posted,snap||jsonb_build_object('physical_return_confirmed',coalesce(p_return_confirmed,false)));
 -- Preserve receipt and release stock ledger events. Never credit physical stock on deletion.
 update public.cr_express_receipts set release_id=null where organization_id=o and release_id=r.id;
 update public.cargo_releases set signature_evidence_id=null,pickup_id_evidence_id=null where id=r.id and organization_id=o;
 delete from public.cargo_release_lines where cargo_release_id=r.id and organization_id=o;
 delete from public.cargo_assignments where organization_id=o and transaction_type='CARGO_RELEASE' and transaction_id=r.id;
 delete from public.operational_links where organization_id=o and ((source_type='CARGO_RELEASE' and source_id=r.id) or (target_type='CARGO_RELEASE' and target_id=r.id));
 delete from public.operations_request_transactions where organization_id=o and cargo_release_id=r.id;
 delete from public.document_links where organization_id=o and transaction_id=tx;
 update public.documents set transaction_id=null,is_current=false,status='ARCHIVED',metadata=coalesce(metadata,'{}')||jsonb_build_object('archived_by_cr_deletion',r.id,'former_release_number',r.release_number),updated_at=now() where organization_id=o and transaction_id=tx;
 delete from public.transaction_notes where organization_id=o and transaction_type='CARGO_RELEASE' and transaction_id=r.id;
 delete from public.cargo_releases where id=r.id and organization_id=o;
 get diagnostics n=row_count;if n<>1 then raise exception 'Release deletion failed';end if;
 return plan||jsonb_build_object('deleted',true);
end $$;
revoke all on function public.nodara_cr_delete_checked(uuid,jsonb,text,text,boolean) from public,anon;
grant execute on function public.nodara_cr_delete_checked(uuid,jsonb,text,text,boolean) to authenticated;

-- The same checked RPC is mandatory even for clients using the REST API.
revoke delete on public.cargo_releases from anon,authenticated;
-- A deleted release's registered evidence remains readable within its tenant,
-- and cannot be replaced, deleted, or reused through authenticated storage.
alter policy cr_evidence_storage_tenant on storage.objects using (
 bucket_id<>'nodara-evidence' or split_part(name,'/',2)<>'cargo-releases'
 or exists(select 1 from public.cargo_releases r where r.organization_id::text=split_part(objects.name,'/',1) and r.id::text=split_part(objects.name,'/',3) and public.nodara_is_org_member(r.organization_id))
 or exists(select 1 from public.cr_deletion_history h where h.organization_id::text=split_part(objects.name,'/',1) and h.cargo_release_id::text=split_part(objects.name,'/',3) and public.nodara_is_org_member(h.organization_id) and h.snapshot->'evidence' @> jsonb_build_array(jsonb_build_object('file_path',objects.name)))
);
alter policy cr_evidence_storage_no_delete on storage.objects using (
 bucket_id<>'nodara-evidence' or split_part(name,'/',2)<>'cargo-releases'
 or (not exists(select 1 from public.cargo_release_evidence e where e.file_path=objects.name)
 and not exists(select 1 from public.cr_deletion_history h where h.organization_id::text=split_part(objects.name,'/',1) and h.cargo_release_id::text=split_part(objects.name,'/',3) and h.snapshot->'evidence' @> jsonb_build_array(jsonb_build_object('file_path',objects.name))))
);
alter policy cr_evidence_storage_no_replace on storage.objects using (
 bucket_id<>'nodara-evidence' or split_part(name,'/',2)<>'cargo-releases'
 or (not exists(select 1 from public.cargo_release_evidence e where e.file_path=objects.name)
 and not exists(select 1 from public.cr_deletion_history h where h.organization_id::text=split_part(objects.name,'/',1) and h.cargo_release_id::text=split_part(objects.name,'/',3) and h.snapshot->'evidence' @> jsonb_build_array(jsonb_build_object('file_path',objects.name))))
) with check (
 bucket_id<>'nodara-evidence' or split_part(name,'/',2)<>'cargo-releases'
 or (not exists(select 1 from public.cargo_release_evidence e where e.file_path=objects.name)
 and not exists(select 1 from public.cr_deletion_history h where h.organization_id::text=split_part(objects.name,'/',1) and h.cargo_release_id::text=split_part(objects.name,'/',3) and h.snapshot->'evidence' @> jsonb_build_array(jsonb_build_object('file_path',objects.name))))
);

