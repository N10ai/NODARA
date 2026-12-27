# NODARA production audit — December 27, 2026

## Phase 1: measured bottleneck and first release
- 9,609 stored mail records, 8,173 unreviewed messages representing 3,401 conversations; 1,256 trash messages.
- Full email JSON totaled 123.11 MiB before transport compression (106.18 MiB body text alone). The old UI requested every message in sequential batches of 500, alongside core tasks, on each inbox reload.
- Postgres statement statistics showed 293 calls to the full mail page query averaging 1,204 ms server execution per call. This is not a browser wall-clock measurement.
- Mail occupies approximately 45 MiB of physical database storage, so the initial bottleneck is data access and payload, not database capacity.
- New read-only, invoker/RLS-preserving RPCs provide a compact index, exact unreviewed conversation count, and full-body search IDs. The existing mailbox index is ~6.07 MiB uncompressed (about 95% smaller); the task board only requests linked message summaries (8 at audit time), never the archive. Full thread contents are retrieved on demand. No mail is deleted or altered.
- Email and Trash display up to 75 additional conversations per click; bulk select explicitly applies to displayed conversations. Search still checks full stored email contents.
- Manual task creation no longer waits for mail; mailbox selection loads summaries on demand. Repeated workspace bootstrap calls are coalesced and cached for 30 seconds, scoped to the current authenticated user.
- New backend migration already applied to NODARA. The database's migration record is 20261227193226. Tested the RPCs under actual member and nonmember JWT contexts (member 9,609 records / 3,401 conversations; outsider 0 / 0); anonymous EXECUTE is denied. Frontend test uses a synthetic mailbox; no live email was sent and no customer records were modified.
- GitHub PR #103 merged; Pages deployment run 52160914794 succeeded and the public HTML serves the new versioned application assets. This is an initial performance release, not a declaration of production readiness. The email list still downloads a compact organization-wide index when entering Emails/Trash, so server-paginated thread lists and incremental refresh remain priority work for larger archives.

## Security findings requiring separate review
Supabase flagged: 1 public table with RLS disabled (`receiving_controls`), 3 definer views (`ftz_admission_grid`, `ftz_inventory_balance`, `warehouse_receiving_visibility`), 77 anon-executable privileged functions, 125 authenticated-executable privileged functions, 20 mutable function search paths, 30 RLS init-plan findings, 29 overlapping permissive policy findings, 278 missing foreign-key index findings, and 2 duplicate index findings. These are advisor findings, not proof of exploitation. Some public RPCs are intentional (onboarding links), so do not blanket-revoke executable functions.

Proposed receiving-controls change (not deployed; policy approval requested): enable RLS and add SELECT/INSERT/UPDATE/DELETE policies scoped to organization membership and verify receipt/cargo IDs belong to the same organization. Do not enable RLS without policies because legitimate receiving could fail.

**Deployed security fix:** the three operational views now use `security_invoker=true`; anonymous/public access was revoked and authenticated SELECT retained. A pre-change outsider test returned two warehouse receiving records; the new views returned zero. Post-change authenticated member counts were unchanged (3 admission rows, 0 inventory balances, 2 receiving records); nonmember returned zero across all three. Supabase migration `20261227193852_secure_operational_read_views.sql` is deployed and recorded in the repository. The follow-up critical security advisor now reports only the remaining `receiving_controls` RLS issue. Remaining function/role, policy and index findings require individual review.

## Next release sequence and acceptance gates
| Module | Verification and polish |
|---|---|
| Mail & inbox | Server-side cursor pagination for threads; targeted updates on changed rows; resilient Gmail sync and reply worker; exact unread totals; no duplicate messages or replies; responsive mobile review. |
| Shared shell | 69 module script tags, 59 stylesheets at startup. Consolidate duplicate side-effect modules, lazy-load by route where verified, pin libraries and add a real build pipeline. Measure cold/warm start, navigation and API request counts. |
| Warehouse receipt | One canonical record editor, receive/check-in against expected cargo, hierarchy/units, photos, documents, labels, location, discrepancy, atomic save and reload. Test multiple cargo hierarchies, no double-create. |
| Cargo releases | Reserve actual inventory, validate quantity, partial release, pick/confirm/POD, rollback on error, prevent duplicate movement and negative stock. |
| Inventory | Reconcile custody, quantity, dimensional and unit conversions, movements, holds and availability; verify ledger consistency and server-side search. |
| FTZ | Validate 214 admission/expected cargo, reconciliation, status, identities, ledger balances, disposition/withdrawals and audit history; do not change compliance-sensitive values without authorization. |
| Transport & shipments | Canonical independent records and links, reference/party lookup, air/ocean/ground modes, bookings, operational milestones, dispatch/stop and handoffs. Test cross-module save and reload. |
| Consolidations | Source cargo allocation, master/house links, readiness and loading, dimensions, duplicate booking prevention. |
| Customers/Entities | Accurate contacts and addresses, permission-separated profiles and onboarding/signatures; no duplicate customers; verify account access. |
| Documents | Durable private storage, upload and recover, templates/PDF, scanning, linkage and permissions; verify attachment limits and downloads. |
| Pricing & billing | Quote-to-operation handoff, cost/sell rates, charge creation, currency and units, invoice/credit and payment allocations, no duplicate invoices. |
| Settings & access | Owner/member/outsider authorization, invite and account lifecycle, audit log, backup/restore rehearsal, monitoring. |

Production gates for every module: no data loss, explicit saved/error feedback, cross-user isolation, duplicate submit prevention, correct transitions and totals, desktop/mobile smoke tests, and a rollback path. Target under 2 seconds for common warm module loads on a normal office connection, with p95 measured rather than assumed.

Infrastructure: Supabase organization was Free at audit time; upgrade to Pro for production backup and egress headroom, not as a substitute for query improvements. Pro billing is organization-wide, so both current projects affect total spend. No subscription change was made.
