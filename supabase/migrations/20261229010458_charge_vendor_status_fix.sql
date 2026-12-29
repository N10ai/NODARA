-- Use the allowed vendor workflow statuses. Internal work does not await vendor bills.
CREATE OR REPLACE FUNCTION public.nodara_realize_charge(p_transaction_id uuid, p_service_id uuid, p_quantity numeric, p_unit text, p_sell_rate numeric DEFAULT NULL::numeric, p_currency text DEFAULT 'USD'::text, p_billing_rule_id uuid DEFAULT NULL::uuid, p_calculation_snapshot_id uuid DEFAULT NULL::uuid, p_description text DEFAULT NULL::text, p_customer_id uuid DEFAULT NULL::uuid, p_vendor_id uuid DEFAULT NULL::uuid, p_provenance jsonb DEFAULT '{}'::jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare tx public.transactions%rowtype; br public.service_agreement_billing_rules%rowtype; q numeric:=coalesce(p_quantity,0); rate numeric:=p_sell_rate; unitv text:=upper(p_unit); curr text:=upper(coalesce(p_currency,'USD')); amount numeric; cid uuid; qs text:='MANUAL';
begin
 select * into tx from public.transactions where id=p_transaction_id; if tx.id is null then raise exception 'Transaction not found'; end if;
 if auth.uid() is not null and not public.nodara_is_org_member(tx.organization_id) then raise exception 'Workspace access denied'; end if;
 if q<0 then raise exception 'Charge quantity cannot be negative'; end if;
 if not exists(select 1 from public.service_catalog s where s.id=p_service_id and s.organization_id=tx.organization_id) then raise exception 'Service not found in workspace'; end if;
 if p_billing_rule_id is not null then select * into br from public.service_agreement_billing_rules where id=p_billing_rule_id and organization_id=tx.organization_id and active; if br.id is null then raise exception 'Billing rule not found or inactive'; end if; rate:=coalesce(rate,br.rate); unitv:=upper(coalesce(br.unit,unitv)); curr:=upper(coalesce(br.currency,curr)); qs:='BILLING_RULE'; end if;
 if rate is null then raise exception 'Sell rate is required'; end if;
 amount:=q*rate; if br.id is not null then if br.minimum_charge is not null then amount:=greatest(amount,br.minimum_charge); end if; if br.maximum_charge is not null then amount:=least(amount,br.maximum_charge); end if; end if;
 insert into public.operational_charges(organization_id,transaction_id,customer_id,vendor_id,service_id,source_type,source_id,source_event,description,quantity,unit,sell_rate,sell_amount,currency,rate_source,rate_source_id,billing_rule_id,calculation_snapshot_id,quantity_source,quantity_snapshot,billing_status,vendor_status,provenance,created_by,metadata)
 values(tx.organization_id,tx.id,p_customer_id,p_vendor_id,p_service_id,tx.transaction_type,tx.domain_record_id,'REALIZED',coalesce(p_description,br.rule_code,'Operational charge'),q,unitv,rate,round(amount,2),curr,case when br.id is null then 'MANUAL' else 'SERVICE_AGREEMENT' end,coalesce(br.id,p_billing_rule_id),br.id,p_calculation_snapshot_id,case when p_calculation_snapshot_id is not null then 'CALCULATION' else qs end,jsonb_build_object('quantity',q,'unit',unitv,'calculation_snapshot_id',p_calculation_snapshot_id,'billing_rule_id',br.id),'UNBILLED',case when p_vendor_id is null then 'NOT_REQUIRED' else 'AWAITING_BILL' end,coalesce(p_provenance,'{}'::jsonb),auth.uid(),jsonb_build_object('minimum_charge',br.minimum_charge,'maximum_charge',br.maximum_charge)) returning id into cid;
 perform public.nodara_record_activity(tx.id,'CHARGE_REALIZED','BILLING',coalesce(p_description,br.rule_code,'Operational charge'),jsonb_build_object('charge_id',cid,'quantity',q,'unit',unitv,'rate',rate,'amount',round(amount,2),'currency',curr,'billing_rule_id',br.id,'calculation_snapshot_id',p_calculation_snapshot_id),coalesce(p_provenance,'{}'::jsonb),null); return cid;
end $function$
;
