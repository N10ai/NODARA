begin;
do $qa$
declare o uuid;a uuid;cust uuid;other_cust uuid;loc uuid:=gen_random_uuid();loc2 uuid:=gen_random_uuid();prod uuid:=gen_random_uuid();j1 uuid:=gen_random_uuid();j2 uuid:=gen_random_uuid();w1 uuid:=gen_random_uuid();w2 uuid:=gen_random_uuid();p1 uuid:=gen_random_uuid();p2 uuid:=gen_random_uuid();c1 uuid:=gen_random_uuid();c2 uuid:=gen_random_uuid();held uuid:=gen_random_uuid();bonded uuid:=gen_random_uuid();k text:='QA-'||substr(gen_random_uuid()::text,1,8);r jsonb;j3 uuid:=gen_random_uuid();w3 uuid:=gen_random_uuid();one uuid:=gen_random_uuid();cr uuid;new_id uuid;new_repack uuid;blocked boolean;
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
 perform public.nodara_complete_receiving(w1,null);perform public.nodara_complete_receiving(w2,null);perform public.nodara_complete_receiving(w1,null);
 if (select sum(quantity_base) from public.inventory_balances where organization_id=o and inventory_item_id=prod) is distinct from 268::numeric then raise exception 'Receiving balance not exact/idempotent';end if;
 if (select count(*) from public.cargo_events where organization_id=o and transaction_id in(w1,w2) and event_type='INVENTORY_RECEIVED')<>4 then raise exception 'Receive audit count incorrect';end if;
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
 -- Check explicit date/regulated fields survive validation.
 r:=public.nodara_wr_shared_details('{"stock":{"expires_on":"2027-12-01"},"regulatory":{"regime":"FTZ","bond_entry":"Q1"}}');
 if r#>>'{stock,expires_on}' is distinct from '2027-12-01' or r#>>'{regulatory,regime}' is distinct from 'FTZ' then raise exception 'Shared profile failed';end if;
 blocked:=false;begin perform public.create_cargo_release_with_lines(cust,k,null,null,null,null,null,jsonb_build_array(jsonb_build_object('cargo_unit_id',bonded,'requested_quantity',1,'uom','EA')));exception when others then blocked:=true;end;
 if not blocked then raise exception 'Bonded release allocation should block';end if;
 blocked:=false;begin perform public.create_cargo_release_with_lines(cust,k,null,null,null,null,null,jsonb_build_array(jsonb_build_object('cargo_unit_id',p1,'requested_quantity',1,'uom','PLT')));exception when others then blocked:=true;end;
 if not blocked then raise exception 'Packaging allocation should block';end if;
 r:=public.create_cargo_release_with_lines(cust,k,null,null,null,null,null,jsonb_build_array(jsonb_build_object('cargo_unit_id',c1,'requested_quantity',12,'uom','EA')));cr:=(r->>'id')::uuid;
 if (select available from public.nodara_inventory_positions(o,cust,prod,null,c1)) is distinct from 28::numeric then raise exception 'Reservation not reflected';end if;
 perform public.confirm_cargo_release(cr);
 if (select quantity from public.cargo_units where id=c1) is distinct from 28::numeric or (select quantity_base from public.inventory_balances where organization_id=o and inventory_item_id=prod and lot_number='OLD') is distinct from 28::numeric then raise exception 'Release did not reconcile';end if;
 if not exists(select 1 from public.cargo_events where organization_id=o and cargo_object_id=c1 and transaction_id=cr and event_type='INVENTORY_RELEASED') then raise exception 'Release trace missing';end if;
 blocked:=false;begin perform public.inventory_adjust(bonded,100,'QA',null);exception when others then blocked:=true;end; if not blocked then raise exception 'Bonded adjustment should block';end if;
 blocked:=false;begin perform public.inventory_cycle_count(bonded,99,null);exception when others then blocked:=true;end;if not blocked then raise exception 'Bonded count adjustment should block';end if;
 r:=public.inventory_split(c1,8,'QA split');new_id:=(r->>'new_id')::uuid;
 if (select quantity from public.cargo_units where id=new_id) is distinct from 8::numeric or (select received_at from public.nodara_inventory_positions(o,cust,prod,null,new_id)) is distinct from (select received_at from public.nodara_inventory_positions(o,cust,prod,null,c1)) then raise exception 'Split FIFO lineage failed';end if;
 r:=public.inventory_repack(c2,10,'BOX',loc,null,null,null,null,'QA repack');new_repack:=(r->>'new_child_id')::uuid;
 if (select available from public.nodara_inventory_positions(o,cust,prod,null,new_repack)) is distinct from 10::numeric or (select expires_on from public.nodara_inventory_positions(o,cust,prod,null,new_repack)) is distinct from current_date+10 then raise exception 'Repack expiry/availability failed';end if;
 if (select sum(quantity_base) from public.inventory_balances where organization_id=o and inventory_item_id=prod) is distinct from 256::numeric then raise exception 'Repack/split changed total balance';end if;
 perform public.move_cargo_location_atomic(p1,loc2,'MOVE','INVENTORY',null,'QA move');
 if (select location_id from public.nodara_inventory_positions(o,cust,prod,null,c1)) is distinct from loc2 or (select sum(quantity_base) from public.inventory_balances where organization_id=o and inventory_item_id=prod and warehouse_location_id=loc2) is distinct from 127::numeric then raise exception 'Location move failed balance reconciliation';end if;
 blocked:=false;begin perform public.move_cargo_location_atomic(p2,loc2,'MOVE','INVENTORY',null,'QA blocked');exception when others then blocked:=true;end;if not blocked then raise exception 'Regulated mixed handling unit move should block';end if;
 insert into public.jobs(id,organization_id,job_number,customer_id) values(j3,o,k||'-3',cust);
 insert into public.warehouse_receipts(id,organization_id,job_id,receipt_number,received_at) values(w3,o,j3,k||'-3',now());
 insert into public.warehouse_receipt_parties(organization_id,warehouse_receipt_id,role,display_name) values(o,w3,'shipper','QA'),(o,w3,'consignee','QA');
 insert into public.cargo_units(id,organization_id,job_id,description,package_type,quantity,uom,status,processing_status,warehouse_location_id,metadata) values(one,o,j3,'QA one-time','PIECE',5,'EA','received','processed',loc2,'{"inventory_control_level":"INVENTORY","editor_draft":false}');
 perform public.nodara_complete_receiving(w3,null);
 if not exists(select 1 from public.cargo_events where transaction_id=w3 and event_type='INVENTORY_RECEIVED') then raise exception 'One-time stock must post a receipt event';end if;
 r:=public.nodara_wr_delete_checked(w3,null,null);
 if not exists(select 1 from jsonb_array_elements_text(r->'blockers') b where b like '%Posted inventory%') then raise exception 'One-time posted receipt deletion was not blocked';end if;
 execute 'reset role';
end $qa$;
rollback;
select 'PASS: receipt posting and retry, hierarchy, owner/UOM, holds, bonded separation, FIFO, FEFO, allocation and release audit, split/repack lineage, regulated adjustment guards, atomic location reconciliation, one-time receipt deletion guard (rolled back)' as result;
