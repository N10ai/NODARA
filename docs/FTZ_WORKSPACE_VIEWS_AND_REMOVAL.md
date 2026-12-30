# FTZ workspace views and removal

Use **FTZ register** for documentary regulatory inventory with no WR requirement. Admission groups, detailed lines, SKU balances, movement ledger, reports, review and removed records are different views of the same documentary data. Opening an admission scopes merchandise, ledger and report to that admission. Manual entry allows several lines in one admission; customs fields are optional and collapsed. Bulk imports remain available.

Use **Warehouse-linked admissions** for the original physical receiving, case documentation, tally-in, requests, work reports, audit history, inventory posting and physical withdrawal workflows. Their physical ledger and reports are not combined with the documentary register; no duplicate physical movement is created. Fully integrating and reconciling the two streams is a later migration, not a blind summation.

## Safe removal
- Documentary: confirm exact admission number and reason. Remove all active lines within one admission atomically, leaving all original line IDs, movement and edit history intact. Active reports exclude removed lines; the Removed view allows review/restore. Reimport the same admission number if starting a fresh test version. Restore is refused while an active version uses the same number. Archived lines reject new movements or edits.
- Warehouse-linked: confirm admission number and reason. Remove the case from the active register only; posted physical inventory, WRs, documents, requests, links and audits survive. Restore brings the original case back. Physical stock/reporting is deliberately unchanged, and the original internal admission number is reserved. This avoids falsely treating actual stock as withdrawn. No actual user records were removed during implementation.
- This is reversible administrative removal, not a regulatory void or an unrestricted destructive database delete. Use normal recorded corrections/reversals to reconcile actual posted inventory.

## Verification
- Live authenticated rollback-only tests validated grouped admissions and movements, archival exclusion from active balances, preserved movements, restoration, and legacy case archive/restore.
- Existing spreadsheet models and JS syntax checks passed. Browser smoke tests were updated; the execution environment lacks a working Chromium binary, so signed-in interactive behavior still needs a real browser pass.

The proposed stricter permanent purge of empty test drafts is **not deployed**: database approval expired. Do not expose a purge button until the guarded migration is approved and verified. The reversible Remove action is deployed behavior.
