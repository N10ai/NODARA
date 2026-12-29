begin;
do $qa$
declare o uuid;u uuid;id uuid;r jsonb;ver timestamptz;k text:='QA-INTAKE-'||substr(gen_random_uuid()::text,1,8);rows jsonb;req uuid:=gen_random_uuid();blocked boolean;
begin
 select organization_id,user_id into o,u from public.organization_members limit 1;
 perform set_config('request.jwt.claim.sub',u::text,true);execute 'set local role authenticated';
 id:=public.nodara_ftz_create_intake_admission(o,k,'QA bill',null);
 r:=public.nodara_ftz_intake_status(id);if (r->>'managed')::boolean is not true or (r->>'ready')::boolean is true then raise exception 'New admission not managed';end if;
 rows:=jsonb_build_array(jsonb_build_object('admission_number',k||'-CSV','zone_status','PF','part_number','QA','description','QA','quantity',1,'uom','EA','details','{}'::jsonb));
 r:=public.nodara_ftz_import_managed_admissions(o,rows,req);id:=(r#>>'{admissions,0,id}')::uuid;
 r:=public.nodara_ftz_intake_status(id);ver:=(r->>'updated_at')::timestamptz;if (r->>'managed')::boolean is not true then raise exception 'Import not managed';end if;
 r:=public.nodara_ftz_import_managed_admissions(o,rows,req);
 if (public.nodara_ftz_intake_status(id)->>'updated_at')::timestamptz<>ver then raise exception 'Retry rewrote intake';end if;
 perform set_config('request.jwt.claim.sub',gen_random_uuid()::text,true);
 blocked:=false;begin perform public.nodara_ftz_enroll_intakes(o,array[id]);exception when others then blocked:=true;end;if not blocked then raise exception 'Cross-tenant enrollment';end if;
 execute 'reset role';
end $qa$;
select 'PASS atomic managed create, register import and retry/tenant isolation' result;
rollback;
