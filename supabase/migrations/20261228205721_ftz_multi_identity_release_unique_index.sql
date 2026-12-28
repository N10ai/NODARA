-- One release may withdraw stock from multiple originating FTZ inventory identities.
create unique index ftz_dispositions_one_active_per_cr_identity on public.ftz_dispositions(cargo_release_id,inventory_identity_id) where cargo_release_id is not null and status not in('VOID','CANCELLED');
drop index public.ftz_dispositions_one_active_per_cr;
