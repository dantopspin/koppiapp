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

## Milestone 2 — versioned record boundary (source only)

- FamilyRecordCodec projects only from FamilyLedgerStorage.Opened, never from a raw personal snapshot. Typed entity bodies preserve full Money models, current plan, two-legged transfers, goals, recurring income, debts, assets, categories, trips, cycle/net-worth history, and hashed statement-deletion evidence. Check queue, favorites, merchant rules, default account and unread-summary UI state are local.
- FamilyRecordSet validates space ID, schema, stable record key and uniqueness; decodes through the same validation. Explicit retained tombstones for every deletable entity; never infer remote deletes from incomplete fetches. Initial remote join must bootstrap from a complete remote record set, not project a blank local plan.
- Full candidate validation reuses LocalBackupService and LedgerIntegrityAudit, rejects legacy placeholder transfers, cross-currency/account mismatch, malformed evidence, deleted-ID resurrection, and duplicate bill settlements.
- FamilyRecordSetMerge merges complete known versions by semantic record equality and returns conflicts with base/local/remote. Candidate financial validation fails closed; no partial publication. Cross-record conflict review and durable checkpoint integration remain required.
- FamilyCloudRecordCodec uses new zone name KoppiFamily-v1-{space UUID} and new record type KoppiFamilyRecordV1, writes full typed payload to encryptedPayloadV1 only, validates zone and key, preserves CKRecord system fields/change tag. No requests are performed. 512 KiB application-side per-record cap. Real CloudKit schema development/promotion is not done.
- Added FamilyRecordCodecTests for round trips, local-only preference isolation, duplicate and cross-space records, independent offline edits, concurrent monetary and bill conflicts, deletion/absence, and encrypted CKRecord mapping. Compilation and tests NOT run.
- Still needed: persistent per-account CKSyncEngine state, outbox/checkpoint with full committed record set including non-payment tombstones, transport events, share lifecycle, authorization, owner time zone/calendar and rollover coordination, scope-aware app integration. Do not connect the codec to any global store until those gates pass.

## Milestone 3 — durable queue and atomic Family checkpoint (source only)

- Replaced the inactive development-only Family snapshot storage layout with a single versioned Family-only envelope at family-ledger-v1.json. Contains the snapshot and complete queue/base/server/system-field/tombstone/conflict state atomically. Existing Personal storage is untouched; old prototype Family directories are deliberately not migrated or overwritten. Disk corruption, unknown version or account binding mismatch fails closed; no automatic rollback of older sync evidence.
- A new owner initializes only against a verified empty new zone; a newly joined participant bootstraps from a verified complete remote snapshot, never publishes a blank local plan. Future coordinator must verify CKShare membership/permissions and account identity before these calls.
- Pending intent is a semantic diff against the complete known server state. Prepare a frozen, zone-atomic batch before returning it for transport; no network intent escapes if persistence fails. Only a complete matching acknowledgement advances base. Newer edits made during an in-flight upload remain pending. Duplicate/stale acknowledgement IDs are rejected without mutation. Lost responses require authoritative full refetch, matching observed values against the frozen attempt; no blind replay. After acknowledgement/relaunch require remote refresh before preparing a new attempt.
- Durable conflict evidence includes base/local/server records and a blocked state; invalid cross-record candidates never replace the last good local financial view. No automatic destructive resolution; explicit conflict review UI/API still required.
- V1 conservative 100-record atomic-attempt cap; large edits currently block rather than split arbitrary financial dependencies. A dependency-aware planner plus CloudKit limits/error handling remain a release gate. The single document has a 128 MiB application cap; performance/bounded compaction must be measured. Atomic replacement is not a claim of power-loss-proof filesystem durability.
- Added tests with synthetic server metadata for partial/duplicate acknowledgements, lost response/restart, unsent retries, concurrent edits, persistent conflicts, participant bootstrap, write failure and oversized attempts. No native compilation or test execution.
- Remaining: scoped CKSyncEngine serialization (one per database/account), transport assembly and event ordering, real CKRecord system tags and atomic batch options, share CRUD/revocation, actual session authorization and role gating, conflict UI, shared calendar/routing, StoreKit and native integration. Transport must serialize fetch/send handling and only advance engine state after financially durable commits; reject incomplete fetches and physically deleted known data rather than treating absence as a valid tombstone.
