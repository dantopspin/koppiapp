import SwiftUI

/// The full list of currencies for the main currency: a few popular ones first,
/// then every currency the rates cover, with a search field. Picking one asks
/// first (`MainCurrencySheet`), then switches.
struct MainCurrencyPicker: View {
    @Environment(MoneyStore.self) private var store
    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var target: MoneyStore.MainCurrencyPreview?

    /// Switches the main currency; the page that opened this one shows the result.
    let perform: (String) async -> Void

    static let popular = ["USD", "EUR", "CNY", "KZT", "RUB"]

    /// Everything the rates cover, plus the current currency and any a card uses.
    private var everything: [String] {
        var codes = Set(Self.popular)
        if let rates = store.rates {
            codes.formUnion(rates.rates.keys.filter { Locale.commonISOCurrencyCodes.contains($0) })
            codes.insert(rates.base)
        }
        codes.insert(store.currencyCode)
        codes.formUnion(store.cards.map(\.currencyCode))
        return codes.sorted()
    }

    private var matches: [String] {
        let text = query.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return [] }
        return everything.filter { code in
            code.localizedStandardContains(text)
                || name(code).localizedStandardContains(text)
        }
    }

    var body: some View {
        List {
            if query.trimmingCharacters(in: .whitespaces).isEmpty {
                Section("Popular") {
                    ForEach(Self.popular, id: \.self) { row($0) }
                }
                .modifier(SettingsRowStyle())
                Section("All currencies") {
                    ForEach(everything.filter { !Self.popular.contains($0) }, id: \.self) { row($0) }
                }
                .modifier(SettingsRowStyle())
            } else if matches.isEmpty {
                ContentUnavailableView.search(text: query)
                    .listRowBackground(Color.clear)
            } else {
                Section("Currencies") {
                    ForEach(matches, id: \.self) { row($0) }
                }
                .modifier(SettingsRowStyle())
            }
        }
        .font(.medeo(15, relativeTo: .subheadline))
        .scrollContentBackground(.hidden)
        .background(KoppiColor.background)
        .tint(KoppiColor.accent)
        .navigationTitle("Main currency")
        .navigationBarTitleDisplayMode(.large)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                    prompt: Text("Search currencies"))
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .sheet(item: $target) { preview in
            MainCurrencySheet(preview: preview) {
                await perform(preview.to)
                target = nil
                dismiss()
            } cancel: {
                target = nil
            }
        }
    }

    private func name(_ code: String) -> String {
        locale.localizedString(forCurrencyCode: code) ?? code
    }

    private func row(_ code: String) -> some View {
        let isCurrent = code == store.currencyCode
        let usable = isCurrent || store.mainCurrencyBlock(for: code) == nil
        return Button {
            guard !isCurrent, let preview = store.mainCurrencyPreview(to: code) else { return }
            target = preview
        } label: {
            HStack(spacing: Space.m) {
                CurrencyBadge(code: code)
                VStack(alignment: .leading, spacing: 0) {
                    Text(verbatim: code)
                    Text(verbatim: name(code))
                        .font(.footnote)
                        .foregroundStyle(KoppiColor.secondary)
                }
                Spacer(minLength: Space.s)
                if isCurrent {
                    Image(systemName: "checkmark")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(KoppiColor.accent)
                }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .foregroundStyle(usable ? KoppiColor.ink : KoppiColor.secondary.opacity(0.6))
        .disabled(!usable)
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }
}

/// The round currency symbol that sits left of a currency row.
struct CurrencyBadge: View {
    let code: String

    var body: some View {
        Text(verbatim: Locale(identifier: "en_US@currency=\(code)").currencySymbol ?? code)
            .font(.medeo(15, weight: .semibold, relativeTo: .subheadline))
            .foregroundStyle(KoppiColor.secondary)
            .lineLimit(1)
            .minimumScaleFactor(0.5)
            .padding(.horizontal, Space.xs)
            .frame(width: 32, height: 32)
            .background(KoppiColor.tappable, in: Circle())
            .accessibilityHidden(true)
    }
}
