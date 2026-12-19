import SwiftUI
import StoreKit

/// A native Settings section for the future Family route. It is not injected
/// into existing screens. Billing provenance does not determine CKShare role.
@MainActor
struct FamilyBillingSection: View {
    let purchases: PurchaseManager

    var body: some View {
        Section {
            switch purchases.familyBillingSource {
            case .unresolved:
                ProgressView {
                    Text("Checking membership…", tableName: "FamilyCommerce")
                }
            case .none:
                Label {
                    Text("No active Family plan", tableName: "FamilyCommerce")
                } icon: {
                    Image(systemName: "person.2.slash")
                }
                .foregroundStyle(.secondary)
            case .sharedViaAppleFamily:
                Label {
                    Text("Shared via Apple Family", tableName: "FamilyCommerce")
                } icon: {
                    Image(systemName: "person.2.fill")
                }
                .foregroundStyle(.secondary)
            case .purchased, .purchasedAndShared:
                if purchases.familyBillingSource == .purchasedAndShared {
                    Label {
                        Text("Also shared via Apple Family", tableName: "FamilyCommerce")
                    } icon: {
                        Image(systemName: "person.2.fill")
                    }
                    .foregroundStyle(.secondary)
                }
                // Manage only verified personally purchased Family groups.
                // Inherited Family never exposes the organizer's controls.
                ForEach(purchases.membership.purchasedFamilySubscriptionGroups.sorted(), id: \.self) { group in
                    FamilyManageSubscriptionButton(purchases: purchases, groupID: group)
                }
            }
        } header: {
            Text("Family membership", tableName: "FamilyCommerce")
        }
    }
}

@MainActor
private struct FamilyManageSubscriptionButton: View {
    let purchases: PurchaseManager
    let groupID: String
    @State private var presented = false
    @State private var commerceToken: UUID?

    var body: some View {
        Button {
            guard purchases.membership.purchasedFamilySubscriptionGroups.contains(groupID),
                  let token = purchases.beginCommerce() else { return }
            commerceToken = token
            presented = true
        } label: {
            Text("Manage your subscription", tableName: "FamilyCommerce")
        }
        .disabled(purchases.isCommerceBusy)
        .manageSubscriptionsSheet(isPresented: $presented, subscriptionGroupID: groupID)
        .onChange(of: presented) { _, open in
            if !open { finish() }
        }
        .onDisappear { finish() }
    }

    private func finish() {
        guard let token = commerceToken else { return }
        commerceToken = nil
        presented = false
        purchases.endCommerce(token)
        Task { await purchases.refreshEntitlements() }
    }
}
