CREATE OR REPLACE FUNCTION public.nodara_wr_shared_details(p_details jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 IMMUTABLE
 SET search_path TO ''
AS $function$
declare d jsonb:=coalesce(p_details,'{}'::jsonb); result jsonb:='{}'::jsonb; g text; k text; v jsonb; group_result jsonb; groups jsonb:='{"commercial":["po","so","invoice","value","currency","value_basis"],"customs":["hts","origin","manufacturer","entry","inbond","admission","zone_status","customs_notes"],"export":["schedule_b","itn","eccn","license","export_notes"],"hazmat":["un","shipping_name","class","packing_group","emergency_phone","dg_notes"],"stock":["manufactured_on","expires_on","supplier_lot","condition","storage_instructions","temperature_min","temperature_max","temperature_unit","inventory_reference"],"regulatory":["regime","bond_entry","admission_line","inbond_type","origin_port","destination_port","bond_carrier","control_reference","control_due_on","customs_value","customs_currency","control_notes"],"notes":["text"]}'::jsonb;
begin
 if jsonb_typeof(d)<>'object' or octet_length(d::text)>16000 then raise exception 'Invalid shared cargo details';end if;
 for g in select jsonb_object_keys(groups) loop
  if not d?g then continue;end if;
  if jsonb_typeof(d->g)<>'object' then raise exception 'Invalid cargo detail group';end if;
  group_result:='{}'::jsonb;
  for k in select jsonb_array_elements_text(groups->g) loop
    v:=d->g->k;
    if v is null or v='null'::jsonb or v='""'::jsonb then continue;end if;
    if jsonb_typeof(v) not in ('string','number') or length(v#>>'{}')>2000 then raise exception 'Invalid or oversized cargo detail';end if;
    if g='commercial' and k='value' then
      if (v#>>'{}') !~ '^[0-9]+(\.[0-9]+)?$' or (v#>>'{}')::numeric>1000000000000 then raise exception 'Declared unit value must be a valid nonnegative amount';end if;
    end if;
    if (g='stock' and k in ('manufactured_on','expires_on')) or (g='regulatory' and k='control_due_on') then
      if public.nodara_stock_iso_date(v#>>'{}') is null then raise exception 'Invalid inventory/control date (use YYYY-MM-DD)';end if;
    end if;
    if g='regulatory' and k='regime' and (v#>>'{}') not in ('UNSPECIFIED','DOMESTIC','FTZ','BONDED','IN_BOND','CUSTOMS_HOLD','REGULATORY_REVIEW') then raise exception 'Invalid cargo control regime';end if;
    if g='stock' and k='condition' and (v#>>'{}') not in ('GOOD','DAMAGED','QUARANTINE','QC_HOLD') then raise exception 'Invalid cargo condition';end if;
    if g='stock' and k='temperature_unit' and (v#>>'{}') not in ('C','F') then raise exception 'Invalid temperature unit';end if;
    if g='regulatory' and k='customs_value' then
      if (v#>>'{}') !~ '^[0-9]+(\.[0-9]+)?$' or (v#>>'{}')::numeric>1000000000000 then raise exception 'Invalid customs value';end if;
    end if;
    if k<>'value_basis' then group_result:=group_result||jsonb_build_object(k,v);end if;
  end loop;
  if g='commercial' and group_result?'value' then group_result:=group_result||'{"value_basis":"unit"}'::jsonb;end if;
  if group_result<>'{}'::jsonb then result:=result||jsonb_build_object(g,group_result);end if;
 end loop;
 if public.nodara_stock_iso_date(result#>>'{stock,expires_on}') < public.nodara_stock_iso_date(result#>>'{stock,manufactured_on}') then raise exception 'Expiration precedes manufacture date';end if;
 return result;
end $function$;


