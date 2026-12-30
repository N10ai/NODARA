# FTZ documentary control register

Open Customs & Compliance → FTZ → Control register. This is a **separate working documentary ledger**, not the WR-linked operational inventory or a submission to CBP. Never combine its balances with operational FTZ inventory without a reconciliation and migration design.

## Daily use

* Import admissions from a structured CSV, TSV, clipboard or XLSX. Select headers and map fields; one admission’s date, number, customer, site, status and UOM can be filled once. Keep source IDs stable. The template provides available columns.
* Each row is an original admitted merchandise quantity (not a current on-hand snapshot). Repeating an identical admission/line skips it. A changed row conflicts atomically; review the record rather than overwriting its original quantity. Multiple lines need stable line IDs or an explicit generated row-order ID.
* Missing customs and customer fields are permitted and flagged for review. Edit descriptive and commercial information on a line; changes are audited. Date, admission/line identity, quantity and UOM are preserved.
* Record withdrawals, positive/negative adjustments (reason required), and external counts (observation only) against specific lines. References are required; movements cannot predate their admission or produce a negative end-of-day balance at any point.
* Run a period report with search and open-balance filter. Opening, admissions, withdrawals, adjustments and closing are computed per UOM. Latest count variance compares the count to documentary end-of-day quantity on count date. Counts do not themselves change balances. Export balance/detail and movement CSVs; movement CSV includes admissions and observations.
* Enter historical withdrawals before treating an imported admission as a current balance. Do not import on-hand snapshots as original admission quantities.

## Known limitations and next steps

No real Magaya sample has been supplied; header aliases are generic. PDF or scanned form extraction, original document storage, withdrawal file mapping, bulk historical movement import, and linkage to physical WR inventory are not implemented here. Original imported filename is stored only as provenance, not a file attachment. Validate date conventions, IDs, line quantities, value conventions, document requirements and actual Magaya output with the operator. CSV reports are working records—not certified annual filings or proof that legal obligations are satisfied. Report values are period-based; metadata shows the current revised information and the line history records changes; do not use as a signed immutable period-close snapshot. No external CBP claims or submissions are made.

## Verification

* Node model tests: mapping, stable IDs, missing information, invalid dates/quantities, leading zeros, metadata, spreadsheet formula protection.
* Live database rollback-only test: new import, identical reimport, withdrawal, count, rejection of overdraw on backdated withdrawal, audited line edit, opening/closing and count variance. No test data preserved.
* Live permissions checked: RLS on all three new tables, no anonymous read, no authenticated delete.
* Playwright browser smoke test included. Local Chromium executable was missing, and download blocked; a real signed-in end-to-end browser run is still needed.
