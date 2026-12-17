# Koppi — functional source migration

Copied from `dantopspin/money-app-ios` at `1e720fd2caf166ceca26281f30bf1ce6013cd5fd`. The original repository is not modified.

## Scope

- Financial models, calculation engines, data store, persistence, backups, imports/exports, reconciliation, currencies, planning, subscriptions, goals, debts, recurring payments and review queues.
- Speech recognition and payment parsing, receipt OCR and parsing, Apple Pay and bank capture, manual entry models, Shortcuts, local notifications, biometric lock, shared widget data contracts.
- Onboarding checkpoints and setup, tracking-first entry, walkthrough sequence and sample arithmetic, tutorial progress, commerce catalog, product selection, annual-offer eligibility, purchase verification, restore and billing terms.
- Existing localization catalog, licensed Medeo Sans font and OFL notice, StoreKit test catalog, nonvisual configuration and selected financial regression tests.

This is a source migration, **not an Xcode-ready application**. No original app entry point, screen layouts, SwiftUI view hierarchy, navigation chrome, design system, colors, image assets, animation system, widget views or UI tests have been imported. The destination owns all presentation. Stored tint/category identifiers and related metadata remain for backward-compatible decoding; they do not define a new palette.

## Integration

1. Create the destination iPhone app and test targets (source uses Swift 6 and iOS 18 minimum; newer APIs need appropriate availability checks and SDK). Use the copied MoneyApp and Shared sources. Tests currently import the original MoneyApp module; adjust the test import if the destination module changes.
2. Wire a new app lifecycle to MoneyStore, PurchaseManager, AppRouter and AppLock, including privacy gating, active-scene refresh (including `KoppiPulse.refresh(store:endExpired: true)`), quick actions, pending capture delivery, and reminders. Do not display financial data before unlock or when loading has failed.
3. Bind new onboarding screens to OnboardingModel, ValueFirstEntryModel, WalkthroughScene/Mode and OnboardingCompletion. Checkpoint/resume legacy drafts using MoneySnapshot.setupDraftName. Only mark completion after a durable setup commit; call AppLock onboarding lifecycle handling. The destination provides permission prompts and page transitions.
4. Bind the new paywall to PaywallFlowModel and PurchaseManager, supply the StoreKit purchase action, observe catalog/entitlement changes, and present billing/legal disclosures and restore controls. Preserve current product identifiers unless the App Store Connect migration explicitly requires a change.
5. Use the copied camera request/delivery, receipt reader and parser, speech capture and parser, import state and financial stores from new screens. The old Apple Pay visual confirmation snippet is excluded. Immediate-review execution retains its injectable confirmation callback, but the migrated intent falls back to the review queue until the new app supplies an explicit confirmation interface.
6. Register MedeoSans-Variable.ttf as an app resource using UIAppFonts. The font license is in LICENSES. Localizable.xcstrings contains the original text resources; the destination may prune unused screen copy.
7. Review bundle identifier, entitlements, app group and iCloud container against the destination signing configuration before enabling capabilities. The copied identifiers refer to the existing product and are not a new signing configuration. Keep personal sync/sharing feature flags as inherited. Register the required capture/Face ID usage descriptions, URL scheme, privacy manifests and StoreKit test configuration.
8. Build in Xcode and run the financial/persistence/capture tests, then validate new onboarding and purchase flows, data upgrades, widget/intent delivery and privacy on a device. No compilation or native testing was performed during this source copy.

## Intentional adaptations

- Extracted functional states from mixed presentation files instead of copying those screens.
- Separated financial undo timing and input validation limits from the old design/component layer.
- Retained source persistence format and financial calculations; no sample ledger or user financial data is migrated.
- Removed old launch-screen styling from Info.plist; included functional permissions that previously lived in the source project's build settings.
- No external dependencies or visual assets added (except the requested font).


## Card stack

See [card stack behavior migration](docs/CARD_STACK_BEHAVIOR.md) for the extracted gesture, physics and animation code. All rendering remains the new app's responsibility.
