import AppIntents
import SwiftUI
import WidgetKit

// MARK: - Entry

enum QuickAddState {
    case presets([WidgetSnapshot.QuickAddPreset])
    case locked
    case empty
}

struct QuickAddEntry: TimelineEntry {
    let date: Date
    let state: QuickAddState
    /// A tap is waiting for the app to file it. The header says "Added" until then.
    let queued: Bool
}

// MARK: - Provider

struct QuickAddProvider: TimelineProvider {
    func placeholder(in context: Context) -> QuickAddEntry {
        QuickAddEntry(date: .now, state: .presets(Self.sample), queued: false)
    }

    func getSnapshot(in context: Context, completion: @escaping (QuickAddEntry) -> Void) {
        completion(context.isPreview ? placeholder(in: context) : entry())
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<QuickAddEntry>) -> Void) {
        completion(Timeline(entries: [entry()], policy: .after(Date.now.addingTimeInterval(15 * 60))))
    }

    private func entry() -> QuickAddEntry {
        let queued = (PendingWidgetQuickAdd.boundedCount() ?? 0) > 0
        guard let saved = WidgetSnapshot.load() else { return QuickAddEntry(date: .now, state: .empty, queued: false) }
        guard saved.allowsFinancialPresentation else {
            return QuickAddEntry(date: .now, state: saved.hasPlan == false ? .empty : .locked, queued: false)
        }
        let presets = saved.hasPlan == true ? (saved.quickAddPresets ?? []) : []
        return QuickAddEntry(date: .now, state: presets.isEmpty ? .empty : .presets(presets), queued: queued)
    }

    private static let sample: [WidgetSnapshot.QuickAddPreset] = [
        .init(id: UUID(), title: "Coffee", amountMinorUnits: 450, currencyCode: "USD", fractionDigits: 2, categoryRaw: "food"),
        .init(id: UUID(), title: "Bus", amountMinorUnits: 120, currencyCode: "USD", fractionDigits: 2, categoryRaw: "transport"),
        .init(id: UUID(), title: "Lunch", amountMinorUnits: 900, currencyCode: "USD", fractionDigits: 2, categoryRaw: "food")
    ]
}

// MARK: - Widget

struct QuickAddWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WidgetSnapshot.quickAddWidgetKind, provider: QuickAddProvider()) { entry in
            QuickAddView(entry: entry)
                .containerBackground(for: .widget) { WidgetPalette.card }
        }
        .configurationDisplayName("Quick add")
        .description("Log a saved payment with one tap.")
        .contentMarginsDisabled()
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

// MARK: - View

struct QuickAddView: View {
    @Environment(\.widgetFamily) private var family
    let entry: QuickAddEntry

    var body: some View {
        VStack(spacing: 4) {
            HStack {
                Text("Quick add")
                    .foregroundStyle(WidgetPalette.secondary)
                Spacer(minLength: 4)
                if entry.queued {
                    Text("Added").foregroundStyle(WidgetPalette.violet)
                }
            }
            .font(.medeo(13, .semibold))
            .padding(.horizontal, 4)

            switch entry.state {
            case .presets(let presets):
                ForEach(presets.prefix(family == .systemMedium ? 3 : 2)) { preset in
                    Button(intent: QuickAddWidgetIntent(preset: preset)) {
                        PresetRow(preset: preset)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Log \(preset.title), \(amount(preset))")
                }
                Spacer(minLength: 0)
            case .locked:
                note("Amounts are hidden", "Unlock Koppi to use it")
            case .empty:
                note("No favourites yet", "Save a payment as a favourite in Koppi")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .widgetURL(URL(string: "moneyapp://today"))
    }

    private func note(_ title: LocalizedStringKey, _ detail: LocalizedStringKey) -> some View {
        VStack(spacing: 4) {
            Spacer(minLength: 0)
            Text(title).font(.medeo(13, .semibold))
            Text(detail)
                .font(.medeo(12))
                .foregroundStyle(WidgetPalette.secondary)
                .multilineTextAlignment(.center)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity)
    }

    private func amount(_ preset: WidgetSnapshot.QuickAddPreset) -> String {
        PresetRow.amount(preset)
    }
}

private struct PresetRow: View {
    let preset: WidgetSnapshot.QuickAddPreset

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "plus")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 20, height: 20)
                .background(Circle().fill(WidgetPalette.violet))
            Text(preset.title)
                .font(.medeo(13, .semibold))
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(Self.amount(preset))
                .font(.medeo(13, .semibold))
                .minimumScaleFactor(0.6)
                .lineLimit(1)
                .layoutPriority(1)
        }
        .padding(.leading, 8)
        .padding(.trailing, 12)
        .frame(height: 36)
        .background(Capsule().fill(WidgetPalette.row))
    }

    static func amount(_ preset: WidgetSnapshot.QuickAddPreset) -> String {
        var scale = 1
        for _ in 0..<preset.fractionDigits { scale *= 10 }
        return WidgetSnapshot.narrow(preset.amountMinorUnits, code: preset.currencyCode,
                                     digits: preset.fractionDigits,
                                     showsFraction: preset.amountMinorUnits % scale != 0)
    }
}
