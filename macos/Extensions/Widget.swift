import SwiftUI
import WidgetKit

@main
struct Widgets: WidgetBundle {
    var body: some Widget { FreeSpaceWidget() }
}

struct FreeSpaceWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "FreeSpace", provider: Provider()) { FreeSpaceView(entry: $0) }
            .configurationDisplayName("Free Space")
            .description("Shows how full your disks are.")
            .supportedFamilies([.systemSmall, .systemMedium])
    }
}

struct Entry: TimelineEntry {
    let date: Date
    let disks: [Disk]
}

struct Provider: TimelineProvider {
    func placeholder(in context: Context) -> Entry { Entry(date: Date(), disks: [Disk(path: "/", name: "Macintosh HD", total: 1_000_000_000_000, free: 420_000_000_000)]) }
    func getSnapshot(in context: Context, completion: @escaping (Entry) -> Void) { completion(Entry(date: Date(), disks: Disk.all())) }
    func getTimeline(in context: Context, completion: @escaping (Timeline<Entry>) -> Void) {
        completion(Timeline(entries: [Entry(date: Date(), disks: Disk.all())], policy: .after(Date(timeIntervalSinceNow: 30 * 60))))
    }
}

struct FreeSpaceView: View {
    let entry: Entry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        Group {
            if let first = entry.disks.first {
                HStack(spacing: 18) {
                    ring(first)
                    if family == .systemMedium { list }
                }
            }
        }.containerBackground(.background, for: .widget)
    }

    private func color(_ disk: Disk) -> Color { disk.used > 0.9 ? .red : .accentColor }

    private func ring(_ disk: Disk) -> some View {
        VStack(spacing: 8) {
            ZStack {
                Circle().stroke(.quaternary, lineWidth: 10)
                Circle().trim(from: 0, to: disk.used).stroke(color(disk), style: StrokeStyle(lineWidth: 10, lineCap: .round)).rotationEffect(.degrees(-90)).widgetAccentable()
                VStack(spacing: 0) {
                    Text(disk.free, format: .byteCount(style: .file)).font(.headline.monospacedDigit()).minimumScaleFactor(0.6).lineLimit(1)
                    Text("free").font(.caption2).foregroundStyle(.secondary)
                }.padding(14)
            }.aspectRatio(1, contentMode: .fit)
            Text(disk.name).font(.caption).lineLimit(1).foregroundStyle(.secondary)
        }.accessibilityElement(children: .combine)
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(entry.disks.prefix(3)) { disk in
                VStack(alignment: .leading, spacing: 3) {
                    Text(disk.name).font(.callout.weight(.medium)).lineLimit(1)
                    ProgressView(value: disk.used).tint(color(disk))
                    Text("\(disk.free.formatted(.byteCount(style: .file))) free of \(disk.total.formatted(.byteCount(style: .file)))").font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                }.accessibilityElement(children: .combine)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
