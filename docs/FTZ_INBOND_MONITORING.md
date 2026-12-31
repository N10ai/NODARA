# FTZ Registry — in-bond monitoring

Open **Customs & Compliance → FTZ → FTZ register → In-bonds**. The banner shows the number of monitoring records requiring attention. The ledger remains independent of WMS. No stock movements or customs filings are triggered by this feature.

- Add a standalone in-bond number with entry type, direction, customer/carrier, filing and destination arrival dates. Optional movement dates and ports are grouped separately.
- Record the applicable verified due date and its basis, and a follow-up date. Procedure-specific suggestions for IT destination arrival, T&E last portion at the export port, and qualified direct delivery zone arrival are optional, operator-selected calculations based on 19 CFR 18.12, 18.20(f), and 146.40(c)(3), respectively. Review applicability, exceptions and extensions before relying on any deadline. No general filing-date-based GO countdown is applied.
- Record deadline resolution date and evidence separately from verified closure date and evidence. Closure does not silently clear an unresolved recorded deadline. The date-based queue shows the most urgent condition per record (past deadline, due within three days, unverified deadline, due follow-up, or otherwise open/closed). Dates are evaluated in America/New_York.
- Within an admission case, choose In-bonds → New or Link existing with its exact number. One in-bond can be linked to multiple admission case identities. Clicking a linked admission opens its original case, including archived versions. Documents and photos remain on the linked admission case; the tracker supports document/evidence references, not its own direct attachments.
- Search, switch between open, needs attention, closed, removed or all, export the filtered CSV. Removing/restoring a tracking record requires a reason and does not change inventory. Changes are audited; link creation is retained. No automatic email notifications, ACE status polling or scheduled reminder delivery yet. Existing in-bond references on admitted lines are not automatically promoted into monitoring records: add/link the records you intend to track.

## Verification
- Authenticated live SQL rollback test: date queue, record case linking, duplicate prevention, evidence requirements, closure/deadline separation, audit, removal/restore, cross-tenant write rejection, delete policy, no inventory mutation.
- Node: date arithmetic and existing import, case-model, report math regression tests.
- DOM integration with jsdom: creation, suggestions, export, case linking, evidence validation, removal and restoration. Run `node tests/ftz-inbond-model.cjs` and `node tests/ftz-inbond-dom.cjs` with jsdom installed.
- Existing Playwright test could not launch in the executor (Chromium executable missing). A real signed-in browser walkthrough and responsive visual review remain necessary.
