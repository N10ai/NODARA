create index if not exists nodara_ftz_ledger_org_date on public.ftz_inventory_ledger(organization_id,occurred_at,inventory_identity_id,cargo_object_id);
create index if not exists nodara_ftz_recon_admission on public.ftz_admission_reconciliation(admission_id,cargo_object_id,expected_cargo_id);
create index if not exists nodara_ftz_receipt_admission on public.ftz_admission_receipts(warehouse_receipt_id,admission_id);
create unique index if not exists nodara_ftz_unique_admission_post on public.ftz_inventory_ledger(admission_id,cargo_object_id) where event_type='ADMISSION_POST';

-- Posting is explicit, immutable, and uses the documented effective admission date.
create or replace function public.nodara_ftz_post_verified_admission(p_admission_id uuid,p_effective_at timestamptz)
returns integer language plpgsql security definer set search_path='' as $$
declare a public.ftz_admissions%rowtype;i public.ftz_inventory_identities%rowtype;n int;v_count int;v_existing int;
begin
 select * into a from public.ftz_admissions where id=p_admission_id for update;
 if not found or auth.uid() is null or not public.nodara_is_org_member(a.organization_id) then raise exception 'Admission access denied';end if;
 select count(*) into v_existing from public.ftz_inventory_ledger where admission_id=a.id and event_type='ADMISSION_POST';
 if v_existing>0 then return v_existing;end if;
 if a.admission_status='CANCELLED' or a.authorized_at is null or a.customer_entity_id is null or a.requested_ftz_status is null or nullif(a.metadata#>>'{authorization,reference}','') is null or nullif(a.metadata#>>'{authorization,zone_site}','') is null then raise exception 'Record verified admission authorization, customer, status and site first';end if;
 if p_effective_at is null or p_effective_at>now()+interval '5 minutes' then raise exception 'Enter the documented effective admission date/time, not a future date';end if;
 select count(*) into n from public.ftz_inventory_identities where admission_id=a.id and organization_id=a.organization_id and status='OPEN';
 if n<>1 then raise exception 'Admission must have exactly one open inventory identity';end if;
 select * into i from public.ftz_inventory_identities where admission_id=a.id and organization_id=a.organization_id and status='OPEN' for update;
 if not exists(select 1 from public.ftz_admission_reconciliation where admission_id=a.id and cargo_object_id is not null and received_quantity>0) then raise exception 'Complete the documented receiving tally before posting';end if;
 if exists(select 1 from public.ftz_admission_reconciliation where admission_id=a.id and (resolution_status='OPEN' or (variance_quantity<>0 and (variance_type<>'SHORT' or resolution_status<>'EXPLAINED' or nullif(resolution_note,'') is null)))) then raise exception 'Resolve discrepancies; unexpected cargo needs corrected supporting documentation';end if;
 if exists(select 1 from public.ftz_admission_receipts ar join public.ftz_admission_receipts other on other.warehouse_receipt_id=ar.warehouse_receipt_id and other.admission_id<>a.id join public.ftz_admissions oa on oa.id=other.admission_id where ar.admission_id=a.id and oa.admission_status<>'CANCELLED') then raise exception 'Receipt is linked to multiple active admissions';end if;
 -- Serialize against cargo movements/releases. Lock physical control records in a deterministic order.
 perform 1 from public.cargo_units c where c.organization_id=a.organization_id and c.id in (select cargo_id from public.nodara_ftz_actual_cargo(a.id)) order by c.id for update;
 if exists(select 1 from public.nodara_ftz_actual_cargo(a.id) p where not p.eligible or not p.zone_location or p.owner_id is distinct from a.customer_entity_id) then raise exception 'All received control lines must be valid, customer-owned and placed in an active configured FTZ location';end if;
 if exists(select 1 from public.ftz_expected_cargo e where e.admission_id=a.id and (select coalesce(sum(r.expected_quantity),0) from public.ftz_admission_reconciliation r where r.admission_id=a.id and r.expected_cargo_id=e.id and upper(trim(r.quantity_uom))=upper(trim(e.uom)))<>e.quantity) then raise exception 'Expected cargo changed; run tally-in again';end if;
 if exists(select 1 from public.nodara_ftz_actual_cargo(a.id) p where (select coalesce(sum(r.received_quantity),0) from public.ftz_admission_reconciliation r where r.admission_id=a.id and r.cargo_object_id=p.cargo_object_id and upper(trim(r.quantity_uom))=upper(trim(p.uom)))<>p.quantity) then raise exception 'Physical cargo changed; run tally-in again';end if;
 if exists(select 1 from public.ftz_admission_reconciliation r left join public.ftz_expected_cargo e on e.id=r.expected_cargo_id and e.admission_id=a.id left join public.nodara_ftz_actual_cargo(a.id) p on p.cargo_object_id=r.cargo_object_id where r.admission_id=a.id and (e.id is null or (r.cargo_object_id is not null and (p.cargo_object_id is null or r.received_quantity<=0 or r.expected_quantity<>r.received_quantity or r.resolution_status<>'MATCHED' or public.nodara_ftz_match_key(e.part_number,e.description,e.uom)<>public.nodara_ftz_match_key(p.part_number,p.description,p.uom) or upper(trim(r.quantity_uom))<>p.uom or (nullif(e.metadata->>'lot_number','') is not null and upper(btrim(e.metadata->>'lot_number')) is distinct from upper(btrim(p.lot_number))))))) then raise exception 'Tally allocation is inconsistent; reconcile again';end if;
 if exists(select 1 from public.ftz_admission_reconciliation r join public.ftz_expected_cargo e on e.id=r.expected_cargo_id where r.admission_id=a.id and r.received_quantity>0 and ((nullif(e.metadata->>'unit_value','') is null or coalesce(e.metadata->>'currency','')!~'^[A-Z]{3}$') and nullif(btrim(e.metadata->>'value_reference'),'') is null)) then raise exception 'Record unit customs value/currency or the available external financial record reference for each matched expected line';end if;
 if exists(select 1 from public.ftz_admission_reconciliation r join public.ftz_expected_cargo e on e.id=r.expected_cargo_id where r.admission_id=a.id and r.received_quantity>0 and nullif(e.metadata->>'zone_status','') is not null and e.metadata->>'zone_status'<>a.requested_ftz_status) then raise exception 'Expected merchandise contains a differing zone status';end if;
 if exists(select 1 from public.nodara_ftz_actual_cargo(a.id) p join public.cargo_units c on c.id=p.cargo_id where c.inventory_item_id is not null and not exists(select 1 from public.inventory_balances b where b.organization_id=a.organization_id and b.inventory_item_id=c.inventory_item_id and b.warehouse_location_id is not distinct from c.warehouse_location_id and b.lot_number is not distinct from c.lot_number and b.quantity_base>=c.quantity)) then raise exception 'A linked product has no reconciled warehouse receipt balance. Correct the physical stock first.';end if;
 insert into public.ftz_inventory_identity_cargo(organization_id,inventory_identity_id,cargo_object_id,assigned_by)
 select a.organization_id,i.id,p.cargo_object_id,auth.uid() from public.nodara_ftz_actual_cargo(a.id) p where p.eligible
 on conflict(inventory_identity_id,cargo_object_id) do nothing;
 insert into public.ftz_inventory_ledger(organization_id,inventory_identity_id,admission_id,cargo_object_id,event_type,quantity_delta,uom,reference_type,reference_id,reference_number,metadata,occurred_at,created_by)
 select a.organization_id,i.id,a.id,p.cargo_object_id,'ADMISSION_POST',p.quantity,p.uom,'ADMISSION',a.id,a.admission_number,
 jsonb_build_object('control',jsonb_build_object('zone_status',a.requested_ftz_status,'zone_site',a.metadata#>>'{authorization,zone_site}','description',p.description,'part_number',p.part_number,'lot_number',p.lot_number,'customer_id',p.owner_id,'receipt_id',p.receipt_id,'receipt_number',p.receipt_number,'location_code',p.location_code,'cbp_reference',a.metadata#>>'{authorization,reference}','hts',coalesce(nullif(min(e.metadata->>'hts'),''),p.hts),'origin',coalesce(nullif(min(e.metadata->>'origin'),''),p.origin),'manufacturer_id',coalesce(nullif(min(e.metadata->>'manufacturer_id'),''),p.manufacturer),'unit_value',min(e.metadata->>'unit_value'),'currency',min(e.metadata->>'currency'),'value_reference',min(e.metadata->>'value_reference'),'source_lines',jsonb_agg(jsonb_build_object('expected_line_id',e.id,'line_no',e.line_no,'quantity',r.received_quantity,'description',e.description,'details',e.metadata) order by e.line_no,e.id)),'posting_recorded_at',now(),'method','EXACT_QUANTITY_V2'),
 p_effective_at,auth.uid()
 from public.nodara_ftz_actual_cargo(a.id) p join public.ftz_admission_reconciliation r on r.admission_id=a.id and r.cargo_object_id=p.cargo_object_id and r.received_quantity>0 join public.ftz_expected_cargo e on e.id=r.expected_cargo_id
 group by p.cargo_object_id,p.quantity,p.uom,p.description,p.part_number,p.lot_number,p.owner_id,p.receipt_id,p.receipt_number,p.location_code,p.hts,p.origin,p.manufacturer;
 get diagnostics v_count=row_count;
 if v_count=0 then raise exception 'No stock to post';end if;
 update public.ftz_admissions set admission_status='CLOSED',closed_at=now(),updated_at=now(),updated_by=auth.uid() where id=a.id;
 -- OPEN is the existing valid active identity state. Close it only after depletion.
 perform public.nodara_ftz_record_event(a.id,'INVENTORY_POSTED','FTZ inventory posted',v_count||' control line(s)','INVENTORY_IDENTITY',i.id,jsonb_build_object('ledger_lines',v_count,'effective_at',p_effective_at));
 return v_count;
end $$;
revoke all on function public.nodara_ftz_post_verified_admission(uuid,timestamptz) from public,anon;
grant execute on function public.nodara_ftz_post_verified_admission(uuid,timestamptz) to authenticated;
create or replace function public.nodara_post_ftz_admission_inventory(p_admission_id uuid)
returns integer language plpgsql security invoker set search_path='' as $$
begin raise exception 'Open the updated FTZ inventory tab to post using the documented effective admission date';end $$;

