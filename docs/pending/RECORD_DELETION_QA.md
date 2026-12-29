# Permanent CR deletion: pending backend work

**Do not merge/apply until the migration and rollback QA are verified.** The executor went offline and three migration attempts did not complete. Database introspection confirmed that the new tables and RPC were not installed. Production currently supports deleting empty unexecuted drafts only; the UI exposes a typed confirmation and batch selector and detects the missing RPC.

The proposed migration removes eligible releases from the active database, clears reservations and derived WR links, archives document references and records audit snapshots. It must never credit physical stock after a posted departure. Protected FTZ/bonded, downstream, billing, and shared-document dependencies must remain blocked or require explicit correction. Review all foreign keys, regulatory regimes, downstream references, audit evidence storage access, role permissions and row locks before deployment.

Required QA: empty, allocated, staged/returned, cancelled, and ordinary completed release; blocked FTZ and linked downstream records; wrong confirmation, stale fingerprint, tenant isolation, full stock conservation and deletion of retry markers without double receipts; ensure archived evidence still accessible only to authorized members. For WRs already posted, implement and test a separate controlled exact stock reversal (not deletion of shared balance). Issued shipment documents and related physical moves require dedicated correction. No changes should delete actual production records.

When the database connection recovers, apply the reviewed migration under the migration tool and store the generated migration version in supabase/migrations. Keep this draft unmerged until then.
