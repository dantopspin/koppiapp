import SwiftUI

/// How to send Apple Pay payments and bank messages to the Check list.
/// Koppi can't set this up itself: the automation lives in Shortcuts.
struct CaptureSetupView: View {
    enum Source: Hashable { case applePay, bankAlerts }

    @State var source: Source
    @Environment(\.openURL) private var openURL

    var body: some View {
        List {
            Section {
                Picker("Source", selection: $source) {
                    Text("Apple Pay").tag(Source.applePay)
                    Text("Bank alerts").tag(Source.bankAlerts)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
            }

            Section {
                Text(source == .applePay
                     ? "Each card payment lands in your Check list, for you to confirm."
                     : "Koppi can't read other apps' notifications. Shortcuts can pass your bank's messages to it. Only outgoing payments are added, and the message isn't saved.")
                    .foregroundStyle(KoppiColor.secondary)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 0, leading: Space.l, bottom: 0, trailing: Space.l))
                if source == .applePay { lastRun }
            }

            Section("Set it up, once") {
                ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                    HStack(alignment: .top, spacing: Space.m) {
                        Text(verbatim: "\(index + 1)")
                            .font(.medeo(13, weight: .bold, relativeTo: .footnote))
                            .foregroundStyle(.white)
                            .frame(width: 24, height: 24)
                            .background(KoppiColor.violet, in: Circle())
                        VStack(alignment: .leading, spacing: Space.xs) {
                            Text(verbatim: step.title)
                                .font(.medeo(15, weight: .semibold, relativeTo: .subheadline))
                            Text(verbatim: step.detail)
                                .font(.medeo(13, relativeTo: .footnote))
                                .foregroundStyle(KoppiColor.secondary)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .modifier(SettingsRowStyle())
                }
            }

            Section {
                Button("Open Shortcuts") {
                    if let url = URL(string: "shortcuts://") { openURL(url) }
                }
                .font(.medeo(16, weight: .semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, minHeight: 52)
                .background(KoppiColor.violet, in: Capsule())
                .buttonStyle(.plain)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
            } footer: {
                Text(source == .applePay
                     ? "Nothing showed up? Check that the card is selected in the automation and that Amount and Merchant are filled in. To stop, delete the automation in Shortcuts."
                     : "Ambiguous amounts, refunds and verification codes are ignored. To stop, delete the automation in Shortcuts.")
            }
        }
        .contentMargins(.top, Space.s, for: .scrollContent)
        .settingsPage("Automatic capture")
    }

    /// Proof the automation works, without showing amounts or merchants.
    @ViewBuilder private var lastRun: some View {
        if let last = ApplePayCaptureLog.last() {
            Label {
                Text(verbatim: (last.succeeded ? "Last payment added " : "Last payment failed ")
                     + last.date.formatted(date: .abbreviated, time: .shortened))
            } icon: {
                Image(systemName: last.succeeded ? "checkmark.circle" : "exclamationmark.triangle")
                    .foregroundStyle(last.succeeded ? KoppiColor.accent : Color.red)
            }
            .modifier(SettingsRowStyle())
        }
    }

    private var steps: [(title: String, detail: String)] {
        switch source {
        case .applePay:
            [("Open Automation", "In Shortcuts, tap +."),
             ("Choose Transaction", "Pick the cards you pay with."),
             ("Run Immediately", "Choose it if available."),
             ("Add the Koppi action", "“Catch an Apple Pay payment”."),
             ("Fill it in and save", "Amount and Merchant. Currency too, if shown. Add only a card's last 4 digits, never a full number.")]
        case .bankAlerts:
            [("Open Automation", "In Shortcuts, tap +."),
             ("Choose Message or Email", "Message for SMS, Email for email."),
             ("Pick your bank's sender", "Don't leave the sender open to everyone."),
             ("Run Immediately", "Choose it if available."),
             ("Add the Koppi action", "“Catch a bank alert”, with the message text as input.")]
        }
    }
}
