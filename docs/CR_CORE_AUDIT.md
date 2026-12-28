# Cargo Releases — verified custody workflow (2026-12-28)

## Scope and findings
- The prior release UI exposed preparation gates, but direct calls could bypass them. Release/line/evidence policies were permissive and a legacy reset/delete function could reverse released stock without a compensating ledger.
- Replaced the active CR workspace with a canonical register and detail tabs: Overview, Cargo, Picking, Check-in, Release, POD, Documents, Activity. The register is paginated; allocation uses existing inventory positions and FIFO/FEFO sorting, not a second stock database.
- The database is authoritative: reservations, staged picked quantities, verified pickup and signature, FTZ authorization, posting and POD are checked on the server. Pick events can be reversed with a reason. Cancelling an unposted release frees reservations but preserves history and requires confirmation of return to stock where picked. Only an empty unlinked draft can be deleted. A posted release requires a controlled return/correction workflow, not a delete.
- FTZ posting remains tied to original identities/admissions, including mixed-admission releases. The operational print copy is not a CBP filing, and authorization is recorded after verification outside NODARA.
- Follow-up tasks use the existing Operations Inbox request and transaction link; no parallel task store. Manual contextual creation supports a team member, next action and deadline.
- Removed eager Inbox fast-module loading at startup; deferred push initialization, bounded reminders retry, and restricted off-Inbox task polling to a bounded due-task query. This is not a full mail-sync performance audit or a measured speed guarantee.
- Tightened tenant access and CR evidence path access, removed unsafe legacy write paths, and made number previews authenticated only.

## Verification
- Supabase migration dry run and post-apply rollback-only regression: FTZ receiving and reconciliation, allocation, pick exception/reversal, over-pick, staging, check-in, signature/evidence, idempotent release/POD, cancellation and reservation return, cross-tenant reads, linked-task retry, paging, multi-admission FTZ depletion, immutable posted history.
- Desktop/mobile Chromium fixture: follow-up task, stock selection, allocation, picking, staging, check-in, signature callback, release and POD. Browser fixtures use mocked backend; the SQL test independently exercises the real database. Storage object metadata in SQL tests is synthetic; physical signature/POD file upload, scanner hardware and printer need a pilot test.
- WR spreadsheet/packing and FTZ spreadsheet/desktop/mobile browser regressions passed.

## Remaining production work
- Do not treat the whole platform as security-certified: remaining Supabase advisories concern other modules, mutable search paths, broader RPC permissions and authentication configuration. Review before onboarding external tenants.
- Controlled post-release returns/corrections, separate pack/repack UI, CR bulk spreadsheet workflows, role-specific approval rules, task templates/automation, TO and shipment integration, and full mail sync profiling remain future milestones. No paid plan change was necessary to implement this release.
