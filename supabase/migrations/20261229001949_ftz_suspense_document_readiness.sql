-- The existing bucket policies permitted any signed-in user across organizations.
-- All stored objects checked before this migration use the organization UUID prefix.
create policy nodara_docs_org_scope on storage.objects as restrictive for all to authenticated
using (case when bucket_id='nodara-documents' then case when split_part(name,'/',1) ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then public.nodara_is_org_member(split_part(name,'/',1)::uuid) else false end else true end)
with check (case when bucket_id='nodara-documents' then case when split_part(name,'/',1) ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then public.nodara_is_org_member(split_part(name,'/',1)::uuid) else false end else true end);

-- Managed intake profiles supplement physical receipts; they never create admitted inventory.
create table public.ftz_intake_cases(
 admission_id uuid primary key references public.ftz_admissions(id) on delete cascade,
 organization_id uuid not null references public.organizations(id),
 profile jsonb not null default '{}',
 updated_at timestamptz not null default now(),
 updated_by uuid not null references auth.users(id)
);
alter table public.ftz_intake_cases enable row level security;
create policy ftz_intake_read on public.ftz_intake_cases for select to authenticated using(public.nodara_is_org_member(organization_id));
revoke all on public.ftz_intake_cases from public,anon,authenticated;
grant select on public.ftz_intake_cases to authenticated;
create index ftz_intake_org on public.ftz_intake_cases(organization_id,updated_at desc);
create index if not exists ftz_intake_document_context on public.document_links(organization_id,context_type,context_id,document_id);

-- The file must exist, remain current/active, and be attached to the SAME admission/workspace.
create or replace function public.nodara_ftz_intake_status(p_admission_id uuid)
returns jsonb language plpgsql stable security invoker set search_path='' as $$
declare a public.ftz_admissions;c public.ftz_intake_cases;p jsonb;req text[];r text;missing text[]:='{}';files jsonb;received timestamptz;has_difference boolean;assigned boolean;go_at timestamptz;review_due timestamptz;done boolean;
begin
 select * into a from public.ftz_admissions where id=p_admission_id;
 if a.id is null or not public.nodara_is_org_member(a.organization_id) then raise exception 'Admission access denied';end if;
 select * into c from public.ftz_intake_cases where admission_id=a.id and organization_id=a.organization_id;
 p:=coalesce(c.profile,'{}');
 select min(w.received_at) into received from public.ftz_admission_receipts ar join public.warehouse_receipts w on w.id=ar.warehouse_receipt_id and w.organization_id=a.organization_id where ar.admission_id=a.id and w.status::text<>'cancelled';
 received:=coalesce(least(received,nullif(p->>'zone_arrival','')::timestamptz),received,nullif(p->>'zone_arrival','')::timestamptz);
 select coalesce(jsonb_agg(to_jsonb(x) order by x.created_at desc),'[]') into files from (
 select distinct d.id,d.display_name,d.file_name,d.document_type,d.created_at,d.storage_path,d.mime_type
 from public.document_links l join public.documents d on d.id=l.document_id and d.organization_id=l.organization_id
 where l.organization_id=a.organization_id and l.context_type='FTZ_ADMISSION' and l.context_id=a.id and d.is_current and upper(coalesce(d.status,''))='ACTIVE' and split_part(d.storage_path,'/',1)=a.organization_id::text and exists(select 1 from storage.objects so where so.bucket_id='nodara-documents' and so.name=d.storage_path)
 ) x;
 req:=array['214','INVOICE','BILL'];
 if p->>'route' in ('FTZ_TRANSFER','BONDED_TRANSFER') then req:=req||array['HISTORY'];end if;
 if p->>'movement'='OTHER' and p->>'route' in ('PORT','FTZ_TRANSFER','BONDED_TRANSFER') then req:=req||array['OTHER'];end if;
 if p->>'movement'='PTT' then req:=req||array['PTT'];elsif p->>'movement'='INBOND' then req:=req||array['7512'];end if;
 if p->>'require_7501'='true' then req:=req||array['7501'];end if;
 if p->>'require_packing_list'='true' then req:=req||array['PACKING'];end if;
 if p->>'route'='DOMESTIC_EXCEPTION' then req:=array_remove(req,'214');end if;
 foreach r in array req loop
  select exists(select 1 from jsonb_array_elements(files) f where coalesce(p->'docs'->r,'[]') ? (f->>'id')) into assigned;
  if not assigned then missing:=array_append(missing,r);end if;
 end loop;
 has_difference:=exists(select 1 from public.ftz_admission_reconciliation where admission_id=a.id and (variance_quantity<>0 or variance_type in ('SHORT','UNEXPECTED')))
 or exists(select 1 from public.ftz_count_lines where admission_id=a.id and condition<>'OK');
 if p->>'go_basis'='ZONE_DIRECT' then go_at:=received;
 elsif p->>'go_basis'='PTT_CUSTODY' then go_at:=nullif(p->>'custody_at','')::timestamptz;
 elsif p->>'go_basis'='PORT_ARRIVAL' then go_at:=nullif(p->>'port_arrival','')::timestamptz;end if;
 review_due:=received+make_interval(hours=>coalesce((p->>'review_hours')::int,72));
 done:=a.admission_status in ('CLOSED','CANCELLED');
 return jsonb_build_object('managed',c.admission_id is not null,'profile',p,'updated_at',c.updated_at,'received_at',received,'review_due',review_due,
 'go_due_date',case when go_at is not null then (go_at at time zone 'America/New_York')::date+15 end,
 'required',to_jsonb(req),'missing',to_jsonb(missing),'files',files,'has_difference',has_difference,'closed',done,
 'ready',c.admission_id is not null and coalesce(p->>'route','UNKNOWN')<>'UNKNOWN' and coalesce(p->>'movement','UNKNOWN')<>'UNKNOWN' and cardinality(missing)=0 and received is not null and p->>'review_state' in ('MATCHED','REPORTED') and (not has_difference or p->>'review_state'='REPORTED') and (p->>'review_state'<>'REPORTED' or (nullif(p->>'report_reference','') is not null and nullif(p->>'reported_at','') is not null and exists(select 1 from jsonb_array_elements(files) f where coalesce(p->'docs'->'DISCREPANCY','[]') ? (f->>'id')))) and (p->>'route'<>'DOMESTIC_EXCEPTION' or (a.requested_ftz_status='DOMESTIC' and nullif(p->>'exception_basis','') is not null)),
 'admission_authorized',a.authorized_at is not null);
end $$;
revoke all on function public.nodara_ftz_intake_status(uuid) from public,anon;
grant execute on function public.nodara_ftz_intake_status(uuid) to authenticated;

create or replace function public.nodara_ftz_save_intake(p_admission_id uuid,p_profile jsonb,p_version timestamptz default null)
returns jsonb language plpgsql security definer set search_path='' as $$
declare a public.ftz_admissions;c public.ftz_intake_cases;k text;v jsonb;d text;dt timestamptz;p jsonb;result jsonb;
begin
 select * into a from public.ftz_admissions where id=p_admission_id for update;
 if a.id is null or auth.uid() is null or not public.nodara_is_org_member(a.organization_id) or a.admission_status in ('CLOSED','CANCELLED') then raise exception 'Admission unavailable';end if;
 select * into c from public.ftz_intake_cases where admission_id=a.id for update;
 if c.updated_at is distinct from p_version then raise exception 'Intake was changed. Reopen and review the latest case.';end if;
 if jsonb_typeof(p_profile) is distinct from 'object' or octet_length(p_profile::text)>64000 then raise exception 'Invalid intake data';end if;
 p:=p_profile;
 if coalesce(p->>'route','') not in ('UNKNOWN','PORT','FTZ_TRANSFER','BONDED_TRANSFER','DOMESTIC_EXCEPTION','OTHER') or coalesce(p->>'movement','') not in ('UNKNOWN','PTT','INBOND','OTHER') or coalesce(p->>'go_basis','') not in ('NONE','ZONE_DIRECT','PTT_CUSTODY','PORT_ARRIVAL') or coalesce(p->>'review_state','') not in ('PENDING','MATCHED','REPORTED') then raise exception 'Choose valid intake options';end if;
 if p->>'route' in ('PORT','FTZ_TRANSFER','BONDED_TRANSFER') and p->>'movement'='OTHER' and nullif(btrim(p->>'exception_basis'),'') is null then raise exception 'Explain the alternative movement and attach supporting evidence';end if;
 if coalesce((p->>'review_hours')::int,72) not between 1 and 720 then raise exception 'Review target must be 1 to 720 hours';end if;
 foreach k in array array['zone_arrival','custody_at','port_arrival','reported_at','go_resolved_at'] loop
  dt:=nullif(p->>k,'')::timestamptz;if dt>now()+interval '5 minutes' then raise exception '% must not be a future event',k;end if;
 end loop;
 if p->>'review_state'='REPORTED' and (nullif(btrim(p->>'report_reference'),'') is null or nullif(p->>'reported_at','') is null) then raise exception 'Record actual report reference and submitted date';end if;
 if nullif(p->>'go_resolved_at','') is not null and nullif(btrim(p->>'go_resolution_reference'),'') is null then raise exception 'Enter the evidence reference for resolution of the general-order clock';end if;
 if jsonb_typeof(coalesce(p->'docs','{}'))<>'object' then raise exception 'Invalid document assignments';end if;
 for k,v in select * from jsonb_each(coalesce(p->'docs','{}')) loop
  if k not in ('214','INVOICE','BILL','HISTORY','PTT','7512','7501','PACKING','DISCREPANCY','OTHER') or jsonb_typeof(v)<>'array' or jsonb_array_length(v)>100 then raise exception 'Invalid document type';end if;
  for d in select jsonb_array_elements_text(v) loop
   if not exists(select 1 from public.document_links l join public.documents doc on doc.id=l.document_id and doc.organization_id=l.organization_id where l.organization_id=a.organization_id and l.context_type='FTZ_ADMISSION' and l.context_id=a.id and doc.id=d::uuid and doc.is_current and upper(doc.status)='ACTIVE' and split_part(doc.storage_path,'/',1)=a.organization_id::text and exists(select 1 from storage.objects so where so.bucket_id='nodara-documents' and so.name=doc.storage_path)) then raise exception 'Assigned file is no longer available in this admission. Refresh the document checklist.';end if;
  end loop;
 end loop;
 insert into public.ftz_intake_cases(admission_id,organization_id,profile,updated_by) values(a.id,a.organization_id,p,auth.uid())
 on conflict(admission_id) do update set profile=excluded.profile,updated_by=auth.uid(),updated_at=clock_timestamp();
 -- Keep previous and new assertions in the regulatory timeline; never change original receiving quantities.
 perform public.nodara_ftz_record_event(a.id,'INTAKE_REVIEW','Intake evidence updated',(p->>'route')||' · '||(p->>'review_state'),'ADMISSION',a.id,jsonb_build_object('previous',c.profile,'current',p));
 result:=public.nodara_ftz_intake_status(a.id);
 return result;
end $$;
revoke all on function public.nodara_ftz_save_intake(uuid,jsonb,timestamptz) from public,anon;
grant execute on function public.nodara_ftz_save_intake(uuid,jsonb,timestamptz) to authenticated;

-- This gate applies only after the admission is enrolled in managed intake.
-- Legacy records retain their prior posting workflow; physical receiving never uses this gate.
create or replace function public.nodara_ftz_intake_post_guard()
returns trigger language plpgsql security invoker set search_path='' as $$
declare s jsonb;aid uuid;
begin
 for aid in select distinct n.admission_id from intake_new_rows n join public.ftz_intake_cases c on c.admission_id=n.admission_id where n.event_type='ADMISSION_POST' loop
  s:=public.nodara_ftz_intake_status(aid);
  if coalesce((s->>'ready')::boolean,false) is not true then raise exception 'Managed intake is incomplete. Review required documents, actual receiving and discrepancy evidence before posting.';end if;
 end loop;
 return null;
end $$;
revoke all on function public.nodara_ftz_intake_post_guard() from public,anon,authenticated;
create trigger ftz_intake_document_gate after insert on public.ftz_inventory_ledger referencing new table as intake_new_rows for each statement execute function public.nodara_ftz_intake_post_guard();

-- Paged in-app watchlist; unconfigured cases are visible too, never silently omitted.
create or replace function public.nodara_ftz_intake_queue(p_organization_id uuid,p_offset int default 0,p_limit int default 50)
returns jsonb language plpgsql stable security invoker set search_path='' as $$
declare v jsonb;total int;
begin
 if not public.nodara_is_org_member(p_organization_id) then raise exception 'Workspace access denied';end if;
 select count(*) into total from public.ftz_admissions where organization_id=p_organization_id and admission_status not in ('CLOSED','CANCELLED');
 with pg as (
 select a.id,a.admission_number,a.admission_status,a.created_at from public.ftz_admissions a
 where a.organization_id=p_organization_id and a.admission_status not in ('CLOSED','CANCELLED')
 order by a.created_at,a.id offset greatest(coalesce(p_offset,0),0) limit least(greatest(coalesce(p_limit,50),1),100)
 )
 select coalesce(jsonb_agg(to_jsonb(pg)||jsonb_build_object('intake',public.nodara_ftz_intake_status(pg.id)-'files') order by pg.created_at,pg.id),'[]') into v from pg;
 return jsonb_build_object('total',total,'rows',v);
end $$;
revoke all on function public.nodara_ftz_intake_queue(uuid,int,int) from public,anon;
grant execute on function public.nodara_ftz_intake_queue(uuid,int,int) to authenticated;
