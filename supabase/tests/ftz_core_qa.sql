begin;
do $qa$
declare o uuid;a uuid;cust uuid;loc uuid:=gen_random_uuid();prod uuid:=gen_random_uuid();j1 uuid:=gen_random_uuid();j2 uuid:=gen_random_uuid();w1 uuid:=gen_random_uuid();w2 uuid:=gen_random_uuid();p1 uuid:=gen_random_uuid();p2 uuid:=gen_random_uuid();c1 uuid:=gen_random_uuid();c2 uuid:=gen_random_uuid();ad uuid;request uuid:=gen_random_uuid();k text:='QA-FTZ-'||substr(gen_random_uuid()::text,1,8);r jsonb;rows jsonb;blocked boolean;one_short uuid;cr uuid;
begin
 select m.organization_id,m.user_id,e.id into o,a,cust from public.organization_members m join public.entities e on e.organization_id=m.organization_id order by m.created_at limit 1;
 perform set_config('request.jwt.claim.sub',a::text,true);execute 'set local role authenticated';
 insert into public.warehouse_locations(id,organization_id,code,type,active,picking_enabled,ftz) values(loc,o,k,'BIN',true,true,true);
 insert into public.inventory_items(id,organization_id,owner_entity_id,part_number,base_uom) values(prod,o,cust,k,'EA');
 insert into public.jobs(id,organization_id,job_number,customer_id) values(j1,o,k||'-1',cust),(j2,o,k||'-2',cust);
 insert into public.warehouse_receipts(id,organization_id,job_id,receipt_number,received_at) values(w1,o,j1,k||'-1',now()-interval '5 days'),(w2,o,j2,k||'-2',now()-interval '2 days');
 insert into public.warehouse_receipt_parties(organization_id,warehouse_receipt_id,role,display_name) values(o,w1,'shipper','QA'),(o,w1,'consignee','QA'),(o,w2,'shipper','QA'),(o,w2,'consignee','QA');
 insert into public.cargo_units(id,organization_id,job_id,description,package_type,quantity,uom,status,processing_status,warehouse_location_id,metadata) values 
 (p1,o,j1,'QA packaging','PALLET',1,'PLT','received','processed',loc,'{"inventory_control_level":"PACKAGING","editor_draft":false}'),
 (p2,o,j2,'QA packaging','PALLET',1,'PLT','received','processed',loc,'{"inventory_control_level":"PACKAGING","editor_draft":false}');
 insert into public.cargo_units(id,organization_id,job_id,parent_id,inventory_item_id,description,part_number,lot_number,package_type,quantity,uom,status,processing_status,metadata) values
 (c1,o,j1,p1,prod,'QA part',k,'L01','PIECE',20,'EA','received','processed','{"inventory_control_level":"INVENTORY","editor_draft":false}'),
 (c2,o,j2,p2,prod,'QA part',k,'L01','PIECE',50,'EA','received','processed','{"inventory_control_level":"INVENTORY","editor_draft":false}');
 ad:=public.nodara_create_ftz_admission(o,k,'QA source','NPF');
 rows:=jsonb_build_array(jsonb_build_object('part_number',k,'description','QA part','quantity',30,'uom','EA','details',jsonb_build_object('lot_number','L01','hts','00123456','origin','JP','unit_value','2.5','currency','USD','inbond','QA INBOND-1','custom',jsonb_build_object('customer reference','QA'))),jsonb_build_object('part_number',k,'description','QA part','quantity',40,'uom','EA','details',jsonb_build_object('lot_number','L01','hts','00123456','origin','JP','unit_value','2.5','currency','USD','inbond','QA INBOND-2')),jsonb_build_object('part_number',k||'-SHORT','description','QA Short','quantity',5,'uom','EA','details',jsonb_build_object('unit_value','1','currency','USD')));
 r:=public.nodara_ftz_import_expected(ad,rows,request); if (r->>'count')::int<>3 then raise exception 'Import count incorrect';end if;
 r:=public.nodara_ftz_import_expected(ad,rows,request);if (r->>'existing')::boolean is distinct from true then raise exception 'Import retry failed';end if;
 perform public.nodara_link_ftz_receipt(ad,w1);perform public.nodara_link_ftz_receipt(ad,w2);
 blocked:=false;begin perform public.nodara_ftz_reconcile_admission(ad);exception when others then blocked:=true;end;if not blocked then raise exception 'Draft receipts reconciled';end if;
 perform public.nodara_complete_receiving(w1,null);perform public.nodara_complete_receiving(w2,null);
 r:=public.nodara_ftz_reconcile_admission(ad);
 if (r->>'open_variances')::int<>1 or (r->>'received_lines')::int<>2 then raise exception 'Tally result wrong %',r;end if;
 if (select sum(received_quantity) from public.ftz_admission_reconciliation where admission_id=ad) is distinct from 70::numeric then raise exception 'Physical quantity duplicated';end if;
 if (select sum(expected_quantity) from public.ftz_admission_reconciliation where admission_id=ad) is distinct from 75::numeric then raise exception 'Expected quantity wrong';end if;
 select id into one_short from public.ftz_admission_reconciliation where admission_id=ad and variance_type='SHORT';
 perform public.nodara_resolve_ftz_variance(one_short,'QA discrepancy report reference and explanation');
 if (select resolution_status from public.ftz_admission_reconciliation where id=one_short)<>'EXPLAINED' then raise exception 'Variance did not resolve';end if;
 blocked:=false;begin perform public.nodara_ftz_post_verified_admission(ad,now());exception when others then blocked:=true;end;if not blocked then raise exception 'Unverified admission posted';end if;
 perform public.nodara_ftz_record_authorization(ad,cust,'NPF','QA SITE','CBP_214',k||'-AUTH',now()-interval '6 days',k||'-IDENTITY','QA');
 if public.nodara_ftz_post_verified_admission(ad,now()-interval '1 day')<>2 then raise exception 'Wrong posting count';end if;
 if public.nodara_ftz_post_verified_admission(ad,now())<>2 then raise exception 'Posting retry failed';end if;
 if (select sum(quantity_delta) from public.ftz_inventory_ledger where admission_id=ad) is distinct from 70::numeric then raise exception 'Ledger quantity wrong';end if;
 if (select regulatory_state from public.nodara_inventory_positions(o,cust,prod,null,c1)) is distinct from 'FTZ_POSTED' then raise exception 'Stock read model not linked';end if;
 blocked:=false;begin perform public.nodara_ftz_reconcile_admission(ad);exception when others then blocked:=true;end;if not blocked then raise exception 'Posted recon editable';end if;
 blocked:=false;begin perform public.nodara_ftz_import_expected(ad,rows,gen_random_uuid());exception when others then blocked:=true;end;if not blocked then raise exception 'Posted admission editable';end if;
 r:=public.create_cargo_release_with_lines(cust,k||'-RELEASE',null,null,null,null,null,jsonb_build_array(jsonb_build_object('cargo_unit_id',c1,'requested_quantity',12,'uom','EA')));cr:=(r->>'id')::uuid;
 blocked:=false;begin perform public.confirm_cargo_release(cr);exception when others then blocked:=true;end;if not blocked then raise exception 'Unauthorized withdrawal posted';end if;
 perform public.nodara_authorize_ftz_cargo_release(cr,'EXPORT',k||'-ITN','QA destination','QA');
 perform public.nodara_authorize_ftz_cargo_release(cr,'EXPORT',k||'-ITN','QA destination','QA retry');
 if (select count(*) from public.ftz_disposition_lines l join public.ftz_dispositions d on d.id=l.disposition_id where d.cargo_release_id=cr)<>1 then raise exception 'Authorization duplicate lines';end if;
 perform public.confirm_cargo_release(cr);
 if (select sum(quantity_delta) from public.ftz_inventory_ledger where admission_id=ad) is distinct from 58::numeric then raise exception 'Withdrawal balance mismatch';end if;
 if (select quantity from public.cargo_units where id=c1) is distinct from 8::numeric then raise exception 'Physical tally-out mismatch';end if;
 if (select regulatory_state from public.nodara_inventory_positions(o,cust,prod,null,c1)) is distinct from 'FTZ_POSTED' then raise exception 'Remaining physical/FTZ balance mismatch';end if;
 r:=public.nodara_post_ftz_cargo_release(cr);if (r->>'existing')::boolean is distinct from true then raise exception 'Withdrawal retry not idempotent';end if;
 r:=public.nodara_ftz_annual_reconciliation(o,(now() at time zone 'America/New_York')::date,(now() at time zone 'America/New_York')::date,'America/New_York','QA SITE',k,0,100,null);
 if (r#>>'{units,0,opening}')::numeric is distinct from 70::numeric or (r#>>'{units,0,removals}')::numeric is distinct from 12::numeric or (r#>>'{units,0,closing}')::numeric is distinct from 58::numeric or (r->>'review_count')::int is distinct from 0 then raise exception 'Annual reconciliation incorrect %',r;end if;
 if (r#>>'{values,0,removal_value}')::numeric is distinct from 30::numeric then raise exception 'Value reconciliation incorrect';end if;
 r:=public.nodara_ftz_ledger_page(o,null,null,'America/New_York',ad,null,0,100,null);if (r->>'total')::int is distinct from 3 or (r#>>'{rows,2,withdrawal_reference}') is distinct from k||'-ITN' then raise exception 'Audit export lost references %',r;end if;
 r:=public.nodara_ftz_admission_tally(ad,'actual',0,100);if (r->>'received_count')::int is distinct from 2 or (r#>>'{units,0,received}')::numeric is distinct from 70::numeric then raise exception 'Posted tally failed immutable receipt quantity %',r;end if;
 rows:=jsonb_build_array(jsonb_build_object('admission_number',k||'-CSV','zone_status','PF','part_number',k,'description','Migration test','quantity','3','uom','EA','details',jsonb_build_object('line_value','150.00','currency','USD','custom',jsonb_build_object('Owner reference','0001'))));
 request:=gen_random_uuid();
 r:=public.nodara_ftz_import_admissions(o,rows,request);
 if not exists(select 1 from public.ftz_expected_cargo e join public.ftz_admissions ad2 on ad2.id=e.admission_id where ad2.admission_number=k||'-CSV' and (e.metadata->>'unit_value')::numeric=50 and e.metadata->>'value_basis'='LINE' and e.metadata#>>'{custom,Owner reference}'='0001') then raise exception 'Register import lost value or custom details %',r;end if;
 r:=public.nodara_ftz_import_admissions(o,rows,request);
 if (select count(*) from public.ftz_expected_cargo e join public.ftz_admissions ad2 on ad2.id=e.admission_id where ad2.admission_number=k||'-CSV')<>1 then raise exception 'Register retry duplicated %',r;end if;
 if not exists(select 1 from public.nodara_ftz_release_control(cr) where is_ftz and authorization_status='POSTED') then raise exception 'Release control lost posted data';end if;
 execute 'reset role';
end $qa$;
rollback;
select 'PASS: import/retry, 2 WRs and repeated SKU, exact quantity tally, shortage resolution, authorization, posting/retry, locked posted source, integrated stock, authorization and partial tally-out, period balance and values, evidence export, immutable tally, multi-admission register import, custom fields, line value and retry (rolled back)' as result;
