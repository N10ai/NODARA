begin;
do $qa$
declare o uuid;u uuid;cust uuid;j uuid:=gen_random_uuid();w uuid:=gen_random_uuid();ad uuid;rid uuid:=gen_random_uuid();r2 uuid:=gen_random_uuid();workid uuid:=gen_random_uuid();svc uuid:=gen_random_uuid();k text:='QA-OPS-'||substr(gen_random_uuid()::text,1,8);p jsonb;res jsonb;report jsonb;blocked boolean;expected jsonb;actual jsonb;doc uuid:=gen_random_uuid();dpath text;tid uuid;
begin
 select m.organization_id,m.user_id,e.id into o,u,cust from public.organization_members m join public.entities e on e.organization_id=m.organization_id order by m.created_at limit 1;
 perform set_config('request.jwt.claim.sub',u::text,true);execute 'set local role authenticated';
 insert into public.jobs(id,organization_id,job_number,customer_id) values(j,o,k,cust);
 insert into public.warehouse_receipts(id,organization_id,job_id,receipt_number) values(w,o,j,k);
 dpath:=o::text||'/canonical/'||doc::text||'.pdf';execute 'reset role';insert into storage.objects(bucket_id,name,metadata) values('nodara-documents',dpath,'{"mimetype":"application/pdf","size":1}');execute 'set local role authenticated';
 insert into public.documents(id,organization_id,warehouse_receipt_id,document_type,storage_path,file_name,category,status,is_current) values(doc,o,w,'DOCUMENT',dpath,'qa.pdf','GENERAL','ACTIVE',true);
 expected:=jsonb_build_array(jsonb_build_object('id','1','sku','QA-001','description','Widget','po','PO01','pallet','PLT-001','quantity',10,'uom','EA'),jsonb_build_object('id','2','sku','QA-002','description','Other','po','PO01','quantity',5,'uom','EA'));
 actual:=jsonb_build_array(jsonb_build_object('id','1','sku','QA-001','description','Widget','po','PO01','pallet','PLT-001','quantity',8,'uom','EA','condition','DAMAGE','note','QA damage'),jsonb_build_object('id','2','sku','QA-002','description','Other','po','PO01','quantity',0,'uom','EA'),jsonb_build_object('id','3','sku','QA-003','description','Extra','po','PO01','quantity',3,'uom','EA'));
 p:=jsonb_build_object('expected',expected,'actual',actual,'groups',jsonb_build_array('sku','po'),'mode','MANUAL','coverage_confirmed',true,'sources',jsonb_build_array(doc),'evidence','[]'::jsonb);
 res:=public.nodara_ops_save_report('WR',w,rid,null,'VERIFICATION','QA verification',p,false,false);
 if res->>'status'<>'DRAFT' or exists(select 1 from public.cargo_units where job_id=j) then raise exception 'Draft created cargo';end if;
 blocked:=false;begin perform public.nodara_ops_save_report('WR',w,rid,null,'VERIFICATION','QA verification',p,true,true);exception when others then blocked:=true;end;if not blocked then raise exception 'Stale report write accepted';end if;
 res:=public.nodara_ops_save_report('WR',w,rid,1,'VERIFICATION','QA verification',p,true,true);
 if res->>'status'<>'CONFIRMED' or (res#>>'{payload,stock_import,count}')::int<>3 or (res#>>'{payload,comparison,0,variance}')::numeric<>-2 then raise exception 'Count report failed %',res;end if;
 if (select sum(quantity) from public.cargo_units where job_id=j and metadata->>'inventory_control_level'='INVENTORY')<>11 then raise exception 'Wrong actual stock';end if;
 res:=public.nodara_ops_save_report('WR',w,rid,1,'VERIFICATION','QA verification',p,true,true);if res->>'retried'<>'true' then raise exception 'Retry not returned';end if;
 blocked:=false;begin perform public.nodara_ops_save_report('WR',w,r2,null,'VERIFICATION','QA duplicate',p,true,true);exception when others then blocked:=true;end;if not blocked then raise exception 'Non-empty receipt accepted duplicate cargo';end if;
 res:=public.nodara_ops_wr_snapshot(w);if jsonb_array_length(res->'rows')<>2 or not exists(select 1 from jsonb_array_elements(res->'rows') x where x->>'pallet'='PLT-001' and x->>'po'='PO01') then raise exception 'Wrong physical snapshot %',res;end if;
 res:=public.nodara_ops_compare('[{"sku":"A","po":"","uom":"EA","quantity":1}]','[{"sku":"A","po":"","uom":"EA","quantity":1}]',array['sku','po']);
 if jsonb_array_length(res)<>2 or exists(select 1 from jsonb_array_elements(res) x where x->>'status'<>'UNMAPPED') then raise exception 'Missing reference falsely matched';end if;
 insert into public.service_catalog(id,organization_id,code,name,domain,default_unit) values(svc,o,k,'QA wrapping','WAREHOUSE','EA');
 p:=jsonb_build_object('service_id',svc,'quantity',2,'unit','EA','disposition','PENDING','currency','USD','cargo_ref','PLT-001','materials','Stretch wrap','evidence',jsonb_build_array(doc));
 res:=public.nodara_ops_log_service('WR',w,workid,p);if res->>'status'<>'PRICING_REQUIRED' or (res->>'completed_quantity')::numeric<>2 or res->>'charge_id' is not null then raise exception 'Work log failed %',res;end if;
 res:=public.nodara_ops_log_service('WR',w,workid,p);if res->>'retried'<>'true' then raise exception 'Work log retry failed';end if;
 res:=public.nodara_ops_price_work('WR',w,workid,svc,null,'USD','INCLUDED');if res->>'status'<>'COMPLETED' or res->>'charge_id' is not null then raise exception 'Included service not completed';end if;
 res:=public.nodara_ops_save_report('WR',w,gen_random_uuid(),null,'SERVICE_SUMMARY','QA service summary',jsonb_build_object('evidence','[]'::jsonb,'sources','[]'::jsonb),true,false);
 if jsonb_array_length(res#>'{payload,services}')<>1 then raise exception 'Service summary missing performed work';end if;
 if not exists(select 1 from public.transactions where organization_id=o and transaction_type='WAREHOUSE_RECEIPT' and domain_record_id=w) then insert into public.transactions(organization_id,transaction_type,domain_record_id) values(o,'WAREHOUSE_RECEIPT',w);end if;
 workid:=gen_random_uuid();res:=public.nodara_ops_log_service('WR',w,workid,p||jsonb_build_object('disposition','BILLABLE','rate',25));
 if res->>'status'<>'APPROVED' or res->>'charge_id' is not null then raise exception 'Charge appeared before pricing approval';end if;
 res:=public.nodara_ops_price_work('WR',w,workid,svc,25,'USD','BILLABLE');
 if res->>'status'<>'COMPLETED' or res->>'charge_id' is null then raise exception 'Explicit charge capture failed';end if;
 if (public.nodara_ops_price_work('WR',w,workid,svc,25,'USD','BILLABLE')->>'charge_id') is distinct from res->>'charge_id' then raise exception 'Duplicate charge created';end if;
 tid:=public.nodara_ops_save_template(o,'VERIFICATION',k,jsonb_build_object('title','QA','groups',jsonb_build_array('sku','po'),'expected',expected));
 if exists(select 1 from public.operation_report_templates where id=tid and config?'expected') then raise exception 'Template retained transaction data';end if;
 perform set_config('request.jwt.claim.sub',gen_random_uuid()::text,true);
 if exists(select 1 from public.operation_reports where id=rid) then raise exception 'Cross-tenant report visible';end if;
 blocked:=false;begin perform public.nodara_ops_wr_snapshot(w);exception when others then blocked:=true;end;if not blocked then raise exception 'Cross-tenant snapshot accepted';end if;
 execute 'reset role';
end $qa$;
select 'PASS: draft/confirmed count, actual-only stock, concurrency/retry, pallet projection, missing-reference isolation, pricing-pending work, service summary, explicit billable charge capture/retry, templates, tenant access' result;
rollback;


