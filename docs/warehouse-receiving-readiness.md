# Warehouse Receipts — unified receiving release
2026-12-27

## Operator experience
One canonical receiving record, with Overview, Arrival, Parties, Cargo, Documents, Compliance and Activity. Overview shows a next action and blockers; Arrival keeps check-in, ID verification, unloading and signature/driver release in the same record. Templates and existing configurable workflow definitions remain intact. The former live-app receiving globals and obsolete legacy wizard were removed. New receiving preserves the incoming transport queue, reference lookup, scanning and blank WR. Existing receipts open at Overview, new ones at Arrival. Optional customs controls and operational exceptions share one section. Documents show attached records and open the document manager; PDF/label/share remain available in Documents. Register adds explicit Receiving/Completed filters and WR status.

## Integrity and fixes
- Receiving controls now have organization-scoped RLS, validated reference ownership and restricted grants.
- Transactional receiving entry scopes by organization, reuses a request ID, serializes concurrent start attempts for the same transport, and resumes an existing open WR. Creates job, receipt, reference, and transport/FTZ links atomically.
- Fixed transport linking from non-existent operational_links.link_type to relationship; target type WR matches existing journey code.
- Completion atomically verifies parties, processed cargo, root location, dock departure where a visit exists, exceptions and compliance. It requires an explicitly entered transport quantity for linked TOs, updates transport receiving status/tally and writes an event; never converts pallet counts to pieces implicitly.
- Removed an invalid extra write of warehouse_locations ID into cargo_units.current_location_id (which references a different locations table); warehouse_location_id remains the canonical location field used by the atomic movement RPC.
- Party save uses upsert instead of delete/reinsert, validates identity and surfaces errors. Multiple party/job statements are not yet atomic.
- New cargo stays draft during autosave, with serialized updates and explicit Save cargo; searchable selection selects only shown rows.
- Signature requires actual ink; no silent release when signature component unavailable. Retry after a failed release does not upload another signature within the same modal.
- Short-lived reference lookup cache is reset on opening a WR and invalidated on entity creation; WR-specific state is fetched fresh.

## Verification
- Node syntax checks passed on changed scripts.
- jsdom regression (tests/wr-unified.cjs) with synthetic rows: seven sections; dock check-in, identity check, unload start and zero tally; party upsert; filtered cargo selection; document manager action; compliance edit; duplicate click guard.
- Real database rollback tests: member CRUD and nonmember denial on receiving controls; no anonymous read; create/retry same ID; transport resume with different request keys; proper journey link; unauthorized create blocked; reject blank completion, complete an eligible synthetic WR, idempotent completion retry; linked transport tally and receipt saved together. No test receipts retained. Critical security advisor returned no issues after migrations.
- Chromium browser regression (tests/wr-unified-browser.cjs) passed using synthetic records; mobile screenshot inspected. It caught and led to fixing Select all checkbox state after rerender. Camera capture, real signing, document output, real-device interaction and authenticated live end-to-end walkthrough still require validation.
- Remaining gates: per-workspace role refinements, atomic party save, existing-record cleanup and large-register pagination, expected TO queue over large volumes, actual label/print/document roundtrip, inventory movement/release tests, and user acceptance. Do not claim all NODARA modules production-ready.
