-- Stale clients and the FTZ unlink-then-delete path must not bypass WR protections.
create or replace function public.delete_warehouse_receipt(p_wr_id uuid)
returns jsonb language plpgsql security invoker set search_path='' as $$
declare plan jsonb;
begin
 plan:=public.nodara_wr_delete_checked(p_wr_id);
 if jsonb_array_length(plan->'blockers')>0 then raise exception '%', (select string_agg(value,' ') from jsonb_array_elements_text(plan->'blockers'));end if;
 if jsonb_array_length(plan->'releases')>0 or jsonb_array_length(plan->'shipments')>0 then raise exception 'This receipt has downstream dependencies. Reload NODARA and use the Warehouse Receipts deletion review.';end if;
 return public.nodara_wr_delete_checked(p_wr_id,plan->>'receipt_number',plan);
end $$;
revoke all on function public.delete_warehouse_receipt(uuid) from public,anon;
grant execute on function public.delete_warehouse_receipt(uuid) to authenticated;