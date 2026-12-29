# Warehouse receiving and grouped allocation audit

## Operational rules
- Finalize the cargo line and assign an active, pick-enabled general warehouse location. This confirms physical receipt for ordinary stock even if the WR's administrative workflow remains open. The root location is inherited by contents. Reconfirming an existing location can post new processed contents.
- Posting and allocation are atomic and idempotent. Old located, processed general stock can be posted when it is reserved. Drafts, unresolved controls, operational holds, unavailable quantities, conflicting product master UOM/owner, and FTZ/bonded/customs stock are not bypassed.
- When receiving leaf cargo, a product-master match remains the inventory identity; otherwise a finalized leaf is an inventory position. Ordinary parent packaging is inferred when contents are added, not counted as additional stock. Advanced sealed-package control is still available. Do not silently convert posted inventory into packaging.
- The CR allocator loads receipt groups first (25 at a time), then line pages (50 at a time). Search by receipt, part/SKU, customer, and related identifiers; expand by product or handling unit; reserve partial quantities across eligible matching positions, using ordered receipt/lot stock. Quantities remain separated by UOM. Bulk selection is bounded.
- WR, CR, and shared transaction cargo tables use consistent measurements and configurable columns saved in the local browser per table. Gross weight, dimensions, volume, air volumetric and chargeable weight share a common calculation. Stored physical weight is pounds and dimensions inches; display/input conversions respect the selected measurement unit. Air divisor: 6,000 cubic centimeters per kilogram; actual versus volumetric, whichever is greater. Line-total versus per-package basis is honored, partial releases prorate totals. This is not a carrier-specific tariff or minimum charge calculation.
- Item-level photos have a direct cargo unit ID, WR association, and evidence snapshot. Document Studio shows the cargo label and receipt context. Historical photos are matched only when the evidence unambiguously identifies an existing item.

## Live data findings before patch
91 cargo records audited. Candidate positions included 30 completed FTZ-pending positions, one already allocated general position, 11 open general receiving positions (only one located), three unclassified open/unlocated positions, one historical completed unclassified position without a product master, and one legacy PLT/EA master mismatch. FTZ restrictions remain intact. No bulk stock quantity changes or reclassification of master-linked historical records were performed.
13 existing photos audited. 11 unambiguous direct item links restored; two left unresolved rather than guessed.

## Regression coverage
- SQL rollback fixtures: warehouse receiving/grouped allocation, handling-unit consistency, express CR, allocator visit, CR/FTZ finish. Adds tests for automatic putaway, partial allocation of existing located stock, preserved stock balances, regulatory protection, grouping and direct photo linkage.
- JS model tests: cargo-table calculation/columns/partial allocation, packing model, WR import model, CR instruction mapping.
- A deterministic browser fixture is included; execution requires a working Chromium installation. No production user interaction or physical camera capture is simulated in the SQL tests.
- Column preferences are browser-local (not synchronized across devices). This is a focused WR/CR audit, not a full production security, capacity, or carrier-rating certification.
