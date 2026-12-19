@preconcurrency import CloudKit
import SwiftUI

/// Native settings destination for an already opted-in, unlocked root.
/// No custom navigation, paywall, financial views, or automatic opt-in.
/// Root must provide the chosen Family currency and calendar and a route
/// to its existing presentation of FamilyPaywallFlowModel.
@MainActor
struct FamilyManagementView: View {
    let model: FamilyManagementModel
    let currencyCode: String
    let calendar: Calendar
    let showFamilyPlan: () -> Void

    private enum Confirmation {
        case create, join(UUID), leave(FamilyManagementModel.Space), stop(FamilyManagementModel.Space)
    }

    @State private var confirmation: Confirmation?

    private var confirmationPresented: Binding<Bool> {
        Binding(
            get: { confirmation != nil },
            set: { if !$0 { confirmation = nil } }
        )
    }

    var body: some View {
        Form {
            if model.available {
                FamilyBillingSection(purchases: model.purchases)
                if model.showsFamilyPlanPrompt {
                    Section {
                        Button(action: showFamilyPlan) {
                            Text("View Family plan", tableName: "FamilyUI")
                        }
                    }
                }
                spacesSection
                invitationSection
            } else {
                ContentUnavailableView {
                    Label {
                        Text("Family is unavailable", tableName: "FamilyUI")
                    } icon: {
                        Image(systemName: "person.2.slash")
                    }
                }
            }
        }
        .familySoftScrollEdgeEffect()
        .refreshable { await model.refresh() }
        .sensoryFeedback(.warning, trigger: model.feedback) { _, new in new != .none }
        .navigationTitle(Text("Family", tableName: "FamilyUI"))
        .sheet(item: Binding(get: { model.sheet }, set: { new in
            if new == nil { model.dismissShare() }
        }), onDismiss: {
            Task { await model.reconcileDismissedShare() }
        }) { item in
            FamilyNativeSharingController(ticket: item.ticket) { event in
                model.nativeEvent(event, ticketID: item.id)
            }
        }
        .confirmationDialog(Text("Confirm Family action", tableName: "FamilyUI"),
                            isPresented: confirmationPresented, presenting: confirmation) { action in
            switch action {
            case .create:
                Button(role: nil) { Task { await model.create(currencyCode: currencyCode, calendar: calendar) } } label: {
                    Text("Create empty Family space", tableName: "FamilyUI")
                }
            case .join(let id):
                Button(role: nil) { Task { await model.accept(invitationID: id) } } label: {
                    Text("Accept invitation", tableName: "FamilyUI")
                }
            case .leave(let space):
                Button(role: .destructive) { Task { await model.leave(space) } } label: {
                    Text("Leave Family space", tableName: "FamilyUI")
                }
            case .stop(let space):
                Button(role: .destructive) { Task { await model.stop(space) } } label: {
                    Text("Stop sharing", tableName: "FamilyUI")
                }
            }
            Button(role: .cancel) {} label: { Text("Cancel", tableName: "FamilyUI") }
        } message: { action in
            switch action {
            case .create: Text("Your Personal records stay separate.", tableName: "FamilyUI")
            case .join: Text("Only the invited Family space will be added.", tableName: "FamilyUI")
            case .leave: Text("You will lose access to this shared space.", tableName: "FamilyUI")
            case .stop: Text("Members lose access. Your records remain in a read-only archive.", tableName: "FamilyUI")
            }
        }
        .onChange(of: model.purchases.familyEntitlement) { _, _ in model.entitlementChanged() }
        .onChange(of: model.available) { _, available in
            if !available { confirmation = nil }
        }
    }

    private var spacesSection: some View {
        Section {
            if model.busy { ProgressView { Text("Checking Family spaces…", tableName: "FamilyUI") } }
            switch model.feedback {
            case .none: EmptyView()
            case .retry:
                Text("Could not verify Family spaces. Try again.", tableName: "FamilyUI")
                    .foregroundStyle(.secondary)
            case .shareUpdateFailed:
                Text("Sharing could not be updated. Review your spaces.", tableName: "FamilyUI")
                    .foregroundStyle(.secondary)
            case .setupIncomplete:
                Text("Finish the previous Family setup before creating another.", tableName: "FamilyUI")
                    .foregroundStyle(.secondary)
            }
            if model.discoveryComplete && model.spaces.isEmpty && model.unfinished.isEmpty {
                ContentUnavailableView {
                    Label {
                        Text("No Family spaces yet", tableName: "FamilyUI")
                    } icon: {
                        Image(systemName: "person.2")
                    }
                }
            }
            ForEach(model.spaces) { space in
                VStack(alignment: .leading, spacing: 8) {
                    switch space.kind {
                    case .owner: Text("Your Family space", tableName: "FamilyUI").font(.headline)
                    case .joined: Text("Joined Family space", tableName: "FamilyUI").font(.headline)
                    case .archive: Text("Read-only archive", tableName: "FamilyUI").font(.headline)
                    }
                    // Distinguish test spaces without exposing CloudKit account
                    // identifiers, names from caches, or financial values.
                    if model.spaces.filter({ $0.kind == space.kind }).count > 1 {
                        Text(verbatim: String(space.id.uuidString.prefix(8))).font(.caption).foregroundStyle(.secondary)
                    }
                    switch space.kind {
                    case .owner:
                        if model.canManage {
                            Button {
                                Task { await model.manage(space) }
                            } label: { Text("Invite and manage members", tableName: "FamilyUI") }
                            .buttonStyle(.borderless)
                        } else if model.showsOwnerStopFallback {
                            Button(role: .destructive) { confirm(.stop(space)) } label: {
                                Text("Stop sharing", tableName: "FamilyUI")
                            }
                            .buttonStyle(.borderless)
                            .disabled(!model.canInteract)
                        }
                    case .joined:
                        Button(role: .destructive) { confirm(.leave(space)) } label: {
                            Text("Leave Family space", tableName: "FamilyUI")
                        }
                        .buttonStyle(.borderless)
                        .disabled(!model.canInteract)
                    case .archive:
                        Text("Sharing has ended", tableName: "FamilyUI").foregroundStyle(.secondary)
                    }
                }
            }
            ForEach(model.unfinished) { recovery in
                if recovery.phase == .preparing {
                    Button { Task { await model.resume(recovery) } } label: {
                        Text("Resume Family setup", tableName: "FamilyUI")
                    }
                    .disabled(!model.canManage)
                } else if recovery.phase == .stopping {
                    Button { Task { await model.resume(recovery) } } label: {
                        Text("Finish stopping sharing", tableName: "FamilyUI")
                    }
                    .disabled(!model.canInteract || recovery.binding == nil)
                } else {
                    Text("An existing space could not be found. Retry before creating another.", tableName: "FamilyUI")
                        .foregroundStyle(.secondary)
                }
            }
            if model.canCreate {
                Button { confirm(.create) } label: {
                    Text("Create Family space", tableName: "FamilyUI")
                }
            }
            Button { Task { await model.refresh() } } label: {
                Text("Refresh Family spaces", tableName: "FamilyUI")
            }
            .disabled(!model.canInteract)
        } header: { Text("Family spaces", tableName: "FamilyUI") }
    }

    @ViewBuilder
    private var invitationSection: some View {
        if !model.inbox.pending.isEmpty || model.inbox.requiresRetry {
            Section {
                ForEach(model.inbox.pending) { invitation in
                    VStack(alignment: .leading, spacing: 8) {
                        if let name = invitation.metadata?.ownerIdentity.nameComponents?.formatted(), !name.isEmpty {
                            Text(verbatim: name).font(.headline)
                        } else {
                            Text("Family invitation", tableName: "FamilyUI").font(.headline)
                        }
                        Button { confirm(.join(invitation.id)) } label: {
                            Text("Review invitation", tableName: "FamilyUI")
                        }
                        .buttonStyle(.borderless)
                        .disabled(!model.canJoin)
                        Button(role: .destructive) { model.inbox.remove(invitation.id) } label: {
                            Text("Dismiss invitation", tableName: "FamilyUI")
                        }
                        .buttonStyle(.borderless)
                        .disabled(!model.canInteract)
                    }
                }
                if model.inbox.requiresRetry {
                    Text("Some invitations need to be opened again.", tableName: "FamilyUI")
                        .foregroundStyle(.secondary)
                }
            } header: { Text("Invitations", tableName: "FamilyUI") }
        }
    }

    private func confirm(_ action: Confirmation) {
        confirmation = action
    }
}

private extension View {
    @ViewBuilder
    func familySoftScrollEdgeEffect() -> some View {
        if #available(iOS 26, *) {
            scrollEdgeEffectStyle(.soft, for: .all)
        } else {
            self
        }
    }
}
