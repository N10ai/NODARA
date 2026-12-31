# Historical withdrawal import

FTZ Registry → Withdrawals → Import withdrawals. Available from the main registry or an active admission case. This uses the independent documentary register; no WR, CR or domestic stock is created or altered.

## Steps
1. Import original admission quantities first. Paste a table or upload CSV/TSV/XLSX (8 MB, 1–1,000 lines). Use a stable original withdrawal number for each actual transaction; include every merchandise line of that transaction in the same batch. The importer does not treat a current balance snapshot as a withdrawal.
2. Map the withdrawal number/date, admission number, quantity and original inventory UOM. Match by exact admission line ID, or a unique SKU, UIN or lot in the named admission. Identifiers and units are exact; no FIFO inference, UOM conversion or fuzzy matching. Use optional shared defaults and explicit grouped withdrawal-header fill-down. Saved column mapping profiles belong to the organization and store no cargo values.
3. Review errors, ambiguous matches, existing posted transactions, and projected closing/minimum historical balance per matched admission line. Choose the actual admission line or correct the source row without re-uploading. Missing identifiers or ambiguity never silently allocates a withdrawal. Original line quantities and units stay unchanged.
4. Confirm the matched lines and post. The server locks the organization and matched lines, rechecks the complete batch, and uses the existing withdrawal posting function. Every posted line has its own immutable ledger movement, transaction and merchandise snapshot; the transaction stores source file provenance. Import is all-or-nothing. An exact full repeat is skipped, but a changed or incomplete previously posted transaction is flagged. Inspect the result in Withdrawals and the period Reports reconciliation. Existing report and document actions remain available.

## Testing
- `node tests/ftz-withdrawal-import-model.cjs` and `tests/ftz-withdrawal-import-dom.cjs` cover mapping, grouped fields, row correction, ambiguity, projected balance, confirmation, stale preflight recovery.
- `tests/ftz-withdrawal-import-db.sql` is rollback-only; checks tenant isolation, immutable posted event links, provenance, exact repeats, changed/partial repeats, UOM, ambiguity, dates, historical/cumulative negative balances, atomic failure and legacy ledger reference.
- `tests/ftz-withdrawal-import-scale-db.sql` is rollback-only; on the live database the synthetic 1,000-line preview improved from about 21 seconds to 0.24–0.31 seconds with exact line IDs and about 0.49 seconds with unique SKU matches; the 1,000-line posting took about 1.34 seconds in that test. These are database timings, not an end-user SLA; actual network and data shape may differ.

## Limits
- No automatic reconstruction of missing admissions, no bulk physical warehouse count from this workflow, no filing with CBP, no historical adjustment import.
- Identical transaction detection depends on stable withdrawal number + complete line set + metadata. A manual legacy movement with the same generated withdrawal reference is flagged, but differing identifiers cannot be reliably deduplicated. Review source history before migration.
- Real Magaya files, full signed-in deployed browser UX and annual reconciliation acceptance remain to be validated with actual sample data.
