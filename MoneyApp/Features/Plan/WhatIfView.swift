import SwiftUI

/// What one purchase would do to today, tomorrow and the days to payday.
/// Nothing is written unless the person goes on to add it.
struct WhatIfView: View {
    @Environment(MoneyStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @AppStorage("today.maskBalances") private var hidden = false
    @State private var typed = ""
    @FocusState private var typing: Bool

    let add: (Money) -> Void

    private static let group = Color(light: 0xF8F8F9, dark: 0x1C1C1E)
    private static let over = Color(light: 0xC8102E, dark: 0xFF6961)

    private var currency: String { store.currencyCode }

    private var spend: Int {
        let digits = CurrencyInfo.fractionDigits(for: currency)
        return LiveAmountFormat.canonical(typed, locale: .current, fractionDigits: digits)
            .flatMap(LiveAmountFormat.decimal)
            .flatMap { Money.checked(major: $0, currencyCode: currency) }?.minorUnits ?? 0
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    if store.hasActivatedBudget {
                        question
                        answer
                    } else {
                        EmptyLine("Set up a budget to try an amount.")
                    }
                }
                .padding(.horizontal, Space.xl)
                .padding(.top, Space.s)
            }
            .keyboardDone()
            .scrollBounceBehavior(.basedOnSize)
            .safeAreaInset(edge: .bottom) { if store.hasActivatedBudget { footer } }
            .background(KoppiColor.background)
            .foregroundStyle(KoppiColor.ink)
            .navigationTitle("What if I spend")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark") { dismiss() }
                        .tint(KoppiColor.accent)
                }
            }
            .onAppear { typing = true }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .presentationBackground(KoppiColor.background)
    }

    private var question: some View {
        // The symbol sits on whichever side the currency puts it.
        let zero = Money(minorUnits: 0, currencyCode: currency).shown(main: currency, tidy: true)
        let symbol = zero.replacingOccurrences(of: "0", with: "").trimmingCharacters(in: .whitespaces)
        let leads = zero.hasPrefix(symbol)
        return VStack(spacing: Space.xs) {
            Text("If I spend")
                .font(.medeo(13, relativeTo: .footnote))
                .foregroundStyle(KoppiColor.secondary)
            HStack(spacing: 0) {
                if leads { Text(verbatim: symbol) }
                // The box takes its width from the same figure set as plain text. No
                // scale factor here: a text field answers it by shrinking what's typed.
                Text(verbatim: typed.isEmpty ? "0" : typed)
                    .hidden()
                    .padding(.trailing, Space.xs)
                    .overlay {
                        TextField("0", text: $typed)
                            .keyboardType(.decimalPad)
                            .focused($typing)
                            .groupedAmount($typed, currencyCode: currency)
                            .accessibilityLabel(Text("Amount"))
                    }
                if !leads { Text(verbatim: " " + symbol) }
            }
            // Long figures step down in size rather than run off the sheet.
            .font(.medeo(typed.count <= 10 ? 40 : max(20, 400 / CGFloat(typed.count)),
                         weight: .semibold, relativeTo: .largeTitle))
            .lineLimit(1)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
            .onTapGesture { typing = true }
        }
    }

    private var answer: some View {
        let today = store.allowance.remainingToday
        // The same figure Plan's payday card shows.
        let aside = store.plan.setAside ?? 0
        // Already short: the sums start from there, not from zero.
        let free = store.uncommitted
        let left = free < 0 ? free : max(0, free - aside)
        let spend = self.spend
        let days = store.daysUntilPayday
        let beyond = max(0, spend - left)
        let atRisk = max(0, spend - free)
        return VStack(spacing: 0) {
            Hairline(color: KoppiColor.rowLine).padding(.vertical, Space.m)
            HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                amount(abs(today - spend))
                    .font(.medeo(52, weight: .semibold, relativeTo: .largeTitle))
                    .contentTransition(.numericText())
                Text(today - spend < 0 ? LocalizedStringKey("over today") : "left today")
                    .font(.medeo(17))
            }
            .foregroundStyle(today - spend < 0 ? Self.over : KoppiColor.ink)
            .lineLimit(1)
            .minimumScaleFactor(0.4)
            amount(abs(today), prefix: today < 0 ? "was −" : "was ")
                .font(.medeo(13, relativeTo: .footnote))
                .foregroundStyle(KoppiColor.secondary)
                .opacity(spend == 0 ? 0 : 1)

            VStack(spacing: 0) {
                if days > 1 {
                    // A day can't be spent below nothing; the line under it says how short.
                    change("Tomorrow",
                           from: max(0, AllowanceCalculator.divideRounded(left, by: days - 1)),
                           to: max(0, AllowanceCalculator.divideRounded(left - spend, by: days - 1)))
                    Hairline(color: KoppiColor.rowLine)
                }
                change("Until payday", from: left, to: left - spend)
            }
            .padding(.horizontal, Space.l)
            .background(Self.group, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .padding(.top, Space.l)

            if beyond > 0 {
                Text(verbatim: warning(beyond: beyond, atRisk: atRisk))
                    .font(.medeo(15, weight: .semibold, relativeTo: .subheadline))
                    .foregroundStyle(Self.over)
                    .multilineTextAlignment(.center)
                    .padding(.top, Space.m)
            }
        }
        .animation(.smooth(duration: 0.25), value: spend)
    }

    private var footer: some View {
        VStack(spacing: Space.s) {
            Button {
                add(Money(minorUnits: spend, currencyCode: currency))
            } label: {
                Text("Add as payment")
                    .font(.medeo(16, weight: .semibold))
                    .foregroundStyle(spend == 0 ? KoppiColor.secondary : Color.white)
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .background(spend == 0 ? Color(light: 0xF4F4F5, dark: 0x1C1C1E) : KoppiColor.violet,
                                in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(spend == 0)
            Text("Nothing is saved.")
                .font(.medeo(13, relativeTo: .footnote))
                .foregroundStyle(KoppiColor.secondary)
        }
        .padding(.horizontal, Space.xl)
        .padding(.vertical, Space.s)
        .background(KoppiColor.background)
    }

    private func change(_ title: LocalizedStringKey, from before: Int, to after: Int) -> some View {
        HStack(spacing: Space.s) {
            Text(title)
            Spacer()
            amount(abs(before), prefix: before < 0 ? "−" : "")
                .foregroundStyle(KoppiColor.secondary)
            Image(systemName: "arrow.right")
                .font(.system(size: 12))
                .foregroundStyle(KoppiColor.secondary)
                .accessibilityLabel(Text("becomes"))
            amount(abs(after), prefix: after < 0 ? "−" : "")
                .fontWeight(.semibold)
                .foregroundStyle(after < 0 ? Self.over : KoppiColor.ink)
                .contentTransition(.numericText())
        }
        .font(.medeo(15, relativeTo: .subheadline))
        .lineLimit(1)
        .minimumScaleFactor(0.6)
        .frame(minHeight: 48)
    }

    private func warning(beyond: Int, atRisk: Int) -> String {
        let value = Money(minorUnits: atRisk > 0 ? atRisk : beyond, currencyCode: currency)
        let shown = hidden ? "••••" : value.shown(main: currency)
        return atRisk > 0 ? AppLanguage.localized("Bills are at risk: \(shown) short.")
            : AppLanguage.localized("Takes \(shown) from your set-aside.")
    }

    private func amount(_ minorUnits: Int, prefix: String = "") -> Amount {
        Amount(Money(minorUnits: minorUnits, currencyCode: currency), prefix: prefix)
    }
}
