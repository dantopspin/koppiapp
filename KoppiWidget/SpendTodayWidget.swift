import SwiftUI
import WidgetKit

// MARK: - Entry

enum SpendState {
    case ready(WidgetSnapshot)
    /// Payday has passed and the app hasn't rolled the cycle yet.
    case cycleOver
    /// Privacy or app lock is on: nothing is written, nothing is shown.
    case locked
    case noPlan
}

struct SpendEntry: TimelineEntry {
    let date: Date
    let state: SpendState
}

// MARK: - Provider

struct SpendProvider: TimelineProvider {
    func placeholder(in context: Context) -> SpendEntry {
        SpendEntry(date: .now, state: .ready(.placeholder))
    }

    func getSnapshot(in context: Context, completion: @escaping (SpendEntry) -> Void) {
        if context.isPreview {
            completion(placeholder(in: context))
        } else {
            completion(entry(at: .now, saved: WidgetSnapshot.load()))
        }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<SpendEntry>) -> Void) {
        let calendar = Calendar.current
        let saved = WidgetSnapshot.load()
        let now = Date.now
        var entries = [entry(at: now, saved: saved)]
        // The number rolls over at midnight without opening the app.
        var next = calendar.startOfDay(for: now)
        for _ in 0..<3 {
            guard let midnight = calendar.date(byAdding: .day, value: 1, to: next) else { break }
            entries.append(entry(at: midnight, saved: saved))
            next = midnight
        }
        completion(Timeline(entries: entries, policy: .after(next)))
    }

    private func entry(at date: Date, saved: WidgetSnapshot?) -> SpendEntry {
        guard let saved else { return SpendEntry(date: date, state: .noPlan) }
        guard saved.allowsFinancialPresentation else {
            return SpendEntry(date: date, state: saved.hasPlan == false ? .noPlan : .locked)
        }
        let shown = WidgetSnapshot.presentation(saved, at: date, calendar: .current)
        guard let snapshot = shown.snapshot else { return SpendEntry(date: date, state: .noPlan) }
        return SpendEntry(date: date, state: shown.isCycleOver ? .cycleOver : .ready(snapshot))
    }
}

// MARK: - Widget

struct SpendTodayWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WidgetSnapshot.widgetKind, provider: SpendProvider()) { entry in
            SpendTodayView(entry: entry)
                .widgetURL(URL(string: "moneyapp://today"))
                .containerBackground(for: .widget) { SpendBackground() }
        }
        .configurationDisplayName("Spend today")
        .description("What you can still spend today.")
        .supportedFamilies([.systemSmall, .systemMedium,
                            .accessoryInline, .accessoryCircular, .accessoryRectangular])
    }
}

private struct SpendBackground: View {
    @Environment(\.widgetFamily) private var family

    var body: some View {
        switch family {
        case .systemSmall, .systemMedium, .systemLarge, .systemExtraLarge:
            WidgetPalette.violet
        default:
            Color.clear
        }
    }
}

// MARK: - Views

struct SpendTodayView: View {
    @Environment(\.widgetFamily) private var family
    let entry: SpendEntry

    var body: some View {
        switch family {
        case .accessoryInline: SpendInline(entry: entry)
        case .accessoryCircular: SpendCircular(entry: entry)
        case .accessoryRectangular: SpendRectangular(entry: entry)
        case .systemMedium: SpendHome(entry: entry, isMedium: true)
        default: SpendHome(entry: entry, isMedium: false)
        }
    }
}

/// Small and medium: the number, what it means, how far through it you are.
private struct SpendHome: View {
    let entry: SpendEntry
    let isMedium: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            left
            if isMedium, case .ready(let snapshot) = entry.state {
                right(snapshot)
                    .frame(width: 112, alignment: .leading)
            }
        }
        .foregroundStyle(.white)
    }

    private var left: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Today")
                .font(.medeo(13, .semibold))
            Text(amount)
                .font(.medeo(isMedium ? 48 : 44, .semibold))
                .minimumScaleFactor(0.4)
                .lineLimit(1)
            Text(word)
                .font(.medeo(13, .regular))
                .minimumScaleFactor(0.8)
                .lineLimit(1)
            Spacer(minLength: 8)
            SpendBar(fraction: fraction, isOver: isOver)
            Text(footer)
                .font(.medeo(12, .regular))
                .minimumScaleFactor(0.8)
                .lineLimit(1)
                .padding(.top, 8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func right(_ snapshot: WidgetSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("\(snapshot.tidy(snapshot.dailyAmount)) a day")
                .font(.medeo(13, .semibold))
                .minimumScaleFactor(0.7)
                .lineLimit(1)
            Text("Next bill")
                .font(.medeo(12, .regular))
                .padding(.top, 8)
            Text(billLine(snapshot))
                .font(.medeo(13, .semibold))
                .minimumScaleFactor(0.7)
                .lineLimit(1)
            Spacer(minLength: 4)
            Link(destination: URL(string: "moneyapp://add")!) {
                Image(systemName: "plus")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(WidgetPalette.violet)
                    .frame(width: 44, height: 44)
                    .background(Circle().fill(.white))
            }
            .accessibilityLabel("Add payment")
        }
    }

    private func billLine(_ snapshot: WidgetSnapshot) -> String {
        guard let name = snapshot.nextBillName, let due = snapshot.nextBillDue else { return String(localized: "Nothing due") }
        return "\(name) · \(Self.when(due, from: entry.date))"
    }

    static func when(_ due: Date, from date: Date) -> String {
        let calendar = Calendar.current
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date),
                                           to: calendar.startOfDay(for: due)).day ?? 0
        switch days {
        case ..<1: return String(localized: "today")
        case 1: return String(localized: "tomorrow")
        case 2..<7: return due.formatted(.dateTime.weekday(.abbreviated))
        default: return due.formatted(.dateTime.month(.abbreviated).day())
        }
    }

    // What each state says. The layout stays the same so the widget doesn't jump.

    private var amount: String {
        switch entry.state {
        case .ready(let snapshot): snapshot.tidy(abs(snapshot.remainingToday))
        case .locked: "••••"
        case .cycleOver: String(localized: "Payday")
        case .noPlan: "Koppi"
        }
    }

    private var word: String {
        switch entry.state {
        case .ready(let snapshot): snapshot.isOver ? String(localized: "over today") : String(localized: "left to spend")
        case .locked: String(localized: "amounts hidden")
        case .cycleOver: String(localized: "has passed")
        case .noPlan: String(localized: "not set up yet")
        }
    }

    private var footer: String {
        switch entry.state {
        case .ready(let snapshot): snapshot.daysLine
        case .locked: String(localized: "Unlock in Koppi")
        case .cycleOver: String(localized: "Open Koppi to start")
        case .noPlan: String(localized: "Open Koppi to begin")
        }
    }

    private var fraction: Double {
        if case .ready(let snapshot) = entry.state { return snapshot.spentFraction }
        return 0
    }

    private var isOver: Bool {
        if case .ready(let snapshot) = entry.state { return snapshot.isOver }
        return false
    }
}

// MARK: - Lock Screen

private struct SpendInline: View {
    let entry: SpendEntry

    var body: some View {
        switch entry.state {
        case .ready(let snapshot):
            let amount = snapshot.tidy(abs(snapshot.remainingToday))
            if snapshot.isOver { Text("\(amount) over") } else { Text("\(amount) to spend") }
        default:
            Text("Koppi")
        }
    }
}

private struct SpendCircular: View {
    let entry: SpendEntry

    var body: some View {
        ZStack {
            AccessoryWidgetBackground()
            Circle()
                .trim(from: 0, to: fraction)
                .stroke(style: StrokeStyle(lineWidth: 4, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .padding(4)
            Text(short)
                .font(.medeo(20, .semibold))
                .minimumScaleFactor(0.5)
                .lineLimit(1)
                .padding(.horizontal, 10)
        }
        .accessibilityElement(children: .combine)
    }

    private var short: String {
        if case .ready(let snapshot) = entry.state { return snapshot.whole(abs(snapshot.remainingToday)) }
        return "••"
    }

    private var fraction: Double {
        if case .ready(let snapshot) = entry.state { return max(0.02, snapshot.spentFraction) }
        return 0
    }
}

private struct SpendRectangular: View {
    let entry: SpendEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title).font(.medeo(12, .semibold))
                Spacer(minLength: 4)
                Text(days).font(.medeo(12))
            }
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(amount)
                    .font(.medeo(28, .semibold))
                    .minimumScaleFactor(0.5)
                    .lineLimit(1)
                Text(side).font(.medeo(12))
                    .lineLimit(1)
            }
            notches
        }
        .accessibilityElement(children: .combine)
    }

    private var notches: some View {
        let filled = Int((fraction * 16).rounded())
        return HStack(spacing: 2) {
            ForEach(0..<16, id: \.self) { index in
                Capsule()
                    .frame(height: 4)
                    .opacity(index < filled ? 1 : 0.3)
            }
        }
    }

    private var title: String {
        switch entry.state {
        case .ready(let snapshot): snapshot.isOver ? String(localized: "Over today") : String(localized: "Can spend today")
        default: String(localized: "To spend")
        }
    }

    private var days: String {
        if case .ready(let snapshot) = entry.state {
            return String(localized: "\(snapshot.daysUntilPayday) days")
        }
        return ""
    }

    private var amount: String {
        if case .ready(let snapshot) = entry.state { return snapshot.tidy(abs(snapshot.remainingToday)) }
        return "••••"
    }

    private var side: String {
        switch entry.state {
        case .ready(let snapshot): snapshot.isOver ? String(localized: "over") : String(localized: "left")
        case .locked: String(localized: "Unlock to see")
        default: String(localized: "Open Koppi")
        }
    }

    private var fraction: Double {
        if case .ready(let snapshot) = entry.state { return snapshot.spentFraction }
        return 0
    }
}
