-- Rollback-only test. Run as a database operator against a workspace with at least one member.
begin;
select set_config('request.jwt.claim.sub',user_id::text,true),set_config('nodara.test_org',organization_id::text,true) from public.organization_members limit 1;
set local role authenticated;
do $$
declare o uuid:=current_setting('nodara.test_org')::uuid; a text:='QA-REF-'||gen_random_uuid(); m text:=upper('QA-MID-'||gen_random_uuid()); ht text:='QA-HTS-'||gen_random_uuid(); l uuid; tin uuid; wd uuid; tout uuid; snap jsonb; rid uuid;
begin
 perform public.nodara_ftz_book_import(o,jsonb_build_array(jsonb_build_object('admission_number',a,'source_line','001','admission_date','2026-12-29','customer','QA','zone_status','PF','part_number','QA-PART','description','QA','quantity',100,'uom','EA','details',jsonb_build_object('hts',ht,'hts_description','Verified tariff','manufacturer_id',m,'manufacturer_name','Verified mfg','origin','CN','unit_weight','0.5','weight_uom','KG','weight_type','GROSS','unit_value','2.50','currency','USD'))),'rollback-only');
 select id into l from public.ftz_book_lines where organization_id=o and admission_number=a;
 if not exists(select 1 from public.organization_reference_options where organization_id=o and option_group='FTZ_MANUFACTURER' and code=m and label='Verified mfg') then raise exception 'Manufacturer learning failed';end if;
 update public.organization_reference_options set label='Curated manufacturer' where organization_id=o and option_group='FTZ_MANUFACTURER' and code=m;
 tin:=public.nodara_ftz_book_post_operation(o,'TALLY_IN',a||'-IN','2026-12-29','','','',jsonb_build_array(jsonb_build_object('line_id',l,'quantity',100)),null);
 wd:=public.nodara_ftz_book_post_operation(o,'WITHDRAWAL',a||'-WD','2026-12-30','7512','','',jsonb_build_array(jsonb_build_object('line_id',l,'quantity',25)),null);
 update public.ftz_book_lines set details=details||jsonb_build_object('manufacturer_name','Later change','hts','CHANGED','unit_value','9.00') where organization_id=o and id=l;
 if (select label from public.organization_reference_options where organization_id=o and option_group='FTZ_MANUFACTURER' and code=m)<>'Curated manufacturer' then raise exception 'Curated reference was overwritten';end if;
 tout:=public.nodara_ftz_book_post_operation(o,'TALLY_OUT',a||'-OUT','2026-12-30','','','',jsonb_build_array(jsonb_build_object('line_id',l,'quantity',24)),wd);
 select snapshot into snap from public.ftz_book_operation_lines where organization_id=o and operation_id=tout;
 if snap->>'snapshot_source'<>'WITHDRAWAL_SNAPSHOT' or snap->'details'->>'hts'<>ht or snap->'details'->>'unit_value'<>'2.50' or snap->>'tally_in_reference'<>a||'-IN' then raise exception 'Snapshot did not preserve withdrawal facts';end if;
 insert into public.ftz_book_report_versions(organization_id,operation_id,report_kind,header,report_lines) values(o,tout,'TRANSFER','{"test":true}',jsonb_build_array(snap)) returning id into rid;
 if not exists(select 1 from public.ftz_book_report_versions where id=rid and organization_id=o) then raise exception 'Version not saved';end if;
end $$;
rollback;
select 'PASS: learned manufacturer/HTS; curated data preserved; tally-in reference and historical withdrawal snapshot retained; report version persisted; rolled back' as result;