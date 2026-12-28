create or replace function public.nodara_ftz_reconcile_admission(p_admission_id uuid)
returns jsonb language plpgsql security definer set search_path='' as $$
declare a public.ftz_admissions%rowtype;n int;v_expected int;v_received int;v_open int;
begin
 select * into a from public.ftz_admissions where id=p_admission_id for update;
 if not found or auth.uid() is null or not public.nodara_is_org_member(a.organization_id) then raise exception 'Admission access denied';end if;
 if a.admission_status in ('CLOSED','CANCELLED') or exists(select 1 from public.ftz_inventory_ledger where admission_id=a.id) then raise exception 'Posted or cancelled admissions are locked';end if;
 select count(*) into n from public.ftz_admission_receipts where admission_id=a.id;
 if n=0 then raise exception 'Link completed warehouse receipts first';end if;
 if exists(select 1 from public.ftz_admission_receipts ar join public.warehouse_receipts w on w.id=ar.warehouse_receipt_id where ar.admission_id=a.id and w.status::text<>'completed') then raise exception 'Complete all linked warehouse receipts before final tally-in';end if;
 if exists(select 1 from public.ftz_admission_receipts ar join public.ftz_admission_receipts other on other.warehouse_receipt_id=ar.warehouse_receipt_id and other.admission_id<>a.id join public.ftz_admissions oa on oa.id=other.admission_id where ar.admission_id=a.id and oa.admission_status<>'CANCELLED') then raise exception 'A receipt belongs to multiple admissions. Allocate separate receipts first.';end if;
 select count(*) into v_expected from public.ftz_expected_cargo where admission_id=a.id;
 if v_expected=0 then raise exception 'Add documented expected inventory first';end if;
 if exists(select 1 from public.ftz_expected_cargo e where e.admission_id=a.id and (e.quantity<=0 or e.quantity::text in ('NaN','Infinity','-Infinity') or nullif(btrim(e.uom),'') is null or (nullif(btrim(e.part_number),'') is null and nullif(btrim(e.description),'') is null))) then raise exception 'Correct invalid expected cargo quantities, references or units';end if;
 if exists(select 1 from public.nodara_ftz_actual_cargo(a.id) p where not p.eligible) then raise exception 'A linked receipt has an ambiguous inventory level, owner, unit or processing state. Review Cargo in the WR.';end if;
 -- Do not guess which customs line is represented by interchangeable quantities.
 if exists(select 1 from public.ftz_expected_cargo e where e.admission_id=a.id group by public.nodara_ftz_match_key(e.part_number,e.description,e.uom) having bool_or(nullif(e.metadata->>'lot_number','') is null) and bool_or(nullif(e.metadata->>'lot_number','') is not null)) then raise exception 'A product/UOM has both specified and unspecified lots. Complete the lot information first.';end if;
 if exists(select 1 from public.ftz_expected_cargo e where e.admission_id=a.id group by public.nodara_ftz_match_key(e.part_number,e.description,e.uom),upper(trim(coalesce(e.metadata->>'lot_number',''))) having count(distinct jsonb_build_array(e.metadata->>'hts',e.metadata->>'origin',e.metadata->>'manufacturer_id',e.metadata->>'unit_value',e.metadata->>'currency'))>1) then raise exception 'Same part/UOM/lot has different customs classifications or values. Distinguish the lots or separate the admission.';end if;
 if exists(select 1 from public.ftz_expected_cargo e join public.nodara_ftz_actual_cargo(a.id) p on public.nodara_ftz_match_key(e.part_number,e.description,e.uom)=public.nodara_ftz_match_key(p.part_number,p.description,p.uom) and (nullif(e.metadata->>'lot_number','') is null or upper(btrim(e.metadata->>'lot_number'))=upper(btrim(p.lot_number))) where e.admission_id=a.id and ((nullif(e.metadata->>'hts','') is not null and nullif(p.hts,'') is not null and upper(e.metadata->>'hts')<>upper(p.hts)) or (nullif(e.metadata->>'origin','') is not null and nullif(p.origin,'') is not null and upper(e.metadata->>'origin')<>upper(p.origin)))) then raise exception 'Expected and received tariff/origin data disagree; verify the documents before matching';end if;
 if exists(select 1 from public.ftz_admission_reconciliation where admission_id=a.id) then
  perform public.nodara_ftz_record_event(a.id,'RECONCILIATION_REPLACED','Tally recomputed','Previous exception resolutions are retained in the activity trail','ADMISSION',a.id,jsonb_build_object('previous_exceptions',(select coalesce(jsonb_agg(jsonb_build_object('id',r.id,'variance',r.variance_quantity,'resolution',r.resolution_status,'note',r.resolution_note,'expected_id',r.expected_cargo_id,'cargo_id',r.cargo_object_id)),'[]') from public.ftz_admission_reconciliation r where r.admission_id=a.id and r.variance_quantity<>0)));
 end if;
 delete from public.ftz_admission_reconciliation where admission_id=a.id;
 with ex0 as materialized (
  select e.*,public.nodara_ftz_match_key(e.part_number,e.description,e.uom) pk,upper(trim(coalesce(e.metadata->>'lot_number',''))) lot from public.ftz_expected_cargo e where e.admission_id=a.id
 ),ex as (
  select ex0.*,sum(quantity) over(partition by pk,lot order by line_no,id rows unbounded preceding) hi from ex0
 ),ac0 as materialized (
  select p.*,public.nodara_ftz_match_key(p.part_number,p.description,p.uom) pk,
   case when exists(select 1 from ex0 e where e.pk=public.nodara_ftz_match_key(p.part_number,p.description,p.uom) and e.lot<>'') then upper(trim(coalesce(p.lot_number,''))) else '' end lot
  from public.nodara_ftz_actual_cargo(a.id) p where p.eligible
 ),ac as (
  select ac0.*,sum(quantity) over(partition by pk,lot order by receipt_number,cargo_id rows unbounded preceding) hi from ac0
 ), matches as materialized (
  select e.id eid,c.cargo_object_id cid,upper(trim(e.uom)) uom,least(e.hi,c.hi)-greatest(e.hi-e.quantity,c.hi-c.quantity) qty
  from ex e join ac c on c.pk=e.pk and c.lot=e.lot and e.hi>c.hi-c.quantity and c.hi>e.hi-e.quantity
 ), exp_left as (
  select e.id eid,upper(trim(e.uom)) uom,e.quantity-coalesce((select sum(m.qty) from matches m where m.eid=e.id),0) qty from ex e
 ),act_left as (
  select c.cargo_object_id cid,c.uom,c.quantity-coalesce((select sum(m.qty) from matches m where m.cid=c.cargo_object_id),0) qty from ac c
 )
 insert into public.ftz_admission_reconciliation(organization_id,admission_id,expected_cargo_id,cargo_object_id,quantity_uom,expected_quantity,received_quantity,resolution_status,match_method,match_confidence,variance_type)
 select a.organization_id,a.id,eid,cid,uom,qty,qty,'MATCHED','EXACT_PART_OR_DESCRIPTION_UOM_LOT',100,'NONE' from matches where qty>0
 union all select a.organization_id,a.id,eid,null,uom,qty,0,'OPEN','UNMATCHED_EXPECTED',0,'SHORT' from exp_left where qty>0
 union all select a.organization_id,a.id,null,cid,uom,0,qty,'OPEN','UNEXPECTED_ACTUAL',0,'UNEXPECTED' from act_left where qty>0;
 select count(distinct cargo_object_id),count(*) filter(where resolution_status='OPEN') into v_received,v_open from public.ftz_admission_reconciliation where admission_id=a.id;
 update public.ftz_admissions set admission_status=case when v_open=0 then 'RECONCILING' else 'SUSPENSE' end,updated_at=now(),updated_by=auth.uid() where id=a.id;
 perform public.nodara_ftz_record_event(a.id,'RECONCILIATION_RUN','Quantity-based tally-in',v_open||' open variance(s)','ADMISSION',a.id,jsonb_build_object('expected_lines',v_expected,'physical_lines',v_received,'open_variances',v_open,'method','EXACT_QUANTITY_V2'));
 return jsonb_build_object('linked_receipts',n,'expected_lines',v_expected,'received_lines',v_received,'open_variances',v_open);
end $$;
revoke all on function public.nodara_ftz_reconcile_admission(uuid) from public,anon;
grant execute on function public.nodara_ftz_reconcile_admission(uuid) to authenticated;


