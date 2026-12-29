begin;
do $qa$
declare o uuid;a uuid;cust uuid;other_cust uuid;loc uuid:=gen_random_uuid();loc2 uuid:=gen_random_uuid();prod uuid:=gen_random_uuid();j1 uuid:=gen_random_uuid();j2 uuid:=gen_random_uuid();w1 uuid:=gen_random_uuid();w2 uuid:=gen_random_uuid();p1 uuid:=gen_random_uuid();p2 uuid:=gen_random_uuid();c1 uuid:=gen_random_uuid();c2 uuid:=gen_random_uuid();held uuid:=gen_random_uuid();bonded uuid:=gen_random_uuid();k text:='QA-'||substr(gen_random_uuid()::text,1,8);r jsonb;j3 uuid:=gen_random_uuid();w3 uuid:=gen_random_uuid();one uuid:=gen_random_uuid();cr uuid;new_id uuid;new_repack uuid;blocked boolean; cr2 uuid; req uuid; req2 uuid; plan jsonb; dem jsonb; res jsonb; l uuid; l2 uuid; ret uuid; rep uuid; sigpath text; oldbal numeric; retjob uuid; retreport public.operation_reports; retqty jsonb; otherprod uuid:=gen_random_uuid(); othercargo uuid:=gen_random_uuid();
begin
 select m.organization_id,m.user_id,e.id into o,a,cust from public.organization_members m join public.entities e on e.organization_id=m.organization_id order by m.created_at limit 1;
 select id into other_cust from public.entities where organization_id=o and id<>cust limit 1;
 perform set_config('request.jwt.claim.sub',a::text,true);execute 'set local role authenticated';
 insert into public.warehouse_locations(id,organization_id,code,type,active,picking_enabled) values(loc,o,k,'BIN',true,true),(loc2,o,k||'-2','BIN',true,true);
 insert into public.inventory_items(id,organization_id,owner_entity_id,part_number,base_uom) values(prod,o,cust,k,'EA');
 insert into public.jobs(id,organization_id,job_number,customer_id) values(j1,o,k||'-1',cust),(j2,o,k||'-2',cust);
 insert into public.warehouse_receipts(id,organization_id,job_id,receipt_number,received_at) values(w1,o,j1,k||'-1',now()-interval '5 days'),(w2,o,j2,k||'-2',now()-interval '2 days');
 insert into public.warehouse_receipt_parties(organization_id,warehouse_receipt_id,role,display_name) values(o,w1,'shipper','QA'),(o,w1,'consignee','QA'),(o,w2,'shipper','QA'),(o,w2,'consignee','QA');
 insert into public.cargo_units(id,organization_id,job_id,description,package_type,quantity,uom,status,processing_status,warehouse_location_id,metadata) values 
 (p1,o,j1,'QA packaging','PALLET',1,'PLT','received','processed',loc,'{"inventory_control_level":"PACKAGING","editor_draft":false}'),
 (p2,o,j2,'QA packaging','PALLET',1,'PLT','received','processed',loc,'{"inventory_control_level":"PACKAGING","editor_draft":false}');
 insert into public.cargo_units(id,organization_id,job_id,parent_id,inventory_item_id,part_number,lot_number,package_type,quantity,uom,status,processing_status,metadata) values
 (c1,o,j1,p1,prod,k,'OLD','PIECE',40,'EA','received','processed',jsonb_build_object('inventory_control_level','INVENTORY','editor_draft',false,'wr_details',jsonb_build_object('stock',jsonb_build_object('expires_on',(current_date+60)::text)))),
 (c2,o,j2,p2,prod,k,'NEW','PIECE',30,'EA','received','processed',jsonb_build_object('inventory_control_level','INVENTORY','editor_draft',false,'wr_details',jsonb_build_object('stock',jsonb_build_object('expires_on',(current_date+10)::text)))),
 (held,o,j1,p1,prod,k,'HOLD','PIECE',99,'EA','received','processed','{"inventory_control_level":"INVENTORY","inventory_hold":true,"editor_draft":false}'),
 (bonded,o,j2,p2,prod,k,'BOND','PIECE',99,'EA','received','processed','{"inventory_control_level":"INVENTORY","editor_draft":false,"wr_details":{"regulatory":{"regime":"BONDED","bond_entry":"QA"}}}');
 if (select available from public.nodara_inventory_positions(o,cust,prod,null,c1)) is distinct from 0::numeric then raise exception 'Uncompleted WR should not be allocatable';end if;
 update public.cargo_units set handling_unit_code=k||'-P1' where id=p1;
 insert into public.inventory_items(id,organization_id,owner_entity_id,part_number,base_uom) values(otherprod,o,cust,k||'-OTHER','EA');
 insert into public.cargo_units(id,organization_id,job_id,parent_id,inventory_item_id,part_number,package_type,quantity,uom,status,processing_status,metadata) values(othercargo,o,j1,p1,otherprod,k||'-OTHER','PIECE',3,'EA','received','processed','{"inventory_control_level":"INVENTORY","editor_draft":false}');
 perform public.nodara_complete_receiving(w1,null);perform public.nodara_complete_receiving(w2,null);perform public.nodara_complete_receiving(w1,null);
 if (select sum(quantity_base) from public.inventory_balances where organization_id=o and inventory_item_id=prod) is distinct from 268::numeric then raise exception 'Receiving balance not exact/idempotent';end if;
 if (select count(*) from public.cargo_events where organization_id=o and transaction_id in(w1,w2) and event_type='INVENTORY_RECEIVED')<>5 then raise exception 'Receive audit count incorrect';end if;
 if (select location_id from public.nodara_inventory_positions(o,cust,prod,null,c1)) is distinct from loc then raise exception 'Inherited location not resolved';end if;
 if (select available from public.nodara_inventory_positions(o,cust,prod,null,held)) is distinct from 0::numeric then raise exception 'Hold not excluded';end if;
 if (select regulatory_state from public.nodara_inventory_positions(o,cust,prod,null,bonded)) is distinct from 'BONDED_REVIEW' then raise exception 'Bonded stock not segregated';end if;
 r:=public.nodara_inventory_pick_plan(o,cust,prod,'EA',50,'FIFO');
 if (r#>>'{lines,0,cargo_id}') is distinct from c1::text or (r#>>'{lines,0,pick_quantity}')::numeric is distinct from 40::numeric or (r#>>'{lines,1,pick_quantity}')::numeric is distinct from 10::numeric then raise exception 'FIFO plan incorrect %',r;end if;
 r:=public.nodara_inventory_pick_plan(o,cust,prod,'EA',50,'FEFO');
 if (r#>>'{lines,0,cargo_id}') is distinct from c2::text or (r#>>'{lines,0,pick_quantity}')::numeric is distinct from 30::numeric then raise exception 'FEFO plan incorrect %',r;end if;
 r:=public.nodara_inventory_pick_plan(o,other_cust,prod,'EA',1,'FIFO');
 if (r->>'planned')::numeric is distinct from 0::numeric then raise exception 'Other owner stock exposed';end if;
 r:=public.nodara_inventory_pick_plan(o,cust,prod,'BOX',1,'FIFO');
 if (r->>'planned')::numeric is distinct from 0::numeric then raise exception 'Mixed units planned';end if;

 cr:=public.nodara_cr_create_draft(o,gen_random_uuid(),cust,k||'-ORDER');
 if cr is null then raise exception 'Create draft failed';end if;
 dem:=jsonb_build_array(jsonb_build_object('part_number',k,'quantity',50,'uom','EA'));
 plan:=public.nodara_cr_plan_order(cr,dem,'FIFO','GENERAL');
 if (plan#>>'{rows,0,positions,0,cargo_id}')<>c1::text or (plan#>>'{rows,0,positions,0,quantity}')::numeric<>40 or (plan#>>'{rows,0,positions,1,quantity}')::numeric<>10 then raise exception 'Exact FIFO plan failed %',plan;end if;
 res:=public.nodara_cr_plan_order(cr,dem,'FEFO','GENERAL');
 if res#>>'{rows,0,positions,0,cargo_id}'<>c2::text then raise exception 'Exact FEFO failed';end if;
 res:=public.nodara_cr_plan_order(cr,jsonb_build_array(jsonb_build_object('handling',k||'-P1','quantity',1,'uom','EA')),'FIFO','GENERAL');
 if (res->>'ambiguous_rows')::int<>1 then raise exception 'Mixed pallet unexpectedly assigned %',res;end if;
 res:=public.nodara_cr_plan_order(cr,jsonb_build_array(jsonb_build_object('part_number',k,'handling',k||'-P1','quantity',45,'uom','EA'),jsonb_build_object('part_number',k,'wr',k||'-1','quantity',1,'uom','EA')),'FIFO','GENERAL');
 if (res->>'short_rows')::int<>2 or (res#>>'{rows,0,planned}')::numeric<>40 or (res#>>'{rows,1,planned}')::numeric<>0 then raise exception 'Overlapping rows used same stock twice %',res;end if;
 res:=public.nodara_cr_plan_order(cr,jsonb_build_array(jsonb_build_object('part_number',k,'quantity',1,'uom','BOX')),'FIFO','GENERAL');
 if (res->>'short_rows')::int<>1 or jsonb_array_length(res->'allocations')<>0 then raise exception 'Unit conversion incorrectly assumed';end if;
 cr2:=public.nodara_cr_create_draft(o,gen_random_uuid(),cust,k||'-CONTENDER');
 perform public.nodara_cr_allocate_batch(cr2,jsonb_build_array(jsonb_build_object('cargo_unit_id',c1,'quantity',5,'uom','EA')));
 blocked:=false;begin perform public.nodara_cr_apply_order(cr,gen_random_uuid(),dem,'FIFO','GENERAL',plan->>'token',false);exception when others then blocked:=true;end;if not blocked then raise exception 'Stale plan accepted';end if;
 perform public.nodara_cr_cancel(cr2,'QA release reservation',false);
 dem:=jsonb_build_array(jsonb_build_object('part_number',k,'quantity',45,'uom','EA','wr',k||'-1'));
 plan:=public.nodara_cr_plan_order(cr,dem,'FIFO','GENERAL');
 blocked:=false;begin perform public.nodara_cr_apply_order(cr,gen_random_uuid(),dem,'FIFO','GENERAL',plan->>'token',false);exception when others then blocked:=true;end;if not blocked then raise exception 'Shortage accepted without acknowledgement';end if;
 req:=gen_random_uuid();res:=public.nodara_cr_apply_order(cr,req,dem,'FIFO','GENERAL',plan->>'token',true);
 if (res->>'short_rows')::numeric<>1 or (select sum(requested_quantity) from public.cargo_release_lines where cargo_release_id=cr)<>40 then raise exception 'Partial plan not reserved';end if;
 res:=public.nodara_cr_apply_order(cr,req,dem,'FIFO','GENERAL',plan->>'token',true);
 if res->>'retried'<>'true' or (select sum(requested_quantity) from public.cargo_release_lines where cargo_release_id=cr)<>40 then raise exception 'Plan retry duplicated reservation';end if;
 select id into l from public.cargo_release_lines where cargo_release_id=cr and cargo_unit_id=c1;
 if not exists(select 1 from public.nodara_cr_line_context(cr) where line_id=l and location_code=k and handling_path like '%'||k||'-P1%') then raise exception 'Pick location or nested path missing';end if;
 -- Retain only a partial quantity and repack it, then release the new handling unit.
 perform public.update_cargo_release_line_allocation(l,12);
 select sum(quantity_base) into oldbal from public.inventory_balances where organization_id=o and inventory_item_id=prod;
 req2:=gen_random_uuid();res:=public.nodara_cr_repack_line(cr,l,req2,'BOX','QA physical repack',null,null,null,null);rep:=(res->>'new_child_id')::uuid;
 if (select quantity from public.cargo_units where id=c1)<>28 or (select quantity from public.cargo_units where id=rep)<>12 or (select sum(quantity_base) from public.inventory_balances where organization_id=o and inventory_item_id=prod)<>oldbal then raise exception 'Repack changed physical quantity or balance';end if;
 if (select count(*) from public.cargo_release_lines where cargo_release_id=cr and cargo_unit_id=rep and requested_quantity=12)<>1 then raise exception 'Repacked allocation not linked';end if;
 res:=public.nodara_cr_repack_line(cr,l,req2,'BOX','QA physical repack',null,null,null,null);
 if res->>'retried'<>'true' then raise exception 'Repack retry failed';end if;
 select id into l2 from public.cargo_release_lines where cargo_release_id=cr and cargo_unit_id=rep;
 req2:=gen_random_uuid();
 sigpath:=(select handling_code from public.nodara_cr_line_context(cr) where line_id=l2);
 blocked:=false;begin perform public.nodara_cr_pick_handling(cr,gen_random_uuid(),'WRONG',jsonb_build_array(jsonb_build_object('line_id',l2,'quantity',12)));exception when others then blocked:=true;end;if not blocked then raise exception 'Mismatched handling scan accepted';end if;
 res:=public.nodara_cr_pick_handling(cr,req2,sigpath,jsonb_build_array(jsonb_build_object('line_id',l2,'quantity',12)));
 res:=public.nodara_cr_pick_handling(cr,req2,sigpath,jsonb_build_array(jsonb_build_object('line_id',l2,'quantity',12)));
 if res->>'retried'<>'true' or (select picked_quantity from public.cargo_release_lines where id=l2)<>12 then raise exception 'Group pick retry duplicated';end if;
 blocked:=false;begin perform public.nodara_cr_repack_line(cr,l2,gen_random_uuid(),'BOX','Invalid picked repack',null,null,null,null);exception when others then blocked:=true;end;if not blocked then raise exception 'Picked cargo repacked';end if;
 perform public.nodara_stage_cargo_release(cr);
 perform public.nodara_update_cargo_release_pickup(cr,null,'QA Driver','QA Carrier','QA Vehicle','QA Plate',null,true);
 sigpath:=o::text||'/cargo-releases/'||cr::text||'/signature/qa.png';
 execute 'reset role';insert into storage.objects(bucket_id,name,metadata) values('nodara-evidence',sigpath,'{"mimetype":"image/png","size":1}');execute 'set local role authenticated';
 perform public.nodara_capture_cargo_release_signature(cr,'QA Driver','QA Carrier',sigpath,'qa.png','image/png');
 perform public.confirm_cargo_release(cr);
 if (select quantity from public.cargo_units where id=rep)<>0 or (select sum(quantity_base) from public.inventory_balances where organization_id=o and inventory_item_id=prod)<>oldbal-12 then raise exception 'Release of repack not reconciled';end if;
 req:=gen_random_uuid();res:=public.nodara_cr_start_return(cr,req,jsonb_build_array(jsonb_build_object('line_id',l2,'quantity',5)),'QA physical return expected');
 ret:=(res->>'warehouse_receipt_id')::uuid;
 if ret is null or not exists(select 1 from public.warehouse_receipts where id=ret and expected_source_id=cr and expected_source_type='CARGO_RELEASE_RETURN') then raise exception 'Return receipt missing %',res;end if;
 if not exists(select 1 from public.operation_reports where context_id=ret and kind='VERIFICATION' and status='DRAFT' and (payload#>>'{expected,0,quantity}')::numeric=5 and jsonb_array_length(payload->'actual')=0) then raise exception 'Return verification not prefilled';end if;
 if (select sum(quantity_base) from public.inventory_balances where organization_id=o and inventory_item_id=prod)<>oldbal-12 or (select status from public.cargo_releases where id=cr)<>'RELEASED' then raise exception 'Expected return incorrectly restored inventory or changed released history';end if;
 select job_id into retjob from public.warehouse_receipts where id=ret;
 select * into retreport from public.operation_reports where context_id=ret and kind='VERIFICATION';
 retqty:=jsonb_build_array((retreport.payload#>'{expected,0}')||jsonb_build_object('quantity',4,'condition','OK'));
 res:=public.nodara_ops_save_report('WR',ret,retreport.id,retreport.revision,'VERIFICATION',retreport.title,retreport.payload||jsonb_build_object('actual',retqty,'coverage_confirmed',true),true,true);
 if (select sum(quantity) from public.cargo_units where job_id=retjob and metadata->>'inventory_control_level'='INVENTORY')<>4 then raise exception 'Return count did not create actual-only cargo';end if;
 if (select sum(quantity_base) from public.inventory_balances where organization_id=o and inventory_item_id=prod)<>oldbal-12 then raise exception 'Uncompleted return stock posted prematurely';end if;
 if not exists(select 1 from public.cargo_units where job_id=retjob and inventory_item_id=prod and quantity=4 and lot_number='OLD') then raise exception 'Returned part/lot did not match existing item';end if;
 insert into public.warehouse_receipt_parties(organization_id,warehouse_receipt_id,role,display_name) values(o,ret,'shipper','QA'),(o,ret,'consignee','QA');
 update public.cargo_units set warehouse_location_id=loc where job_id=retjob;
 perform public.nodara_complete_receiving(ret,null);
 if (select sum(quantity_base) from public.inventory_balances where organization_id=o and inventory_item_id=prod)<>oldbal-8 or (select status from public.cargo_releases where id=cr)<>'RELEASED' then raise exception 'Physical return did not post exactly once through receiving';end if;

 res:=public.nodara_cr_start_return(cr,req,jsonb_build_array(jsonb_build_object('line_id',l2,'quantity',5)),'QA physical return expected');
 if res->>'retried'<>'true' then raise exception 'Return retry failed';end if;
 blocked:=false;begin perform public.nodara_cr_start_return(cr,gen_random_uuid(),jsonb_build_array(jsonb_build_object('line_id',l2,'quantity',8)),'QA excessive return');exception when others then blocked:=true;end;if not blocked then raise exception 'Return quantity exceeded source release';end if;
 perform set_config('request.jwt.claim.sub',gen_random_uuid()::text,true);
 blocked:=false;begin perform public.nodara_cr_plan_order(cr2,dem,'FIFO','GENERAL');exception when others then blocked:=true;end;if not blocked then raise exception 'Tenant plan disclosure';end if;
 execute 'reset role';
end $qa$;
select 'PASS: exact FIFO/FEFO planner, nested pallet & ambiguity, overlapping requests, UOM, stale plan and partial approval, atomic allocation/retry, repack and lineage/quantity, custody posting, linked return verification, counted return posting and cap, tenant isolation (rollback)' result;
rollback;
