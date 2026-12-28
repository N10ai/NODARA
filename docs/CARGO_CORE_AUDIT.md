# Cargo Core — Inventory & regulatory foundation

## Findings at the start of this audit

- Physical cargo, product master, general inventory balances and FTZ ledger already existed, but the receiving path did not populate the general inventory balance/history consistently.
- There were 28 physical cargo rows and seven product records, zero general inventory balance/history rows, and zero FTZ ledger postings at the time of inspection. Do not interpret historical cargo or admission records as proof of posted stock.
- The old stock search loaded a capped set of physical cargo records and could present packaging, unreceived cargo and holds as allocatable inventory.
- The legacy inventory history policy was not scoped to the organization.

## Solution

- Keep the physical cargo tree and existing product and FTZ records. Inventory control is an explicitly selected stock level, independent of physical packaging; ambiguous hierarchy is held for review.
- Scope stock queries to the active organization, customer, product and UOM. Resolve inherited location/hold, receipt age, active CR reservations, lot/expiry, regulatory flags and real FTZ ledger linkage.
- Use a paginated, indexed read model with counts and per-UOM totals. FIFO and FEFO pick planning is advisory, not a reservation; FIFO uses original receipt date and FEFO uses recorded expiry, then FIFO. No mixing owners or incompatible base units.
- On completion of new receipts, atomically post eligible processed stock to the existing balance cache and record an idempotent receipt event. Release validates the physical line, owner, UOM, holds, location, available quantity and FTZ authorization; released quantities and history update in the same transaction.
- Receipt- and line-level fields record stock dates/condition/storage and declared FTZ/bonded attributes. These are not copied back to the reusable product master. Legal admission/posting and authorization are separate from declared data.
- Block general split, repack, adjustments and cycle-count quantity mutations for regulated/unposted stock. Preserve lot, original receipt and expiry on general split/repack; invalidate measurements that need re-verification.
- Restrict inventory history RLS to organization members.

## Verification

The synthetic SQL fixture in supabase/tests/cargo_core_inventory_qa.sql uses temporary rows in a transaction and rolls back. It verifies receipt/retry, balance and event counts, parent-location inheritance, owner/unit separation, holds, bonded segregation, FIFO/FEFO, release allocation and audit, split/repack lineage and regulated adjustment rejection. Spreadsheet and packing model regression tests passed.

## Deliberately not automatic

Existing balances, admission identities, historical FTZ ledger data and records were not reconstructed or silently changed. Reconciliation is required before old stock is eligible. Pick plans do not reserve stock; CR allocation is a separate validated operation. Bonded and FTZ stock is not included in ordinary pick plans; posted FTZ stock uses the existing authorization flow. Bonded movement/discharge, FTZ-specific manipulations and traceability of historical ledger adjustments need a separate tested workflow; this is not a certification of regulatory compliance. Full production load and all legacy edit/move paths still require end-to-end testing.

Browser fixture tests also passed the WR receiving, packing, batch operations, shared SKU defaults, imports (CSV/Excel), documents, deletion preview, mobile layout and 1,201-line pagination; the inventory browser fixture passed strategy selection, shortage planning, regulatory views, source receipt, part creation and mobile sizing. The general inventory move path is restricted to general stock and a general warehouse location. Release creation derives its organization from the selected cargo and verifies membership rather than using the first membership.
Final SQL fixture also verifies atomic location movement and balance reconciliation, including rejection of a generic move containing bonded stock. Shared balance keys must cover the combined completed physical stock, not merely each line separately.
The final QA fixture includes one-time stock without a product master: receipt completion posts an audit event, and the checked hard-delete preview blocks removal of that posted receipt. Draft/unposted receipt deletion remains available under the existing dependency checks. Inventory actions now show receipt/release events, suppress incompatible regulated-stock actions, and send the selected customer-owned position to release creation.
