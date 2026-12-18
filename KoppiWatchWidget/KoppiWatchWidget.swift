import WidgetKit
import SwiftUI

private let violet = Color(red: 0x62 / 255, green: 0x52 / 255, blue: 0xD9 / 255)
private let violetText = Color(red: 0xB3 / 255, green: 0xAA / 255, blue: 0xFF / 255)

struct KoppiEntry: TimelineEntry {
    let date: Date
    let snapshot: WatchWidgetSnapshot
}

struct KoppiProvider: TimelineProvider {
    func placeholder(in context: Context) -> KoppiEntry {
        KoppiEntry(date: .now, snapshot: .sample)
    }

    func getSnapshot(in context: Context, completion: @escaping (KoppiEntry) -> Void) {
        completion(KoppiEntry(date: .now, snapshot: context.isPreview ? .sample : .current()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<KoppiEntry>) -> Void) {
        // The watch app reloads this whenever the number changes. Midnight is only a safety net.
        let midnight = Calendar.current.startOfDay(for: .now).addingTimeInterval(24 * 3600)
        completion(Timeline(entries: [KoppiEntry(date: .now, snapshot: .current())], policy: .after(midnight)))
    }
}

/// Ring with today's number inside.
struct CircularView: View {
    let snapshot: WatchWidgetSnapshot

    var body: some View {
        if snapshot.state == .ready {
            Gauge(value: snapshot.isOver ? 1 : snapshot.progress) {
                EmptyView()
            } currentValueLabel: {
                Text(verbatim: snapshot.amountText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.4)
            }
            .gaugeStyle(.accessoryCircularCapacity)
            .tint(snapshot.isOver ? .red : violet)
        } else {
            ZStack {
                AccessoryWidgetBackground()
                Image(systemName: snapshot.state == .locked ? "lock.fill" : "iphone")
                    .font(.title3)
            }
        }
    }
}

/// "Koppi", the number, a bar, and tomorrow.
struct RectangularView: View {
    let snapshot: WatchWidgetSnapshot

    var body: some View {
        if snapshot.state == .ready {
            ViewThatFits(in: .vertical) {
                content(showTomorrow: true)
                content(showTomorrow: false)
            }
        } else {
            VStack(alignment: .leading, spacing: 2) {
                title
                Text(verbatim: snapshot.message ?? "")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .minimumScaleFactor(0.7)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var title: some View {
        Text(verbatim: "Koppi")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(violetText)
            .widgetAccentable()
    }

    private func content(showTomorrow: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            title
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(verbatim: snapshot.amountText)
                    .font(.system(size: 26, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                Text(verbatim: snapshot.unitText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            ProgressView(value: snapshot.isOver ? 1 : snapshot.progress)
                .tint(snapshot.isOver ? .red : violet)
            if showTomorrow, let tomorrow = snapshot.tomorrowText {
                Text(verbatim: tomorrow)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct KoppiWatchWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: KoppiEntry

    var body: some View {
        switch family {
        case .accessoryRectangular:
            RectangularView(snapshot: entry.snapshot)
        default:
            CircularView(snapshot: entry.snapshot)
        }
    }
}

struct KoppiWatchWidget: Widget {
    let kind = "KoppiWatchWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: KoppiProvider()) { entry in
            KoppiWatchWidgetView(entry: entry)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("Koppi")
        .description("Money left to spend today.")
        .supportedFamilies([.accessoryCircular, .accessoryRectangular])
    }
}

#Preview("Rectangular", as: .accessoryRectangular) {
    KoppiWatchWidget()
} timeline: {
    KoppiEntry(date: .now, snapshot: .sample)
}

#Preview("Circular", as: .accessoryCircular) {
    KoppiWatchWidget()
} timeline: {
    KoppiEntry(date: .now, snapshot: .sample)
}
