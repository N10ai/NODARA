-- Record operator-verified authorization separately from physical receiving or an import.
create or replace function public.nodara_ftz_record_authorization(p_admission_id uuid,p_customer_id uuid,p_zone_status text,p_zone_site text,p_basis text,p_reference text,p_authorized_at timestamptz,p_identity_number text default null,p_note text default null)
returns uuid language plpgsql security invoker set search_path='' as $$
declare a public.ftz_admissions%rowtype;i uuid;cfg public.ftz_settings%rowtype;
begin
 select * into a from public.ftz_admissions where id=p_admission_id for update;
 if not found or auth.uid() is null or not public.nodara_is_org_member(a.organization_id) then raise exception 'Admission access denied';end if;
 if a.admission_status in ('CLOSED','CANCELLED') or exists(select 1 from public.ftz_inventory_ledger where admission_id=a.id) then raise exception 'Posted or cancelled admission cannot be changed';end if;
 if p_customer_id is null or not exists(select 1 from public.entities where id=p_customer_id and organization_id=a.organization_id) then raise exception 'Select a customer from this workspace';end if;
 if p_zone_status is null or p_zone_status not in ('PF','NPF','ZR','DOMESTIC') or nullif(btrim(p_zone_site),'') is null or p_basis is null or p_basis not in ('CBP_214','APPROVED_DIRECT_DELIVERY','DOCUMENTED_DOMESTIC_EXCEPTION') or nullif(btrim(p_reference),'') is null or p_authorized_at is null or p_authorized_at>now()+interval '5 minutes' then raise exception 'Record verified zone status, site, authorization basis, reference and date';end if;
 if p_basis='DOCUMENTED_DOMESTIC_EXCEPTION' and (p_zone_status<>'DOMESTIC' or nullif(btrim(p_note),'') is null) then raise exception 'Document the applicable domestic-status admission exception';end if;
 if exists(select 1 from public.ftz_expected_cargo e where e.admission_id=a.id and nullif(e.metadata->>'zone_status','') is not null and e.metadata->>'zone_status'<>p_zone_status) then raise exception 'Imported merchandise has a different zone status';end if;
 if exists(select 1 from public.ftz_admission_receipts ar join public.warehouse_receipts w on w.id=ar.warehouse_receipt_id join public.jobs j on j.id=w.job_id where ar.admission_id=a.id and j.customer_id is distinct from p_customer_id) then raise exception 'Linked receipts must belong to the same customer';end if;
 select id into i from public.ftz_inventory_identities where admission_id=a.id and organization_id=a.organization_id and status='OPEN' order by created_at limit 1;
 if i is null then
  select * into cfg from public.ftz_settings where organization_id=a.organization_id;
  if nullif(btrim(p_identity_number),'') is null then raise exception 'Enter the zone lot or unique identifier';end if;
  insert into public.ftz_inventory_identities(organization_id,admission_id,identity_type,identity_number,created_by) values(a.organization_id,a.id,coalesce(cfg.inventory_identification_method,'ZONE_LOT'),btrim(p_identity_number),auth.uid()) returning id into i;
 end if;
 update public.ftz_admissions set customer_entity_id=p_customer_id,requested_ftz_status=p_zone_status,cbp_admission_number=case when p_basis='CBP_214' then btrim(p_reference) else null end,authorized_at=p_authorized_at,admission_status=case when exists(select 1 from public.ftz_admission_receipts where admission_id=a.id) then 'RECEIVING' else 'AUTHORIZED' end,metadata=coalesce(metadata,'{}')||jsonb_build_object('authorization',jsonb_build_object('basis',p_basis,'reference',btrim(p_reference),'zone_site',btrim(p_zone_site),'zone_status',p_zone_status,'verified_by',auth.uid(),'verified_at',now(),'notes',p_note)),updated_at=now(),updated_by=auth.uid() where id=a.id;
 perform public.nodara_ftz_record_event(a.id,'AUTHORIZATION_RECORDED','Authorization evidence recorded',p_basis||' · '||p_reference,'ADMISSION',a.id,jsonb_build_object('zone_status',p_zone_status,'zone_site',p_zone_site,'authorized_at',p_authorized_at));
 return i;
end $$;
revoke all on function public.nodara_ftz_record_authorization(uuid,uuid,text,text,text,text,timestamptz,text,text) from public,anon;
grant execute on function public.nodara_ftz_record_authorization(uuid,uuid,text,text,text,text,timestamptz,text,text) to authenticated;

-- A whole WR may have one active admission. Multiple WRs can feed one admission.
-- Future mixed-admission WR support must use explicit line-level allocation.
create or replace function public.nodara_link_ftz_receipt(p_admission_id uuid,p_warehouse_receipt_id uuid)
returns boolean language plpgsql security definer set search_path='' as $$
declare a public.ftz_admissions%rowtype;w public.warehouse_receipts%rowtype;v_customer uuid;
begin
 select * into a from public.ftz_admissions where id=p_admission_id for update;
 if not found or auth.uid() is null or not public.nodara_is_org_member(a.organization_id) then raise exception 'Admission access denied';end if;
 if a.admission_status in ('CLOSED','CANCELLED') or exists(select 1 from public.ftz_inventory_ledger where admission_id=a.id) then raise exception 'Posted or cancelled admissions cannot be linked';end if;
 select * into w from public.warehouse_receipts where id=p_warehouse_receipt_id and organization_id=a.organization_id for update;
 if not found or w.status::text in ('cancelled','closed') then raise exception 'Select a valid WR from this workspace';end if;
 if exists(select 1 from public.ftz_admission_receipts ar join public.ftz_admissions ad on ad.id=ar.admission_id where ar.warehouse_receipt_id=w.id and ar.admission_id<>a.id and ad.admission_status<>'CANCELLED') then raise exception 'This WR is already linked to another admission. Separate cargo by regulatory admission first.';end if;
 select customer_id into v_customer from public.jobs where id=w.job_id and organization_id=a.organization_id;
 if a.customer_entity_id is not null and v_customer is not null and a.customer_entity_id<>v_customer then raise exception 'WR customer differs from admission customer';end if;
 if exists(select 1 from public.ftz_admission_receipts where admission_id=a.id and warehouse_receipt_id=w.id) then return true;end if;
 insert into public.ftz_admission_receipts(organization_id,admission_id,warehouse_receipt_id,created_by) values(a.organization_id,a.id,w.id,auth.uid());
 update public.ftz_admissions set customer_entity_id=coalesce(customer_entity_id,v_customer),admission_status='RECEIVING',updated_at=now(),updated_by=auth.uid() where id=a.id;
 delete from public.ftz_admission_reconciliation where admission_id=a.id;
 perform public.nodara_ftz_record_event(a.id,'WR_LINKED','Warehouse receipt linked',w.receipt_number,'WAREHOUSE_RECEIPT',w.id,'{}');
 return true;
end $$;
revoke all on function public.nodara_link_ftz_receipt(uuid,uuid) from public,anon;
grant execute on function public.nodara_link_ftz_receipt(uuid,uuid) to authenticated;

-- Lock posted classification/source records against direct client edits.
create or replace function public.nodara_ftz_draft_row_guard()
returns trigger language plpgsql security invoker set search_path='' as $$
declare aid uuid;oid uuid;a public.ftz_admissions%rowtype;
begin
 aid:=case when tg_op='DELETE' then old.admission_id else new.admission_id end;
 oid:=case when tg_op='DELETE' then old.organization_id else new.organization_id end;
 select * into a from public.ftz_admissions where id=aid for update;
 if found then
  if a.organization_id<>oid then raise exception 'Incorrect admission organization';end if;
  if exists(select 1 from public.ftz_inventory_ledger where admission_id=aid) then raise exception 'Posted FTZ source records are locked; use a documented correction';end if;
 end if;
 if tg_op='UPDATE' and (old.admission_id<>new.admission_id or old.organization_id<>new.organization_id) then raise exception 'Admission source identity cannot change';end if;
 if tg_op='DELETE' then return old;else return new;end if;
end $$;
create trigger nodara_ftz_expected_posted_guard before insert or update or delete on public.ftz_expected_cargo for each row execute function public.nodara_ftz_draft_row_guard();
create trigger nodara_ftz_receipt_posted_guard before insert or update or delete on public.ftz_admission_receipts for each row execute function public.nodara_ftz_draft_row_guard();
create trigger nodara_ftz_recon_posted_guard before insert or update or delete on public.ftz_admission_reconciliation for each row execute function public.nodara_ftz_draft_row_guard();
create or replace function public.nodara_ftz_posted_admission_guard()
returns trigger language plpgsql security invoker set search_path='' as $$
begin
 if exists(select 1 from public.ftz_inventory_ledger where admission_id=old.id) then
  if tg_op='DELETE' then raise exception 'Posted FTZ admission cannot be deleted';end if;
  if new.organization_id is distinct from old.organization_id or new.requested_ftz_status is distinct from old.requested_ftz_status or new.customer_entity_id is distinct from old.customer_entity_id or new.cbp_admission_number is distinct from old.cbp_admission_number or new.authorized_at is distinct from old.authorized_at or new.admission_number is distinct from old.admission_number or new.metadata->'authorization' is distinct from old.metadata->'authorization' then raise exception 'Posted FTZ admission authorization is locked';end if;
 end if;
 if tg_op='DELETE' then return old;else return new;end if;
end $$;
create trigger nodara_ftz_admission_posted_guard before update or delete on public.ftz_admissions for each row execute function public.nodara_ftz_posted_admission_guard();
revoke insert,update,delete on public.ftz_inventory_identity_cargo from public,anon,authenticated;

