-- Complete observed suggestions when better evidence is entered without overwriting curated records.
create or replace function public.nodara_ftz_learn_reference() returns trigger language plpgsql set search_path='' as $$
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
 where length(btrim(v.code)) between 1 and 200 and (v.kind<>'FTZ_COUNTRY' or btrim(v.code) ~ '^[A-Z]{2}$') and length(coalesce(v.label,''))<=500 and length(v.metadata::text)<4000
 on conflict(organization_id,option_group,code) do update
 set label=case when public.organization_reference_options.label=public.organization_reference_options.code then excluded.label else public.organization_reference_options.label end,
 metadata=case when coalesce(public.organization_reference_options.metadata->>'address','')='' and coalesce(excluded.metadata->>'address','')<>'' then public.organization_reference_options.metadata||jsonb_build_object('address',excluded.metadata->>'address') else public.organization_reference_options.metadata end,
 updated_at=now()
 where public.organization_reference_options.metadata->>'source'='FTZ_OBSERVED'
 and ((public.organization_reference_options.label=public.organization_reference_options.code and excluded.label<>excluded.code)
 or (coalesce(public.organization_reference_options.metadata->>'address','')='' and coalesce(excluded.metadata->>'address','')<>''));
 return new;
end $$;
revoke all on function public.nodara_ftz_learn_reference() from public,anon,authenticated;

-- Only use actual tally-in numbers or explicitly labeled tally-in references.
create or replace function public.nodara_ftz_snapshot_operation_line() returns trigger language plpgsql set search_path='' as $$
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
 new.snapshot:=snap||jsonb_build_object('tally_in_reference',coalesce(nullif(tally_ref,''),nullif(snap->'details'->>'tally_in_reference',''),''));
 return new;
end $$;
revoke all on function public.nodara_ftz_snapshot_operation_line() from public,anon,authenticated;
