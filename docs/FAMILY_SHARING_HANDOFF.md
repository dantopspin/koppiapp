# Family Sharing development handoff

Branch: `feature/family-sharing`. Base: `0077e3f2f58ff74ac59294c2caee94463be166e7`.
Never merge, force-push, or write to main without a separate explicit owner instruction.
No new dependencies, hosted server, AI calls, design system, or personal iCloud sync.
Do not enable either legacy sync flag. No real user data migration or App Store configuration changes.

## First milestone (source only)

- Added account-scoped Family space filesystem namespace.
- Added isolated local snapshot storage prototype, using existing MoneySnapshot and backup semantic validation.
- Explicit empty creation only, stale revisions rejected, corruption and newer schema fail closed, closed handles invalidated.
- Added a pure record-state merge policy with explicit tombstones and conflicts; no wall-clock money merge.
- Added Swift Testing source for isolation, stale writes, corrupted storage, and merge behavior.
- No production call sites or existing source changes. No iCloud operations. No Xcode compiler/build/device tests available in this environment.
- Deliberate restrictions: no attachment support, no automatic Personal ledger conversion, no local widget or import-rollback metadata in Family snapshots. The storage actor is not an authorization boundary; exactly one instance per opened space is required. Caller must not supply Personal snapshots to commit. Do not wire to the UI yet.

## Ordered remaining work / release gates

1. Space routing: audit every global MoneyStore.shared and writer-identity special case. Move UI/undo/cache/default account selection, app intents, widget requests, import and backup to explicit space identity; default unauthenticated or ambiguous capture to Personal/review only, never Family. Keep per-space attachment paths. Establish trusted current iCloud account + membership before opening Family cache; invalidate on account changes or revoked membership. Do not use display name as author identity.
2. Define a new versioned CloudKit record schema in a dedicated Family zone per UUID. Preserve modern payment relationships, minor units, FX evidence, account confidence, bills, deletion/provenance and plans. Separate private device metadata; do not upload a whole MoneySnapshot. Use encrypted fields from inception, new keys/types; do not alter legacy schema. Reject malformed/unknown records; validate complete financial candidate before applying; handle referential dependencies and atomic multi-record units.
3. Persist account- and database-scoped CKSyncEngine state for private/shared separately; persist outbox, base payloads, system fields, tombstones and conflicts as one recoverable transaction with snapshot changes. Do not acknowledge sync progress before durable validation/commit. Test retry/lost response, expiry/change-token reset, zone deletion, iCloud account changes, background/foreground and partial failure. Preserve conflict evidence and edits; no timestamp-based financial replacement.
4. Private CKShare invitations, metadata acceptance, explicit owner/editor/viewer roles, membership refresh/leave/remove and local-access teardown. Test Apple sample issue #17; direct CKShare lifecycle reconciliation even when CKSyncEngine fetch misses updates. No public invite-by-any-link policy. Revocation limits further cloud reads, not already exported copies. Offline access is a product/security decision; fail closed on account identity change.
5. StoreKit: extend existing PurchaseManager with typed Plus/Family entitlements; verify direct and family-shared access independently, with revocation, upgrade, expiry and grace period tests. Keep existing product IDs and catalog intact until new products approved. Owner subscription unlocks creation; joining a private share is independent from Apple Family Sharing. No destructive changes on subscription lapse. Do not enable Family Sharing in App Store Connect without explicit approval.
6. Integrate UI in destination Xcode app only, follow DESIGN.md, no unnecessary redesign. Expose sync status, conflicts and offline state. Keep unverified feature disabled until all gates pass.
7. Test: existing financial/persistence suite, new property/integration tests, two physical devices with distinct iCloud accounts, sandbox Family Sharing revocation, disk failure, offline simultaneous edits, no personal-data leakage in exports/widgets/imports, dark mode/dynamic type. Confirm App Group/container/signing and remote notifications; production CloudKit schema promotion is a separate deployment gate.

## Priority source references (inspect before borrowing)

- Apple sample-cloudkit-sync-engine (MIT): SyncedDatabase.swift and Tests/SyncTests.swift; issue https://github.com/apple/sample-cloudkit-sync-engine/issues/17
- Apple sample-cloudkit-zonesharing (MIT): native zone invitations and acceptance.
- Point-Free sqlite-data (MIT): paired CKSyncEngine, state persistence, not a persistence migration.
- MYCloudKit (MIT): share lifecycle, retry and dependency ordering.
- swift-entitlements (MIT): typed entitlements, independent ownership and revocation tests.
- TakeoffKit (MIT): encrypted field reference, not a new sync engine dependency.
- Apple https://developer.apple.com/documentation/cloudkit/cksyncengine-5sie5
- Apple https://developer.apple.com/documentation/cloudkit/encrypting-user-data
- Apple https://developer.apple.com/documentation/storekit/testing-family-sharing

No external code has been copied in this first milestone. Pin source versions, inspect per-file licenses and retain notices for any subsequent copied code.
