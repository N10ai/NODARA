# FTZ documentary admission import and reconciliation

The FTZ registry remains independent of physical WR/CR inventory. Import original admission quantities, not current stock snapshots. Historical withdrawals are separate transactions.

## Workflow
1. Paste Excel/CSV/TSV data or upload an XLSX/CSV file (up to 8 MB). The importer suggests the header row, detects field aliases and lets the user select a worksheet.
2. Map source columns, inspect examples and optionally retain unmapped columns as custom fields. Set shared defaults or explicitly carry down admission header fields for grouped rows. Saved organization mappings store only column identities and mapping preferences, not transaction values. Source line identities are preferred; generated sequential IDs require deliberate opt-in.
3. Review original rows, per-UOM admitted quantities, invalid rows and existing-record conflicts. Edit source cells in place. A read-only organization-scoped database preflight reports new, identical, conflicting and invalid lines. Identical records are skipped; conflicts must be corrected rather than overwritten. Final import rechecks the data atomically. The importer supports up to 1,000 lines per batch; split larger files into stable groups.
4. Inspect reconciliation with opening balance, admissions, withdrawals, separate positive/negative adjustments, closing balance, last count/date and variance. Keep unlike UOM totals separate.

## Tests and limits
- `node tests/ftz-import-workflow-model.cjs`, existing FTZ models, and `tests/ftz-book-import-dom.cjs` (jsdom).
- `tests/ftz-import-preflight-db.sql` uses a rollback-only transaction, including organization isolation.
- Historical withdrawal import, OCR/PDF extraction and mapping an actual Magaya export are not part of this change. A stock snapshot is not an admission ledger. The reports are operational review aids, not certified annual CBP filings. Validate actual configurations and historical records before relying on the register for production.
