begin;
do $test$ declare org uuid; actor uuid; cust uuid; job uuid:=gen_random_uuid(); wr uuid:=gen_random_uuid(); item uuid:=gen_random_uuid(); req uuid:=gen_random_uuid(); payload jsonb; result jsonb; again jsonb; sku text:='QA-IMPORT-'||gen_random_uuid();
begin
 select m.organization_id,m.user_id,e.id into org,actor,cust from public.organization_members m join public.entities e on e.organization_id=m.organization_id limit 1;
 perform set_config('request.jwt.claim.sub',actor::text,true); execute 'set local role authenticated';
 insert into public.jobs(id,organization_id,job_number,customer_id) values(job,org,'QA-import-'||job,cust);
 insert into public.warehouse_receipts(id,organization_id,job_id,receipt_number) values(wr,org,job,'QA-import-'||wr);
 insert into public.inventory_items(id,organization_id,owner_entity_id,sku,part_number,base_uom) values(item,org,cust,sku,'PART-'||sku,'EA');
 payload:=jsonb_build_array(
 jsonb_build_object('key','pallet1','source_row',2,'source_id','P001','package_type','PALLET','role','PACKAGING','quantity',1,'uom','PLT','description','Pallet P001','details','{}'::jsonb),
 jsonb_build_object('key','box1','parent_key','pallet1','source_row',2,'source_id','B001','package_type','BOX','role','PACKAGING','quantity',1,'uom','BOX','description','Box B001','details','{}'::jsonb),
 jsonb_build_object('key','stock1','parent_key','box1','source_row',2,'package_type','PIECE','role','INVENTORY','quantity',25,'uom','EA','gross_weight_basis','PER_UNIT','dimension_basis','LINE_TOTAL','sku',sku,'details','{"commercial":{"po":"PO-1","value":"1250","value_basis":"line"},"customs":{"hts":"851713","origin":"EC"},"notes":{"text":"Test"}}'::jsonb),
 jsonb_build_object('key','stock2','parent_key','box1','source_row',3,'package_type','PIECE','role','INVENTORY','quantity',10,'uom','EA','sku','NEW-'||sku,'part_number','NEW-PART-'||sku,'details','{"commercial":{"value":"5.5","value_basis":"unit"}}'::jsonb));
 result:=public.nodara_wr_import_cargo(wr,req,payload,'create','qa.xlsx');
 if (result->>'count')::int<>4 or (result->>'created_products')::int<>1 or (result->>'linked_inventory_lines')::int<>2 then raise exception 'Wrong result %',result;end if;
 if (select count(*) from public.cargo_units where job_id=job)<>4 then raise exception 'Incorrect imported cargo count';end if;
 if not exists(select 1 from public.cargo_units c join public.cargo_units b on b.id=c.parent_id join public.cargo_units p on p.id=b.parent_id join public.cargo_objects obj on obj.id=c.cargo_object_id where c.job_id=job and c.inventory_item_id=item and c.quantity=25 and c.gross_weight_basis='PER_UNIT' and c.dimension_basis='LINE_TOTAL' and c.metadata->'wr_details'->'commercial'->>'value_basis'='line' and obj.metadata->'wr_details'->'customs'->>'hts'='851713' and p.package_type='PALLET') then raise exception 'Imported hierarchy, details or projection missing';end if;
 again:=public.nodara_wr_import_cargo(wr,req,payload,'create','qa.xlsx');if not (again->>'retried')::boolean then raise exception 'Idempotent retry failed';end if;
 again:=public.nodara_wr_import_cargo(wr,gen_random_uuid(),payload,'one_time','qa.xlsx');if not (again->>'duplicate')::boolean then raise exception 'Duplicate protection failed';end if;
 begin perform public.nodara_wr_import_cargo(wr,gen_random_uuid(),payload||jsonb_build_array(jsonb_build_object('key','bad','parent_key','missing','source_row',5,'package_type','PIECE','role','INVENTORY','quantity',1,'uom','EA','description','bad','details','{}'::jsonb)),'match','qa.xlsx');raise exception 'Invalid parent should fail';exception when others then if sqlerrm not like '%Parent cargo ID%' then raise;end if;end;
 if (select count(*) from public.cargo_units where job_id=job)<>4 then raise exception 'Invalid import left partial rows';end if;
 execute 'reset role';
end $test$;
rollback;
