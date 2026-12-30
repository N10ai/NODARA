-- Reuse organization_reference_options (existing tenant-scoped catalog).
-- Values observed on an admission become suggestions, never overwrite curated master data.
create function public.nodara_ftz_learn_reference() returns trigger language plpgsql set search_path='' as $$
begin
 insert into public.organization_reference_options(organization_id,option_group,code,label,metadata)
 select new.organization_id,v.kind,btrim(v.code),coalesce(nullif(btrim(v.label),''),btrim(v.code)),jsonb_strip_nulls(v.metadata||jsonb_build_object('source','FTZ_OBSERVED'))
 from (values
 ('FTZ_MANUFACTURER',upper(new.details->>'manufacturer_id'),new.details->>'manufacturer_name',jsonb_build_object('address',nullif(new.details->>'manufacturer_address',''))),
 ('FTZ_HTS',new.details->>'hts',new.details->>'hts_description','{}'::jsonb),
 ('FTZ_COUNTRY',upper(new.details->>'origin'),null::text,'{}'::jsonb),
 ('FTZ_UOM',upper(new.uom),null::text,'{}'::jsonb),
 ('FTZ_CURRENCY',upper(new.details->>'currency'),null::text,'{}'::jsonb),
 ('FTZ_PACKAGE',upper(new.details->>'package_type'),null::text,'{}'::jsonb),
 ('FTZ_SITE',new.zone_site,null::text,'{}'::jsonb),
 ('FTZ_PARTY',new.customer,new.customer,'{}'::jsonb)
 ) v(kind,code,label,metadata)
 where length(btrim(v.code)) between 1 and 200 and length(coalesce(v.label,''))<=500 and length(v.metadata::text)<4000
 on conflict(organization_id,option_group,code) do nothing;
 return new;
end $$;
revoke all on function public.nodara_ftz_learn_reference() from public,anon,authenticated;
create trigger trg_ftz_learn_reference after insert or update of details,uom,customer,zone_site on public.ftz_book_lines for each row execute function public.nodara_ftz_learn_reference();

-- Backfill reusable suggestions for existing active admissions, leaving the source rows unchanged.
insert into public.organization_reference_options(organization_id,option_group,code,label,metadata)
select distinct on(l.organization_id,v.kind,btrim(v.code)) l.organization_id,v.kind,btrim(v.code),coalesce(nullif(btrim(v.label),''),btrim(v.code)),jsonb_strip_nulls(v.metadata||jsonb_build_object('source','FTZ_OBSERVED'))
from public.ftz_book_lines l cross join lateral (values
 ('FTZ_MANUFACTURER',upper(l.details->>'manufacturer_id'),l.details->>'manufacturer_name',jsonb_build_object('address',nullif(l.details->>'manufacturer_address',''))),
 ('FTZ_HTS',l.details->>'hts',l.details->>'hts_description','{}'::jsonb),
 ('FTZ_COUNTRY',upper(l.details->>'origin'),null::text,'{}'::jsonb),
 ('FTZ_UOM',upper(l.uom),null::text,'{}'::jsonb),
 ('FTZ_CURRENCY',upper(l.details->>'currency'),null::text,'{}'::jsonb),
 ('FTZ_PACKAGE',upper(l.details->>'package_type'),null::text,'{}'::jsonb),
 ('FTZ_SITE',l.zone_site,null::text,'{}'::jsonb),
 ('FTZ_PARTY',l.customer,l.customer,'{}'::jsonb)
) v(kind,code,label,metadata)
where l.archived_at is null and length(btrim(v.code)) between 1 and 200 and length(coalesce(v.label,''))<=500 and length(v.metadata::text)<4000
order by l.organization_id,v.kind,btrim(v.code),(v.label is not null) desc,l.created_at desc,l.id
on conflict(organization_id,option_group,code) do nothing;

-- Snapshot complete merchandise data at posting; tally-out takes its original withdrawal snapshot.
-- Legacy withdrawal rows are explicitly flagged when current admission metadata must be used.
create function public.nodara_ftz_snapshot_operation_line() returns trigger language plpgsql set search_path='' as $$
declare l public.ftz_book_lines%rowtype; o public.ftz_book_operations%rowtype; prev jsonb; tally_ref text; snap jsonb;
begin
 select * into strict l from public.ftz_book_lines where organization_id=new.organization_id and id=new.line_id;
 select * into strict o from public.ftz_book_operations where organization_id=new.organization_id and id=new.operation_id;
 snap:=new.snapshot||jsonb_build_object('snapshot_version',2,'snapshot_source','ADMISSION_AT_POST','admission_date',l.admission_date,'admitted_quantity',l.quantity,'zone_site',l.zone_site,'details',l.details);
 if o.operation_type='TALLY_OUT' then
  select x.snapshot into prev from public.ftz_book_operation_lines x where x.organization_id=new.organization_id and x.operation_id=o.related_withdrawal_id and x.line_id=new.line_id;
  if prev->>'snapshot_version'='2' then snap:=prev||jsonb_build_object('snapshot_source','WITHDRAWAL_SNAPSHOT');
  else snap:=snap||coalesce(prev,'{}'::jsonb)||jsonb_build_object('snapshot_source','LEGACY_WITHDRAWAL_CURRENT_DETAILS');end if;
 end if;
 select t.operation_number into tally_ref from public.ftz_book_operations t
 join public.ftz_book_operation_lines x on x.organization_id=t.organization_id and x.operation_id=t.id
 where t.organization_id=new.organization_id and t.operation_type='TALLY_IN' and x.line_id=new.line_id and t.operation_date<=o.operation_date
 and t.id<>o.id order by t.operation_date desc,t.created_at desc,t.id desc limit 1;
 if o.operation_type='TALLY_IN' then tally_ref:=o.operation_number;end if;
 new.snapshot:=snap||jsonb_build_object('tally_in_reference',coalesce(nullif(tally_ref,''),nullif(snap->'details'->>'tally_in_reference',''),nullif(snap->'details'->>'history_ref',''),''));
 return new;
end $$;
revoke all on function public.nodara_ftz_snapshot_operation_line() from public,anon,authenticated;
create trigger trg_ftz_snapshot_operation_line before insert on public.ftz_book_operation_lines for each row execute function public.nodara_ftz_snapshot_operation_line();

-- Append-only report versions. These are presentation records, never ledger events or customs filings.
create table public.ftz_book_report_versions (
 id uuid primary key default gen_random_uuid(),
 organization_id uuid not null,
 operation_id uuid not null,
 report_kind text not null check(report_kind in ('TRANSFER','DISCREPANCY','INBOND_WORKSHEET')),
 header jsonb not null check(jsonb_typeof(header)='object' and octet_length(header::text)<=32000),
 report_lines jsonb not null check(jsonb_typeof(report_lines)='array' and jsonb_array_length(report_lines) between 1 and 1000 and octet_length(report_lines::text)<=4000000),
 created_at timestamptz not null default now(),
 created_by uuid not null default auth.uid(),
 foreign key(organization_id,operation_id) references public.ftz_book_operations(organization_id,id)
);
create index ftz_book_report_versions_operation_idx on public.ftz_book_report_versions(organization_id,operation_id,report_kind,created_at desc,id);
alter table public.ftz_book_report_versions enable row level security;
revoke all on public.ftz_book_report_versions from public,anon,authenticated;
grant select on public.ftz_book_report_versions to authenticated;
grant insert(organization_id,operation_id,report_kind,header,report_lines) on public.ftz_book_report_versions to authenticated;
create policy ftz_book_report_read on public.ftz_book_report_versions for select to authenticated using(public.nodara_is_org_member(organization_id));
create policy ftz_book_report_add on public.ftz_book_report_versions for insert to authenticated with check(
 public.nodara_is_org_member(organization_id) and created_by=(select auth.uid()) and exists(
 select 1 from public.ftz_book_operations o where o.organization_id=ftz_book_report_versions.organization_id and o.id=operation_id and (
 (report_kind='TRANSFER' and o.operation_type in ('WITHDRAWAL','TALLY_OUT')) or
 (report_kind='DISCREPANCY' and o.operation_type in ('TALLY_IN','TALLY_OUT')) or
 (report_kind='INBOND_WORKSHEET' and o.operation_type in ('WITHDRAWAL','TALLY_OUT'))
 )));
