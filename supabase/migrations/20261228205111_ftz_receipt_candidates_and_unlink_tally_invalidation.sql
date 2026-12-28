-- Candidate lists respect active admissions and owner; unlink invalidates the full draft tally.
create or replace function public.nodara_ftz_receipt_candidates(p_admission_id uuid,p_search text default null)
returns table(id uuid,receipt_number text,status text,created_at timestamptz) language sql stable security invoker set search_path='' as $$
 select w.id,w.receipt_number,w.status::text,w.created_at from public.warehouse_receipts w
 join public.ftz_admissions a on a.id=p_admission_id and a.organization_id=w.organization_id
 left join public.jobs j on j.id=w.job_id and j.organization_id=w.organization_id
 where auth.uid() is not null and public.nodara_is_org_member(a.organization_id) and a.admission_status not in('CLOSED','CANCELLED') and w.status::text not in('cancelled','closed')
 and (a.customer_entity_id is null or j.customer_id is null or a.customer_entity_id=j.customer_id)
 and not exists(select 1 from public.ftz_admission_receipts ar join public.ftz_admissions ad on ad.id=ar.admission_id where ar.warehouse_receipt_id=w.id and ad.admission_status<>'CANCELLED')
 and (nullif(btrim(p_search),'') is null or strpos(lower(w.receipt_number),lower(btrim(p_search)))>0)
 order by w.created_at desc limit 40
$$;
create or replace function public.nodara_ftz_admission_candidates(p_warehouse_receipt_id uuid,p_search text default null)
returns table(id uuid,admission_number text,source_reference text,admission_status text,identity_number text) language sql stable security invoker set search_path='' as $$
 select a.id,a.admission_number,a.source_reference,a.admission_status,i.identity_number from public.warehouse_receipts w
 join public.ftz_admissions a on a.organization_id=w.organization_id
 left join public.jobs j on j.id=w.job_id and j.organization_id=w.organization_id
 left join public.ftz_inventory_identities i on i.admission_id=a.id and i.status='OPEN'
 where w.id=p_warehouse_receipt_id and auth.uid() is not null and public.nodara_is_org_member(w.organization_id) and a.admission_status not in('CLOSED','CANCELLED') and w.status::text not in('cancelled','closed')
 and (a.customer_entity_id is null or j.customer_id is null or a.customer_entity_id=j.customer_id)
 and not exists(select 1 from public.ftz_admission_receipts ar join public.ftz_admissions ad on ad.id=ar.admission_id where ar.warehouse_receipt_id=w.id and ad.admission_status<>'CANCELLED')
 and (nullif(btrim(p_search),'') is null or strpos(lower(concat_ws(' ',a.admission_number,a.source_reference)),lower(btrim(p_search)))>0)
 order by a.created_at desc limit 40
$$;
create or replace function public.nodara_unlink_ftz_receipt(p_admission_id uuid,p_warehouse_receipt_id uuid)
returns boolean language plpgsql security definer set search_path='' as $$
declare a public.ftz_admissions%rowtype;n int;
begin
 select * into a from public.ftz_admissions where id=p_admission_id for update;
 if not found or auth.uid() is null or not public.nodara_is_org_member(a.organization_id) then raise exception 'Admission access denied';end if;
 if a.admission_status in('CLOSED','CANCELLED') or exists(select 1 from public.ftz_inventory_ledger where admission_id=a.id) then raise exception 'Only unposted active admissions can unlink receipts';end if;
 delete from public.ftz_admission_receipts where admission_id=a.id and warehouse_receipt_id=p_warehouse_receipt_id;
 if not found then return false;end if;
 delete from public.ftz_admission_reconciliation where admission_id=a.id;get diagnostics n=row_count;
 perform public.nodara_ftz_record_event(a.id,'WR_UNLINKED','Warehouse receipt unlinked; tally invalidated',null,'WAREHOUSE_RECEIPT',p_warehouse_receipt_id,jsonb_build_object('invalidated_tally_rows',n));
 return true;
end $$;
revoke all on function public.nodara_ftz_receipt_candidates(uuid,text),public.nodara_ftz_admission_candidates(uuid,text),public.nodara_unlink_ftz_receipt(uuid,uuid) from public,anon;
grant execute on function public.nodara_ftz_receipt_candidates(uuid,text),public.nodara_ftz_admission_candidates(uuid,text),public.nodara_unlink_ftz_receipt(uuid,uuid) to authenticated;
