-- Restrict legacy inventory history to its owning workspace.
alter policy inventory_transactions_authenticated on public.inventory_transactions using (public.is_org_member(organization_id)) with check (public.is_org_member(organization_id));
