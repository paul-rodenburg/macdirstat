import SwiftUI

// MARK: Unused files

struct UnusedOptions: View {
    let session: Session
    @AppStorage("unusedMinimum") private var minimum = 100
    @AppStorage("unusedMonths") private var months = 12

    var body: some View {
        StepSlider(title: String(localized: "Not used for"), steps: Steps.months, name: Steps.month, value: $months).onChange(of: months) { session.optionsChanged() }
        StepSlider(title: String(localized: "Larger than"), steps: Steps.unused, name: Steps.megabytes, value: $minimum).onChange(of: minimum) { session.optionsChanged() }
    }
}

struct UnusedOptionsButton: View {
    let session: Session
    @AppStorage("unusedMinimum") private var minimum = 100
    @AppStorage("unusedMonths") private var months = 12

    var body: some View {
        OptionsButton(summary: Steps.month(months) + " · " + Steps.megabytes(minimum), all: [Steps.months.map(Steps.month).widest + " · " + Steps.unused.map(Steps.megabytes).widest]) { UnusedOptions(session: session) }
    }
}

// MARK: Comparison

struct CompareView: View {
    let session: Session
    @State private var selection: Set<Difference.ID> = []

    var body: some View {
        let entries = session.earlierScans
        if let comparison = session.comparison {
            VStack(spacing: 0) {
                HStack {
                    Text("\(comparison.before.formatted(Localization.shared.state.dates)) → \(comparison.after.formatted(Localization.shared.state.dates))").foregroundStyle(.secondary).lineLimit(1)
                    Text(signed(comparison.change)).fontWeight(.medium).foregroundStyle(color(comparison.change)).monospacedDigit()
                    Spacer()
                    chooser(entries)
                }.padding(.horizontal, 16).padding(.vertical, 8)
                Table(of: Difference.self, selection: $selection) {
                    TableColumn("Name") { item in
                        HStack(spacing: 6) {
                            Image(nsImage: Icons.image(path: item.path, folder: item.folder)).resizable().frame(width: 16, height: 16)
                            Text(item.name).lineLimit(1).truncationMode(.middle)
                            if item.status != .changed {
                                Text(item.status == .added ? "New" : "Removed").font(.caption).padding(.horizontal, 6).padding(.vertical, 1)
                                    .background(.quaternary, in: .capsule).foregroundStyle(.secondary)
                            }
                        }.help(item.path)
                    }.width(min: 220, ideal: 380)
                    TableColumn("Change") { Text(signed($0.change)).foregroundStyle(color($0.change)).monospacedDigit() }.width(min: 80, ideal: 100).alignment(.trailing)
                    TableColumn("Before") { Text($0.status == .added ? "–" : Format.size($0.before)).foregroundStyle(.secondary).monospacedDigit() }.width(min: 70, ideal: 90).alignment(.trailing)
                    TableColumn("After") { Text($0.status == .removed ? "–" : Format.size($0.after)).foregroundStyle(.secondary).monospacedDigit() }.width(min: 70, ideal: 90).alignment(.trailing)
                } rows: {
                    OutlineGroup(comparison.rows, children: \.children) { TableRow($0) }
                }
                .scrollContentBackground(.hidden).alternatingRowBackgrounds(.disabled)
                .background(ColumnHelp(texts: [
                    Column.name.help, String(localized: "How much larger or smaller the item is in the newer scan."),
                    String(localized: "The size in the older scan."), String(localized: "The size in the newer scan.")
                ]))
                .contextMenu(forSelectionType: Difference.ID.self) { ids in
                    let items = find(ids, in: comparison.items)
                    let nodes = items.compactMap { session.tree?.find($0.path) }
                    Button("Show in All Files") { session.pane = .files; session.selection = nodes }.disabled(nodes.isEmpty)
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(items.filter { Cleanup.exists($0.path) }.map { URL(fileURLWithPath: $0.path) }) }
                        .disabled(!items.contains { Cleanup.exists($0.path) })
                }
                .overlay { if comparison.items.isEmpty { ContentUnavailableView("No differences", systemImage: "checkmark.circle", description: comparison.partial ? Text("Earlier scans only have items over 1 MB, so smaller changes don’t show.") : nil) } }
            }
        } else {
            let points = [String(localized: "Grew"), String(localized: "Shrank"), String(localized: "New"), String(localized: "Removed")]
            if let previous = entries.first {
                AutoStart(ready: session.idle, start: { session.compare(previous) }) {
                    StartPage(icon: Pane.compare.icon, title: String(localized: "Compare two scans"), text: String(localized: "See what grew, shrank, appeared or disappeared since an earlier scan of this location."), points: points,
                              button: String(localized: "Compare With Previous Scan"), start: { session.compare(previous) }) { chooser(entries) }
                }
            } else {
                StartPage(icon: Pane.compare.icon, title: String(localized: "Compare two scans"), text: String(localized: "See what grew, shrank, appeared or disappeared. MacDirStat keeps a copy of each scan, so after the next scan of this location you can compare them here. You can also use a saved report."), points: points,
                          button: String(localized: "Choose Report…"), buttonIcon: "doc", enabled: session.idle, start: session.compareReport)
            }
        }
    }

    @ViewBuilder private func chooser(_ entries: [History.Entry]) -> some View {
        if entries.isEmpty { Button("Choose Report…", action: session.compareReport).disabled(!session.idle) } else {
            Menu("Choose Scan") {
                Section("Earlier Scans") {
                    ForEach(entries) { entry in
                        Button("\(entry.date.formatted(Localization.shared.state.dates)) · \(Format.size(entry.size))") { session.compare(entry) }
                    }
                }
                Divider()
                Button("Choose Report…", action: session.compareReport)
            }.fixedSize().disabled(!session.idle)
        }
    }

    private func signed(_ bytes: Int64) -> String { bytes == 0 ? Format.size(0) : (bytes > 0 ? "+" : "−") + Format.size(abs(bytes)) }
    private func color(_ bytes: Int64) -> Color { bytes > 0 ? .orange : bytes < 0 ? .green : .secondary }

    private func find(_ ids: Set<Difference.ID>, in items: [Difference]) -> [Difference] {
        items.flatMap { (ids.contains($0.id) ? [$0] : []) + find(ids, in: $0.children ?? []) }
    }
}
