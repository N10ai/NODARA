begin;
do $qa$
declare o uuid;a uuid;cust uuid;loc uuid:=gen_random_uuid();loc2 uuid:=gen_random_uuid();j uuid:=gen_random_uuid();w uuid:=gen_random_uuid();parent uuid:=gen_random_uuid();c uuid:=gen_random_uuid();c2 uuid:=gen_random_uuid();draft uuid:=gen_random_uuid();held uuid:=gen_random_uuid();bonded uuid:=gen_random_uuid();mixedparent uuid:=gen_random_uuid();mixedgeneral uuid:=gen_random_uuid();prod uuid:=gen_random_uuid();cr uuid;cr2 uuid;cr3 uuid;req uuid;new_wr uuid;new_c uuid; r jsonb; lines jsonb; k text:='QA-'||substr(gen_random_uuid()::text,1,8);blocked boolean;sigpath text;beforeq numeric;
begin
 select m.organization_id,m.user_id,e.id into o,a,cust from public.organization_members m join public.entities e on e.organization_id=m.organization_id order by m.created_at limit 1;
 perform set_config('request.jwt.claim.sub',a::text,true);execute 'set local role authenticated';
 insert into public.warehouse_locations(id,organization_id,code,type,active,picking_enabled) values(loc,o,k,'BIN',true,true),(loc2,o,k||'-OTHER','BIN',true,true);
 insert into public.inventory_items(id,organization_id,owner_entity_id,part_number,base_uom) values(prod,o,cust,k,'EA');
 insert into public.jobs(id,organization_id,job_number,customer_id) values(j,o,k,cust);
 insert into public.warehouse_receipts(id,organization_id,job_id,receipt_number,received_at,status) values(w,o,j,k,now(),'receiving');
 insert into public.cargo_units(id,organization_id,job_id,description,package_type,quantity,uom,status,processing_status,metadata) values(parent,o,j,'QA outer packaging','PALLET',1,'PLT','received','processed','{"inventory_control_level":"PACKAGING","editor_draft":false}');
 insert into public.cargo_units(id,organization_id,job_id,description,package_type,quantity,uom,status,processing_status,metadata,warehouse_location_id) values(mixedparent,o,j,'QA mixed packaging','PALLET',1,'PLT','received','processed','{"inventory_control_level":"PACKAGING","editor_draft":false}',loc);
 insert into public.cargo_units(id,organization_id,job_id,parent_id,inventory_item_id,description,part_number,package_type,quantity,uom,status,processing_status,metadata) values
 (c,o,j,parent,prod,'QA controlled item',k,'PIECE',25,'EA','received','processed','{"inventory_control_level":"INVENTORY","editor_draft":false}'),
 (c2,o,j,parent,null,'QA boxes',null,'BOX',3,'BOX','received','processed','{"inventory_control_level":"INVENTORY","editor_draft":false}'),
 (draft,o,j,null,null,'Unfinished placeholder',null,'PALLET',1,'PLT','received','pending','{"editor_draft":true}'),
 (held,o,j,parent,null,'Held cargo',null,'BOX',1,'BOX','received','processed','{"inventory_control_level":"INVENTORY","inventory_hold":true}'),
 (mixedgeneral,o,j,mixedparent,null,'General on mixed pallet',null,'BOX',1,'BOX','received','processed','{"inventory_control_level":"INVENTORY"}'),
 (bonded,o,j,mixedparent,null,'Bonded cargo',null,'BOX',1,'BOX','received','processed','{"inventory_control_level":"INVENTORY","wr_details":{"regulatory":{"regime":"BONDED","bond_entry":"QA"}}}');
 cr:=public.nodara_cr_create_draft(o,gen_random_uuid(),cust,k);
 r:=public.nodara_cr_receipt_review(cr,w);
 if jsonb_array_length(r->'blockers')<>0 or (select count(*) from jsonb_array_elements(r->'lines') e where (e->>'quick_possible')::boolean)<>2 then raise exception 'Readiness count wrong %',r;end if;
 if (select available from public.nodara_inventory_positions(o,cust,null,null,c))<>0 then raise exception 'Unverified open stock already available';end if;
 blocked:=false;begin perform public.nodara_cr_quick_receive_existing(cr,w,gen_random_uuid(),jsonb_build_array(jsonb_build_object('cargo_id',bonded,'physical_quantity',1,'allocate_quantity',1)),loc,true);exception when others then blocked:=true;end;if not blocked then raise exception 'Bonded bypass accepted';end if;
 blocked:=false;begin perform public.nodara_cr_quick_receive_existing(cr,w,gen_random_uuid(),jsonb_build_array(jsonb_build_object('cargo_id',mixedgeneral,'physical_quantity',1,'allocate_quantity',1)),loc,true);exception when others then blocked:=true;end;if not blocked then raise exception 'Mixed regulated handling unit bypass accepted';end if;
 blocked:=false;begin perform public.nodara_cr_quick_receive_existing(cr,w,gen_random_uuid(),jsonb_build_array(jsonb_build_object('cargo_id',held,'physical_quantity',1,'allocate_quantity',1)),loc,true);exception when others then blocked:=true;end;if not blocked then raise exception 'Hold bypass accepted';end if;
 blocked:=false;begin perform public.nodara_cr_quick_receive_existing(cr,w,gen_random_uuid(),jsonb_build_array(jsonb_build_object('cargo_id',draft,'physical_quantity',1,'allocate_quantity',1)),loc,true);exception when others then blocked:=true;end;if not blocked then raise exception 'Unfinished placeholder accepted';end if;
 blocked:=false;begin perform public.nodara_cr_quick_receive_existing(cr,w,gen_random_uuid(),jsonb_build_array(jsonb_build_object('cargo_id',c,'physical_quantity',24,'allocate_quantity',12)),loc,true);exception when others then blocked:=true;end;if not blocked then raise exception 'Physical count mismatch accepted';end if;
 lines:=jsonb_build_array(jsonb_build_object('cargo_id',c,'physical_quantity',25,'allocate_quantity',20),jsonb_build_object('cargo_id',c2,'physical_quantity',3,'allocate_quantity',2));req:=gen_random_uuid();
 r:=public.nodara_cr_quick_receive_existing(cr,w,req,lines,loc,true);
 if (r->>'positions')::int<>2 or (select status::text from public.warehouse_receipts where id=w)<>'receiving' or (select quantity_base from public.inventory_balances where organization_id=o and inventory_item_id=prod and warehouse_location_id=loc)<>25 then raise exception 'Express partial receipt not posted %',r;end if;
 if (select available from public.nodara_inventory_positions(o,cust,null,null,c))<>5 or (select available from public.nodara_inventory_positions(o,cust,null,null,c2))<>1 then raise exception 'Express balances not available';end if;
 r:=public.nodara_cr_quick_receive_existing(cr,w,req,lines,loc,true);if r->>'retried'<>'true' or (select sum(requested_quantity) from public.cargo_release_lines where cargo_release_id=cr and cargo_unit_id=c)<>20 then raise exception 'Retry duplicated reservation';end if;
 blocked:=false;begin update public.cargo_units set quantity=99 where id=c;exception when others then blocked:=true;end;if not blocked then raise exception 'Direct edit of verified quantity allowed';end if;
 blocked:=false;begin update public.jobs set customer_id=null where id=j;exception when others then blocked:=true;end;if not blocked then raise exception 'Verified stock ownership change allowed';end if;
 perform public.nodara_cr_pick_stage_all(cr,true);
 if exists(select 1 from public.cargo_release_lines where cargo_release_id=cr and (picked_quantity<>requested_quantity or staged_at is null)) then raise exception 'Batch pick/stage incomplete';end if;
 perform public.nodara_update_cargo_release_pickup(cr,null,'QA driver','QA carrier','QA vehicle','QA plate',null,true);
 sigpath:=o::text||'/cargo-releases/'||cr::text||'/signature/qa.png';execute 'reset role';insert into storage.objects(bucket_id,name,metadata) values('nodara-evidence',sigpath,'{"mimetype":"image/png","size":1}');execute 'set local role authenticated';
 perform public.nodara_capture_cargo_release_signature(cr,'QA driver','QA carrier',sigpath,'qa.png','image/png');
 perform public.confirm_cargo_release(cr);
 if (select quantity from public.cargo_units where id=c)<>5 or (select quantity_base from public.inventory_balances where organization_id=o and inventory_item_id=prod and warehouse_location_id=loc)<>5 or (select quantity from public.cargo_units where id=c2)<>1 then raise exception 'Express custody posting inaccurate';end if;
 -- Finish remaining receipt administration in normal flow, without duplicating express stock.
 insert into public.warehouse_receipt_parties(organization_id,warehouse_receipt_id,role,display_name) values(o,w,'shipper','QA'),(o,w,'consignee','QA');
 update public.cargo_units set processing_status='processed',metadata='{"inventory_control_level":"INVENTORY","editor_draft":false}',warehouse_location_id=loc where id=draft;
 perform public.nodara_complete_receiving(w,null);
 if (select sum(quantity_base) from public.inventory_balances where organization_id=o and inventory_item_id=prod)<>5 then raise exception 'WR completion double-posted verified stock';end if;
 cr2:=public.nodara_cr_create_draft(o,gen_random_uuid(),cust,k||'-NEW'); req:=gen_random_uuid();lines:=jsonb_build_array(jsonb_build_object('description','QA new freight','quantity',8,'uom','BOX','package_type','BOX'));
 r:=public.nodara_cr_quick_create(cr2,req,loc2,lines,k,true);new_wr:=(r->>'receipt_id')::uuid;
 if not exists(select 1 from public.warehouse_receipts where id=new_wr and status::text='completed' and expected_snapshot->>'express_general_receiving'='true') then raise exception 'New express WR not completed';end if;
 select cargo_unit_id into new_c from public.cargo_release_lines where cargo_release_id=cr2;
 blocked:=false;begin update public.cargo_units set quantity=99 where id=new_c;exception when others then blocked:=true;end;if not blocked then raise exception 'New verified stock unprotected';end if;
 if (select quantity from public.cargo_units where id=new_c)<>8 or (select requested_quantity from public.cargo_release_lines where cargo_release_id=cr2 and cargo_unit_id=new_c)<>8 then raise exception 'New express stock not reserved';end if;
 r:=public.nodara_cr_quick_create(cr2,req,loc2,lines,k,true);if r->>'retried'<>'true' then raise exception 'New express retry duplicated WR';end if;
 perform set_config('request.jwt.claim.sub',gen_random_uuid()::text,true);
 blocked:=false;begin perform public.nodara_cr_receipt_review(cr,w);exception when others then blocked:=true;end;if not blocked then raise exception 'Tenant readiness disclosure';end if;
 blocked:=false;begin perform public.nodara_cr_quick_create(cr2,gen_random_uuid(),loc2,lines,k,true);exception when others then blocked:=true;end;if not blocked then raise exception 'Tenant express write';end if;
 execute 'reset role';
end $qa$;
select 'PASS express: existing receipt partial verification, explicit count, hard blocks, source history, stock protection, exact allocation/picking/staging/release, later receipt completion without duplicate receipt, new WR creation and idempotency, tenant isolation (rollback)' result;
rollback;
