CREATE OR REPLACE FUNCTION public.nodara_cr_delete_checked(p_id uuid, p_expected jsonb DEFAULT NULL::jsonb, p_confirmation text DEFAULT NULL::text, p_reason text DEFAULT NULL::text, p_return_confirmed boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
 if exists(select 1 from public.warehouse_receipts where organization_id=o and expected_source_id=r.id) then blockers:=array_append(blockers,'A return receipt uses this release. Correct the receipt before deleting its source.');end if;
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
 'transport_plans',(select coalesce(jsonb_agg(to_jsonb(c) order by c.id),'[]') from public.transport_order_cargo c where c.organization_id=o and c.source_id=r.id and upper(coalesce(c.source_type,'')) in ('CR','CARGO_RELEASE')),
 'registry',(select to_jsonb(t) from public.transactions t where t.id=tx),
 'registry_relationships',(select coalesce(jsonb_agg(to_jsonb(t) order by t.id),'[]') from public.transaction_relationships t where t.from_transaction_id=tx or t.to_transaction_id=tx),
 'registry_activity',(select coalesce(jsonb_agg(to_jsonb(t) order by t.id),'[]') from public.transaction_activity_events t where t.transaction_id=tx),
 'registry_calculations',(select coalesce(jsonb_agg(to_jsonb(t) order by t.id),'[]') from public.calculation_snapshots t where t.transaction_id=tx),
 'stock_events',(select coalesce(jsonb_agg(to_jsonb(e) order by e.id),'[]') from public.cargo_events e where e.organization_id=o and e.transaction_type='CARGO_RELEASE' and e.transaction_id=r.id));
 plan:=jsonb_build_object('release_number',r.release_number,'status',r.status,'posted',posted,'return_required',needs_return,'line_count',jsonb_array_length(snap->'lines'),'evidence_count',jsonb_array_length(snap->'evidence'),'document_count',jsonb_array_length(snap->'documents'),'link_count',jsonb_array_length(snap->'links'),'transport_count',jsonb_array_length(snap->'transport_plans'),'blockers',to_jsonb(blockers),'fingerprint',md5(snap::text));
 if p_confirmation is null then return plan;end if;
 if p_confirmation is distinct from r.release_number or p_expected is distinct from plan then raise exception 'Record or dependencies changed. Review deletion again.';end if;
 if cardinality(blockers)>0 then raise exception '%',array_to_string(blockers,' ');end if;
 p_reason:=coalesce(nullif(btrim(p_reason),''),'Operator confirmed permanent deletion');
 if needs_return and not coalesce(p_return_confirmed,false) then raise exception 'Confirm picked or staged cargo has physically returned to location';end if;
 insert into public.cr_deletion_history(organization_id,cargo_release_id,release_number,deleted_by,reason,posted,snapshot) values(o,r.id,r.release_number,auth.uid(),btrim(p_reason),posted,snap||jsonb_build_object('physical_return_confirmed',coalesce(p_return_confirmed,false)));
 -- Detach ordinary planning relationships. Preserve the transport line, its original references and audit history.
 update public.transport_order_cargo c set metadata=coalesce(c.metadata,'{}')||jsonb_build_object('former_release_id',r.id,'former_release_number',r.release_number,'former_release_line_id',c.source_line_id,'former_cargo_unit_id',c.cargo_unit_id,'source_detached_at',now(),'source_reference',r.release_number||' (deleted source)'),source_type=null,source_id=null,source_line_id=null,cargo_unit_id=null,updated_at=now() where c.organization_id=o and c.source_id=r.id and upper(coalesce(c.source_type,'')) in ('CR','CARGO_RELEASE');
 update public.transport_orders t set updated_at=now() where t.organization_id=o and exists(select 1 from jsonb_array_elements(snap->'transport_plans') x where (x->>'transport_order_id')::uuid=t.id);
 delete from public.transaction_relationships t where t.organization_id=o and (t.from_transaction_id=tx or t.to_transaction_id=tx);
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
end $function$
;

create or replace function public.nodara_cr_unload_confirmed(p_id uuid,p_lines jsonb,p_return_confirmed boolean default false)
returns jsonb language plpgsql security definer set search_path='' as $$
declare r public.cargo_releases;l public.cargo_release_lines;x jsonb;q numeric;rem numeric;n integer:=0; all_return boolean; any_return boolean; snapshots jsonb;affected uuid[];transport_ids uuid[];
begin
 r:=public.nodara_cr_lock_open(p_id);
 if jsonb_typeof(p_lines) is distinct from 'array' or jsonb_array_length(p_lines) not between 1 and 500 then raise exception 'Select 1 to 500 allocations';end if;
 if exists(select 1 from jsonb_array_elements(p_lines) j(item) group by j.item->>'line_id' having count(*)>1) then raise exception 'Duplicate allocations';end if;
 select array_agg((j.item->>'line_id')::uuid) into affected from jsonb_array_elements(p_lines) j(item);
 perform 1 from public.cargo_release_lines where organization_id=r.organization_id and cargo_release_id=r.id order by id for update;
 if (select count(*) from public.cargo_release_lines where organization_id=r.organization_id and cargo_release_id=r.id and id=any(affected))<>cardinality(affected) then raise exception 'Some allocations are no longer available';end if;
 all_return:=r.signed_at is not null or exists(select 1 from public.cargo_release_lines where cargo_release_id=r.id and organization_id=r.organization_id and staged_at is not null);
 any_return:=all_return or exists(select 1 from public.cargo_release_lines where cargo_release_id=r.id and organization_id=r.organization_id and id=any(affected) and picked_quantity>0);
 if any_return and not coalesce(p_return_confirmed,false) then raise exception 'Confirm picked or staged cargo affected by this change has physically returned to its location';end if;
 if exists(select 1 from public.ftz_dispositions where cargo_release_id=r.id and status in ('AUTHORIZED','POSTED')) then raise exception 'An authorized or posted FTZ disposition must be corrected before changing allocations';end if;
 if exists(select 1 from public.cargo_release_lines cl cross join lateral public.nodara_inventory_positions(r.organization_id,null,null,null,cl.cargo_unit_id) p where cl.cargo_release_id=r.id and cl.id=any(affected) and p.regulatory_state<>'GENERAL') then
  if any_return then raise exception 'Regulated picked cargo requires documented compliance correction';end if;
 end if;
 -- Validate all quantities before any mutation.
 for x in select value from jsonb_array_elements(p_lines) loop
  select * into l from public.cargo_release_lines where organization_id=r.organization_id and cargo_release_id=r.id and id=(x->>'line_id')::uuid;
  q:=(x->>'quantity')::numeric;
  if q is null or q<=0 or q>l.requested_quantity or q::text in ('NaN','Infinity','-Infinity') then raise exception 'Unload quantity must be positive and no greater than allocated';end if;
  if q<l.requested_quantity and exists(select 1 from public.cargo_units u where u.id=l.cargo_unit_id and (u.track_individually or nullif(u.serial_number,'') is not null)) then raise exception 'Unload serialized cargo as a whole line';end if;
 end loop;
 snapshots:=jsonb_build_object('lines',(select coalesce(jsonb_agg(to_jsonb(cl)),'[]') from public.cargo_release_lines cl where cl.cargo_release_id=r.id and cl.organization_id=r.organization_id and (all_return or cl.id=any(affected))),
 'pick_events',(select coalesce(jsonb_agg(to_jsonb(p)),'[]') from public.cargo_release_pick_events p where p.cargo_release_id=r.id and p.organization_id=r.organization_id and (all_return or p.cargo_release_line_id=any(affected))),
 'evidence',(select coalesce(jsonb_agg(to_jsonb(e)),'[]') from public.cargo_release_evidence e where e.cargo_release_id=r.id and e.organization_id=r.organization_id and e.cargo_release_line_id=any(affected)),
 'signature',r.signature_evidence_id,'returned',p_return_confirmed,'requested_unload',p_lines);
 perform public.nodara_cr_event(r.id,'ALLOCATION','Confirmed unload; prior allocation and pick evidence retained',snapshots);
 if all_return then perform public.nodara_cr_reopen_preparation(r.id,'Operator confirmed return for cargo unload');end if;
 update public.cargo_release_pick_events set reversed_at=now(),reversed_by=auth.uid(),reversal_reason='Confirmed unload' where cargo_release_id=r.id and organization_id=r.organization_id and reversed_at is null and (all_return or cargo_release_line_id=any(affected));
 update public.cargo_release_lines set picked_quantity=0,staged_at=null,staged_by=null,pick_status=case when pick_exception is not null then 'EXCEPTION' else 'PENDING' end,picked_at=null,picked_by=null
 where cargo_release_id=r.id and organization_id=r.organization_id and (all_return or id=any(affected)) and (picked_quantity>0 or staged_at is not null);
 for x in select value from jsonb_array_elements(p_lines) order by value->>'line_id' loop
  select * into l from public.cargo_release_lines where organization_id=r.organization_id and cargo_release_id=r.id and id=(x->>'line_id')::uuid;
  q:=(x->>'quantity')::numeric;rem:=l.requested_quantity-q;
  select array_agg(distinct transport_order_id) into transport_ids from public.transport_order_cargo where organization_id=r.organization_id and source_id=r.id and source_line_id=l.id and upper(coalesce(source_type,'')) in ('CR','CARGO_RELEASE') and (rem=0 or quantity>rem);
  update public.transport_order_cargo c set metadata=coalesce(c.metadata,'{}')||jsonb_build_object('former_release_id',r.id,'former_release_number',r.release_number,'former_release_line_id',l.id,'former_cargo_unit_id',c.cargo_unit_id,'source_reference',r.release_number||' (allocation changed)','source_detached_at',now()),source_type=null,source_id=null,source_line_id=null,cargo_unit_id=null,updated_at=now()
  where c.organization_id=r.organization_id and c.source_id=r.id and c.source_line_id=l.id and upper(coalesce(c.source_type,'')) in ('CR','CARGO_RELEASE') and (rem=0 or c.quantity>rem);
  update public.transport_orders set updated_at=now() where organization_id=r.organization_id and id=any(coalesce(transport_ids,'{}'::uuid[]));
  if rem=0 then
   delete from public.cargo_release_lines where id=l.id and organization_id=r.organization_id;
   update public.cargo_assignments a set status='CANCELLED',updated_at=now() from public.cargo_units c where c.id=l.cargo_unit_id and a.cargo_object_id=c.cargo_object_id and a.organization_id=r.organization_id and a.transaction_id=r.id and a.transaction_type='CARGO_RELEASE';
  else
   update public.cargo_release_lines set requested_quantity=rem where id=l.id and organization_id=r.organization_id;
  end if;
  n:=n+1;
 end loop;
 perform public.nodara_cr_sync_state(r.id);
 return jsonb_build_object('unloaded',n);
end $$;
revoke all on function public.nodara_cr_unload_confirmed(uuid,jsonb,boolean) from public,anon;
grant execute on function public.nodara_cr_unload_confirmed(uuid,jsonb,boolean) to authenticated;
