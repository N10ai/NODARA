begin;
do $qa$
declare o uuid;u uuid;cust uuid;ad uuid;w uuid;loc uuid:=gen_random_uuid();k text:='QA-COUNT-'||substr(gen_random_uuid()::text,1,8);req uuid:=gen_random_uuid();r jsonb;ls jsonb;blocked boolean;shorts uuid[];packet uuid;bad uuid;job uuid;ex uuid;
begin
 select m.organization_id,m.user_id,e.id into o,u,cust from public.organization_members m join public.entities e on e.organization_id=m.organization_id order by m.created_at limit 1;
 perform set_config('request.jwt.claim.sub',u::text,true);execute 'set local role authenticated';
 ad:=public.nodara_create_ftz_admission(o,k,'QA source','NPF');
 perform public.nodara_ftz_set_parties(ad,jsonb_build_object('customer_id',cust,'carrier_id',cust));
 if (select customer_entity_id from public.ftz_admissions where id=ad)<>cust or (select authorized_at from public.ftz_admissions where id=ad) is not null then raise exception 'Party setup requires authorization';end if;
 perform public.nodara_ftz_import_expected(ad,jsonb_build_array(
 jsonb_build_object('part_number',k||'-1','description','Widget','quantity',10,'uom','EA','details',jsonb_build_object('lot_number','LOT-1','hts','00123456','origin','JP','unit_value','2.5','currency','USD','invoice','INV-01')),
 jsonb_build_object('part_number',k||'-2','description','Missing','quantity',3,'uom','EA','details',jsonb_build_object('unit_value','1','currency','USD')),
 jsonb_build_object('part_number',k||'-3','description','Extra','quantity',2,'uom','EA','details',jsonb_build_object('unit_value','1','currency','USD'))),gen_random_uuid());
 r:=public.nodara_ftz_prepare_count(ad,gen_random_uuid());w:=(r->>'warehouse_receipt_id')::uuid;
 r:=public.nodara_ftz_prepare_count(ad,gen_random_uuid());if (r->>'warehouse_receipt_id')::uuid<>w then raise exception 'Duplicate WR';end if;
 r:=public.nodara_ftz_count_page(ad,w,null,0,100);
 if (r->>'total')::int<>3 or (r->>'counted')::int<>0 then raise exception 'Invalid count page %',r;end if;
 select jsonb_agg(jsonb_build_object('expected_id',e.id,'version',e.updated_at,'quantity',case e.line_no when 1 then 8 when 2 then 0 else 3 end,'condition',case e.line_no when 3 then 'DAMAGE' else 'OK' end,'note',case e.line_no when 3 then 'QA dented carton' end) order by e.line_no) into ls from public.ftz_expected_cargo e where admission_id=ad;
 blocked:=false;begin perform public.nodara_ftz_submit_count(ad,w,gen_random_uuid(),jsonb_set(ls,'{0,version}','"2000-01-01T00:00:00Z"'), 'one_time');exception when others then blocked:=true;end;if not blocked then raise exception 'Stale count accepted';end if;
 r:=public.nodara_ftz_submit_count(ad,w,req,ls,'one_time');
 if (r->>'counted')::int<>3 or (r->>'cargo_created')::int<>2 or (r->>'zero_count')::int<>1 then raise exception 'Invalid count result %',r;end if;
 r:=public.nodara_ftz_submit_count(ad,w,req,ls,'one_time');if (r->>'retried')::boolean is distinct from true then raise exception 'Retry duplicated';end if;
 blocked:=false;begin perform public.nodara_ftz_submit_count(ad,w,gen_random_uuid(),ls,'one_time');exception when others then blocked:=true;end;if not blocked then raise exception 'Duplicate count accepted';end if;
 select job_id into job from public.warehouse_receipts where id=w;
 if (select sum(quantity) from public.cargo_units where job_id=job)<>11 or (select count(*) from public.cargo_units where job_id=job)<>2 then raise exception 'Physical count incorrect';end if;
 if not exists(select 1 from public.cargo_units where job_id=job and lot_number='LOT-1' and metadata#>>'{wr_details,customs,hts}'='00123456' and metadata#>>'{wr_details,commercial,invoice}'='INV-01') then raise exception 'Classification not transferred';end if;
 if not exists(select 1 from public.operational_flags where warehouse_receipt_id=w and active and flag_type='DAMAGE') then raise exception 'Damage not flagged';end if;
 blocked:=false;begin perform public.nodara_ftz_post_verified_admission(ad,now());exception when others then blocked:=true;end;if not blocked then raise exception 'Uncompleted WR posted';end if;
 insert into public.warehouse_locations(id,organization_id,code,type,active,picking_enabled,ftz) values(loc,o,k,'BIN',true,true,true);
 update public.cargo_units set warehouse_location_id=loc where job_id=job;
 insert into public.warehouse_receipt_parties(organization_id,warehouse_receipt_id,role,display_name) values(o,w,'shipper','QA'),(o,w,'consignee','QA');
 blocked:=false;begin perform public.nodara_complete_receiving(w,null);exception when others then blocked:=true;end;if not blocked then raise exception 'Damage not blocking WR completion';end if;
 update public.operational_flags set active=false,cleared_by=u,cleared_at=now() where warehouse_receipt_id=w;
 perform public.nodara_complete_receiving(w,null);
 r:=public.nodara_ftz_reconcile_admission(ad);if (r->>'open_variances')::int<>3 then raise exception 'Mismatch tally %',r;end if;
 select array_agg(id) into shorts from public.ftz_admission_reconciliation where admission_id=ad and variance_type='SHORT';
 if public.nodara_ftz_resolve_shortages(ad,shorts,'QA joint report','QA missing freight')<>2 then raise exception 'Batch shortage resolution failed';end if;
 select id into bad from public.ftz_admission_reconciliation where admission_id=ad and variance_type='UNEXPECTED';
 blocked:=false;begin perform public.nodara_ftz_resolve_shortages(ad,array[bad],'QA report','QA');exception when others then blocked:=true;end;if not blocked then raise exception 'Unexpected cargo bypassed';end if;
 perform public.nodara_ftz_record_authorization(ad,cust,'NPF','QA SITE','CBP_214',k||'-AUTH',now()-interval '1 hour',k||'-ID','QA');
 blocked:=false;begin perform public.nodara_ftz_post_verified_admission(ad,now());exception when others then blocked:=true;end;if not blocked then raise exception 'Unexpected cargo posted';end if;
 packet:=public.nodara_ftz_save_request(ad,gen_random_uuid(),'DISCREPANCY','QA discrepancy',jsonb_build_object('scope','QA','carrier_id',cust,'scac','TEST'),'QA reusable');
 if not exists(select 1 from public.ftz_operator_requests where id=packet and jsonb_array_length(discrepancies)=3 and jsonb_array_length(count_exceptions)=3 and parties#>>'{carrier,id}'=cust::text) then raise exception 'Request snapshot missing';end if;
 if not exists(select 1 from public.ftz_operator_templates where organization_id=o and name='QA reusable' and fields->>'scac'='TEST' and not(fields?'scope')) then raise exception 'Reusable template copied transaction-specific data';end if;
 perform set_config('request.jwt.claim.sub',gen_random_uuid()::text,true);
 if exists(select 1 from public.ftz_count_lines where admission_id=ad) or exists(select 1 from public.ftz_operator_requests where id=packet) then raise exception 'Cross-tenant count or request visible';end if;
 blocked:=false;begin perform public.nodara_ftz_submit_count(ad,w,gen_random_uuid(),ls,'one_time');exception when others then blocked:=true;end;if not blocked then raise exception 'Cross-tenant count accepted';end if;
 execute 'reset role';
end
$qa$;
select 'PASS: count sheet preparation, stale versions, zero count, classification, duplicate retry, damage flag, WR completion, reconciliation, batch shortage, overage block, request snapshot and tenant isolation' result;
rollback;

