import SwiftUI

/// Privacy Policy, Terms of Use and Help & support, written inside the app.
/// Nothing here opens a web page, so no address bar shows who published it.
enum LegalDocument: String, Identifiable, CaseIterable {
    case privacy, terms, support
    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .privacy: "Privacy Policy"
        case .terms: "Terms of Use"
        case .support: "Help & support"
        }
    }

    var updated: Date {
        let day: Int, month: Int
        switch self {
        case .privacy: (day, month) = (14, 12)
        case .terms: (day, month) = (18, 12)
        case .support: (day, month) = (7, 12)
        }
        return Calendar(identifier: .gregorian).date(from: DateComponents(year: 2026, month: month, day: day)) ?? .now
    }

    struct Section: Identifiable {
        let id = UUID()
        let heading: LocalizedStringKey
        let text: LocalizedStringKey
    }

    var sections: [Section] {
        switch self {
        case .privacy: [
            Section(heading: "Your data stays on your device",
                    text: "Koppi keeps your payments, cards, balances, bills, budgets and notes on your device. It does not connect to your bank, does not need an account, and does not send your financial data to a server."),
            Section(heading: "Voice and receipts",
                    text: "Voice entry uses Apple Speech, on your device when your language supports it. Receipt photos are read on your device with Apple Vision. Nothing is uploaded."),
            Section(heading: "Exchange rates",
                    text: "To update rates, Koppi asks ExchangeRate-API and Frankfurter for today's rates. The requests contain no amounts, descriptions or balances. Those services may see your IP address."),
            Section(heading: "Purchases and reminders",
                    text: "Apple handles payments, and Koppi never sees your card details. Reminders are local notifications created on your device."),
            Section(heading: "Backups and exports",
                    text: "Files you export and backups your device makes are covered by the services you choose to keep them in."),
            Section(heading: "No tracking",
                    text: "Koppi has no analytics, no advertising and no tracking between apps. Your financial data is never sold."),
            Section(heading: "Deleting your data",
                    text: "Settings → Delete all data removes everything Koppi saved. It does not remove files you exported, device backups, Apple purchase records or subscriptions."),
            Section(heading: "Questions",
                    text: "Write to the address under Help & support. Please do not send financial records or ID numbers."),
        ]
        case .terms: [
            Section(heading: "Using Koppi",
                    text: "Koppi helps you plan and track your own money. It is a planning tool, not financial, tax or investment advice. Check amounts before you rely on them."),
            Section(heading: "Your numbers",
                    text: "Your daily number is an estimate from the balances, bills and payday you enter. If those are wrong or out of date, the number will be too."),
            Section(heading: "Koppi Pro",
                    text: "Pro is a subscription or purchase made through your Apple Account. Apple handles billing, renewals and refunds. Manage subscriptions in iOS Settings."),
            Section(heading: "Licence",
                    text: "Koppi is licensed to you, not sold. Apple's standard licence agreement for apps applies to this app."),
            Section(heading: "Changes",
                    text: "These terms may change as Koppi grows. The date at the top shows the latest version."),
        ]
        case .support: [
            Section(heading: "Getting started",
                    text: "Create a card, set your balance and payday, and add recurring bills. Today then shows your daily number. Use the plus button to record a payment, and check the amount, card and date before saving."),
            Section(heading: "Purchases",
                    text: "If Pro is missing, check that you are signed in with the Apple Account that bought it, then use Restore purchases. Manage subscriptions in iOS Settings. Billing and refunds go through Apple."),
            Section(heading: "Voice and receipts",
                    text: "If Say or Scan does not work, check microphone, speech, camera and photo access in iOS Settings. Some languages need internet for voice. Scan needs Pro. Always check recognised amounts before saving."),
            Section(heading: "Exchange rates and data",
                    text: "Use Update rates now in Settings to refresh rates. You can export your payments from Settings. Delete all data removes everything saved on this device, but not exported files or subscriptions."),
        ]
        }
    }
}

struct LegalView: View {
    let document: LegalDocument

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.xxl) {
                Text("Updated \(document.updated, format: .dateTime.day().month(.wide).year())")
                    .font(.medeo(13, relativeTo: .footnote))
                    .foregroundStyle(KoppiColor.secondary)

                ForEach(document.sections) { section in
                    VStack(alignment: .leading, spacing: Space.s) {
                        Text(section.heading)
                            .font(.medeo(17, weight: .semibold, relativeTo: .headline))
                            .foregroundStyle(KoppiColor.ink)
                        Text(section.text)
                            .font(.medeo(15, relativeTo: .body))
                            .foregroundStyle(KoppiColor.ink)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                if document == .support {
                    VStack(alignment: .leading, spacing: Space.s) {
                        Text("Contact us")
                            .font(.medeo(17, weight: .semibold, relativeTo: .headline))
                            .foregroundStyle(KoppiColor.ink)
                        Text("Include your app version, iOS version and the steps to repeat the problem. Do not send passwords or full card numbers.")
                            .font(.medeo(15, relativeTo: .body))
                            .foregroundStyle(KoppiColor.ink)
                            .fixedSize(horizontal: false, vertical: true)
                        Link(destination: LegalLinks.supportEmail) {
                            Label("Email support", systemImage: "envelope")
                                .font(.medeo(15, weight: .semibold, relativeTo: .body))
                                .frame(maxWidth: .infinity, minHeight: 48)
                                .background(KoppiColor.tappable, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        }
                        .tint(KoppiColor.accent)
                        .padding(.top, Space.xs)
                    }
                }
            }
            .padding(.horizontal, Space.l)
            .padding(.vertical, Space.l)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(KoppiColor.background)
        .navigationTitle(document.title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// The same pages as a sheet, for places that are already a sheet (the paywall).
struct LegalSheet: View {
    let document: LegalDocument
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            LegalView(document: document)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
        }
        .tint(KoppiColor.accent)
    }
}
