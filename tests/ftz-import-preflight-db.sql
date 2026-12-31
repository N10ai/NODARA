begin;
select set_config('request.jwt.claim.sub',user_id::text,true),set_config('nodara.test_org',organization_id::text,true) from public.organization_members limit 1;
set local role authenticated;
do $$
declare o uuid:=current_setting('nodara.test_org')::uuid; a text:='QA-PREVIEW-'||gen_random_uuid(); day date:=(now() at time zone 'America/New_York')::date; r jsonb; result jsonb; profile uuid;
begin
 r:=jsonb_build_object('admission_number',a,'source_line','001','admission_date',day,'zone_status','PF','part_number','00001','description','QA','quantity','10','uom','EA','details',jsonb_build_object('currency','USD','unit_value','1.25'));
 result:=public.nodara_ftz_book_import_preview(o,jsonb_build_array(r));
 if result->>'new'<>'1' or exists(select 1 from public.ftz_book_lines where organization_id=o and admission_number=a) then raise exception 'Preflight wrote a line or returned wrong count';end if;
 perform public.nodara_ftz_book_import(o,jsonb_build_array(r),'rollback-only');
 result:=public.nodara_ftz_book_import_preview(o,jsonb_build_array(r,r||'{"source_line":"002"}'::jsonb));
 if result->>'identical'<>'1' or result->>'new'<>'1' then raise exception 'Identical/new result incorrect: %',result;end if;
 result:=public.nodara_ftz_book_import_preview(o,jsonb_build_array(r||'{"quantity":"11","details":{}}'::jsonb));
 if result->>'conflicts'<>'1' or not(result->'rows'->0->'differences' ? 'quantity') or not(result->'rows'->0->'differences' ? 'details') then raise exception 'Conflict result incorrect: %',result;end if;
 result:=public.nodara_ftz_book_import_preview(o,jsonb_build_array(r,r));
 if result->>'invalid'<>'2' then raise exception 'Duplicate batch identity not detected';end if;
 result:=public.nodara_ftz_book_import_preview(o,jsonb_build_array(r||jsonb_build_object('source_line','003','admission_date',day+1)));
 if result->>'invalid'<>'1' then raise exception 'Future date not detected';end if;
 begin perform public.nodara_ftz_book_import_preview(gen_random_uuid(),jsonb_build_array(r));raise exception 'Cross-tenant read accepted';exception when raise_exception then if sqlerrm<>'Workspace access denied' then raise;end if;end;
 insert into public.organization_reference_options(organization_id,option_group,code,label,active,sort_order,metadata) values(o,'FTZ_IMPORT_MAPPING',gen_random_uuid()::text,'QA mapping',true,100,'{"source":"USER_SAVED","mapping_profile":{"version":1,"columns":[]}}') returning id into profile;
 if not exists(select 1 from public.organization_reference_options where id=profile and organization_id=o) then raise exception 'Mapping persistence failed';end if;
end $$;
rollback;
select 'PASS: read-only preview, new/identical/conflict, duplicate/future validation, tenant boundary, saved mapping; rolled back' result;
