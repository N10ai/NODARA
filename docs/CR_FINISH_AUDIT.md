# Cargo Release operational completion — December 28, 2026

## Delivered
- Exact inventory order planning for customer release instructions: manual, pasted tables, CSV/Excel and reviewable document extraction; reusable browser-local column mappings, FIFO/FEFO, WR, SKU/part, handling unit, lot, serial and UOM constraints.
- Read-only preview, shortage and mixed-product review, explicit partial approval, stale-plan rejection, idempotent atomic reservations.
- Location-ordered picking and handling-unit scan review with explicit quantities; existing staging, verified custody, POD/signature and release posting preserved.
- Atomic repack of a fully reserved, unpicked, non-serialized general-stock line with no other active reservations, tied to inventory lineage and the actual release.
- Linked return WR, expected quantities and verification draft. Actual counted stock posts only via normal WR completion. Original release remains immutable. Expected-return cap counts noncancelled planned returns conservatively.
- Unified export/print actions for release evidence, picking sheet, staging labels and CSV; WR contextual navigation and existing operational reports retained.

## Verification
Rolled-back SQL integration tests in cr_finish_qa.sql and cr_finish_ftz_qa.sql passed against the target database: exact matching, FIFO/FEFO, nested handling units, ambiguity, overlapping demand, UOM, stale plans, explicit partial approval, retries, repacking balances, grouped picking, verified custody, linked return, actual count posting, tenant isolation and FTZ guards. Return scenario: 12 released, 5 expected back, 4 physically received; only 4 posted via WR completion. Existing FTZ release, cancellation and task flows also exercised. Anonymous execution denied for all seven new RPCs.
Node model tests for CR instructions and existing WR, FTZ, packing and operational reports passed; JavaScript syntax checks passed.

## Remaining validation and scope
Browser fixture supplied but execution blocked by missing Chromium and unavailable browser download; live authenticated UI, actual document extraction/OCR and physical printing remain pilot checks.
Repacking here is one fully allocated eligible line into new packaging; mixed-line pallets, serialized stock or regulated repack and FTZ returns require separate workflows. Returns do not create financial refunds or credit notes. Unused authorized return quantities should be reviewed manually if the actual return is smaller than expected. Staging labels are operational, not official regulatory or inventory barcode labels. Local import mappings are not synchronized among users. No paid upgrade was needed for these changes.
Existing security advisor warnings and authenticated security-definer RPC advisories require ongoing review; explicit authentication and organization scope guards are used and tenant-isolation tests passed. This is not a platform-wide penetration test or a performance certification.
