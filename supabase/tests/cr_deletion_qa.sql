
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


 cr:=public.nodara_cr_create_draft(o,gen_random_uuid(),cust,k||'-EMPTY');
 plan:=public.nodara_cr_delete_checked(cr);
 if jsonb_array_length(plan->'blockers')<>0 or (plan->>'line_count')::int<>0 then raise exception 'Empty plan failed %',plan;end if;
 perform public.nodara_cr_delete_checked(cr,plan,plan->>'release_number','QA empty',false);
 if exists(select 1 from public.cargo_releases where id=cr) or not exists(select 1 from public.cr_deletion_history where cargo_release_id=cr and not posted) then raise exception 'Empty deletion or history failed';end if;
 cr:=public.nodara_cr_create_draft(o,gen_random_uuid(),cust,k||'-ALLOCATED');
 plan:=public.nodara_cr_delete_checked(cr);
 perform public.nodara_cr_allocate_batch(cr,jsonb_build_array(jsonb_build_object('cargo_unit_id',c1,'quantity',5,'uom','EA')));
 blocked:=false;begin perform public.nodara_cr_delete_checked(cr,plan,plan->>'release_number','QA stale',false);exception when others then blocked:=true;end;if not blocked then raise exception 'Stale plan not rejected';end if;
 if (select available from public.nodara_inventory_positions(o,cust,prod,null,c1))<>35 then raise exception 'Allocation fixture not reserved';end if;
 plan:=public.nodara_cr_delete_checked(cr);
 if jsonb_array_length(plan->'blockers')<>0 then raise exception 'Allocated deletion blocked %',plan;end if;
 perform public.nodara_cr_delete_checked(cr,plan,plan->>'release_number','QA allocated',false);
 if (select available from public.nodara_inventory_positions(o,cust,prod,null,c1))<>40 then raise exception 'Delete did not release reservation';end if;
 cr:=public.nodara_cr_create_draft(o,gen_random_uuid(),cust,k||'-PICK');
 perform public.nodara_cr_allocate_batch(cr,jsonb_build_array(jsonb_build_object('cargo_unit_id',c1,'quantity',5,'uom','EA')));
 select id into l from public.cargo_release_lines where cargo_release_id=cr;
 sigpath:=(select handling_code from public.nodara_cr_line_context(cr) where line_id=l);
 perform public.nodara_cr_pick_handling(cr,gen_random_uuid(),sigpath,jsonb_build_array(jsonb_build_object('line_id',l,'quantity',5)));
 perform public.nodara_stage_cargo_release(cr);
 plan:=public.nodara_cr_delete_checked(cr);
 if not (plan->>'return_required')::boolean then raise exception 'Picked cargo return not required %',plan;end if;
 blocked:=false;begin perform public.nodara_cr_delete_checked(cr,plan,plan->>'release_number','QA no return',false);exception when others then blocked:=true;end;if not blocked then raise exception 'Picked deletion accepted without confirmation';end if;
 perform public.nodara_cr_delete_checked(cr,plan,plan->>'release_number','QA physical return',true);
 if (select available from public.nodara_inventory_positions(o,cust,prod,null,c1))<>40 or not exists(select 1 from public.cr_deletion_history where cargo_release_id=cr and snapshot->>'physical_return_confirmed'='true') then raise exception 'Picked deletion failed';end if;
 cr:=public.nodara_cr_create_draft(o,gen_random_uuid(),cust,k||'-COMPLETED');
 perform public.nodara_cr_allocate_batch(cr,jsonb_build_array(jsonb_build_object('cargo_unit_id',c1,'quantity',5,'uom','EA')));
 select id into l from public.cargo_release_lines where cargo_release_id=cr;
 sigpath:=(select handling_code from public.nodara_cr_line_context(cr) where line_id=l);
 perform public.nodara_cr_pick_handling(cr,gen_random_uuid(),sigpath,jsonb_build_array(jsonb_build_object('line_id',l,'quantity',5)));
 perform public.nodara_stage_cargo_release(cr);
 perform public.nodara_update_cargo_release_pickup(cr,null,'QA Driver','QA Carrier','QA Vehicle','QA Plate',null,true);
 sigpath:=o::text||'/cargo-releases/'||cr::text||'/signature/qa.png';
 execute 'reset role';insert into storage.objects(bucket_id,name,metadata) values('nodara-evidence',sigpath,'{"mimetype":"image/png","size":1}');execute 'set local role authenticated';
 perform public.nodara_capture_cargo_release_signature(cr,'QA Driver','QA Carrier',sigpath,'qa.png','image/png');
 perform public.confirm_cargo_release(cr);
 select sum(quantity_base) into oldbal from public.inventory_balances where organization_id=o and inventory_item_id=prod;
 plan:=public.nodara_cr_delete_checked(cr);
 if not (plan->>'posted')::boolean or jsonb_array_length(plan->'blockers')<>0 then raise exception 'Completed deletion preflight %',plan;end if;
 perform public.nodara_cr_delete_checked(cr,plan,plan->>'release_number','QA completed',false);
 if (select sum(quantity_base) from public.inventory_balances where organization_id=o and inventory_item_id=prod)<>oldbal or (select quantity from public.cargo_units where id=c1)<>35 then raise exception 'Completed deletion altered stock';end if;
 if not exists(select 1 from public.cargo_events where organization_id=o and transaction_id=cr and event_type='INVENTORY_RELEASED') or not exists(select 1 from public.cr_deletion_history where cargo_release_id=cr and posted and jsonb_array_length(snapshot->'evidence')>0) then raise exception 'Posted event/evidence not preserved';end if;
 if not exists(select 1 from storage.objects where name=sigpath) then raise exception 'Archived evidence inaccessible';end if;
 perform set_config('storage.allow_delete_query','true',true);
 delete from storage.objects where name=sigpath;
 perform set_config('storage.allow_delete_query','false',true);
 if not exists(select 1 from storage.objects where name=sigpath) then raise exception 'Archived evidence deletion bypass';end if;
 cr2:=public.nodara_cr_create_draft(o,gen_random_uuid(),cust,k||'-TENANT');
 perform set_config('request.jwt.claim.sub',gen_random_uuid()::text,true);
 blocked:=false;begin perform public.nodara_cr_delete_checked(cr2);exception when others then blocked:=true;end;if not blocked then raise exception 'Tenant deletion plan exposed';end if;
 if exists(select 1 from public.cr_deletion_history where cargo_release_id=cr) or exists(select 1 from storage.objects where name=sigpath) then raise exception 'Archived evidence tenant bypass';end if;
 execute 'reset role';
end $qa$;
rollback;
select 'PASS: empty, allocated, stale, picked/staged return, completed stock and history, archived evidence protection, tenant checks' result;
