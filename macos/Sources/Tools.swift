import SwiftUI

// MARK: Unused files

struct UnusedOptions: View {
    let session: Session
    @AppStorage("unusedMinimum") private var minimum = 100
    @AppStorage("unusedMonths") private var months = 12

    var body: some View {
        Picker("Larger than", selection: $minimum) {
            ForEach([10, 50, 100, 500, 1000], id: \.self) { Text(Format.size(Int64($0) * 1_000_000)).tag($0) }
        }.fixedSize()
        Picker("Not used for", selection: $months) {
            Text("3 months").tag(3)
            Text("6 months").tag(6)
            Text("1 year").tag(12)
            Text("2 years").tag(24)
        }.fixedSize()
        .onChange(of: minimum) { again() }
        .onChange(of: months) { again() }
    }

    private func again() { if session.unused != nil { session.findUnused() } }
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
            ContentUnavailableView {
                Label("Compare two scans", systemImage: Pane.compare.icon)
            } description: {
                Text(entries.isEmpty ? String(localized: "See what grew, shrank, appeared or disappeared. MacDirStat keeps a copy of each scan, so after the next scan of this location you can compare them here. You can also use a saved report.")
                     : String(localized: "See what grew, shrank, appeared or disappeared since an earlier scan of this location."))
            } actions: {
                if entries.isEmpty { chooser(entries).buttonStyle(.glassProminent) } else {
                    Button("Compare With Previous Scan") { session.compare(entries[0]) }.buttonStyle(.glassProminent).disabled(!session.idle)
                    chooser(entries)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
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

// MARK: App leftovers

@MainActor @Observable
final class LeftoverSearch {
    static let shared = LeftoverSearch()
    private(set) var apps: [Leftover]?
    private(set) var searching = false
    var chosen = Set<String>()

    func run() {
        guard !searching else { return }
        searching = true
        chosen = []
        Task {
            apps = await Task.detached(priority: .userInitiated) { Leftovers.find(installed: Leftovers.installed(), progress: TaskProgress()) }.value
            searching = false
        }
    }

    // Takes deleted items out of the list.
    func update() {
        guard let old = apps else { return }
        apps = old.compactMap { app in
            var app = app
            app.items.removeAll { !Cleanup.exists($0.path) }
            return app.items.isEmpty ? nil : app
        }
        chosen.formIntersection(apps!.map(\.id))
    }

    var requests: [DeletionQueue.Request] {
        (apps ?? []).filter { chosen.contains($0.id) }.flatMap(\.items).map { .init(path: $0.path, folder: $0.folder, size: $0.size, count: $0.count + 1) }
    }
}

struct LeftoversView: View {
    @Bindable private var search = LeftoverSearch.shared

    var body: some View {
        Group {
            if search.searching {
                VStack(spacing: 12) { ProgressView(); Text("Looking for files of deleted apps…").foregroundStyle(.secondary) }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let apps = search.apps, !apps.isEmpty { list(apps) } else {
                ContentUnavailableView {
                    Label(search.apps == nil ? String(localized: "Find files of deleted apps") : String(localized: "No leftovers"), systemImage: search.apps == nil ? "puzzlepiece.extension" : "checkmark.circle")
                } description: {
                    Text("Deleting an app leaves its settings, caches and data in your Library folder. MacDirStat looks for files whose app isn’t on this Mac.")
                } actions: { Button(search.apps == nil ? String(localized: "Find Leftovers") : String(localized: "Search Again")) { search.run() }.buttonStyle(.glassProminent) }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onChange(of: DeletionQueue.shared.revision) { search.update() }
    }

    private func list(_ apps: [Leftover]) -> some View {
        let chosen = apps.filter { search.chosen.contains($0.id) }
        return VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text(chosen.isEmpty ? Format.count(apps.count, "app") + " · " + Format.size(apps.reduce(0) { $0 + $1.size })
                     : String(localized: "\(Format.count(chosen.count, "app")) selected · \(Format.size(chosen.reduce(0) { $0 + $1.size }))")).foregroundStyle(.secondary).monospacedDigit()
                Spacer()
                Button("Search Again", systemImage: "arrow.clockwise") { search.run() }.labelStyle(.iconOnly).help("Search Again")
                Button("Add to Deletion Queue") { DeletionQueue.shared.add(search.requests, .trash, review: true); search.chosen = [] }.disabled(chosen.isEmpty)
                Button("Move to Trash…") { trash(chosen) }.buttonStyle(.glassProminent).disabled(chosen.isEmpty)
            }.padding(.horizontal, 16).padding(.vertical, 8)
            List {
                section(String(localized: "App not found"), apps.filter { !$0.uncertain })
                section(String(localized: "Check first: may still be in use"), apps.filter(\.uncertain))
            }.scrollContentBackground(.hidden)
            Text("Look through the files before you delete them. Apps on disks that aren’t connected also seem deleted, and an app you install again starts without its old settings.")
                .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 16).padding(.vertical, 8).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private func section(_ title: String, _ apps: [Leftover]) -> some View {
        if !apps.isEmpty {
            Section(title) {
                ForEach(apps) { app in
                    DisclosureGroup {
                        ForEach(app.items) { item in
                            HStack(spacing: 8) {
                                Image(nsImage: Icons.image(path: item.path, folder: item.folder)).resizable().frame(width: 16, height: 16)
                                Text((item.path as NSString).abbreviatingWithTildeInPath).lineLimit(1).truncationMode(.middle)
                                Spacer(minLength: 8)
                                Text(Format.size(item.size)).foregroundStyle(.secondary).monospacedDigit()
                            }
                            .help(item.path)
                            .contextMenu { Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)]) } }
                        }
                    } label: {
                        HStack(spacing: 10) {
                            Toggle(app.name, isOn: Binding(get: { search.chosen.contains(app.id) }, set: { if $0 { search.chosen.insert(app.id) } else { search.chosen.remove(app.id) } })).labelsHidden().toggleStyle(.checkbox)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(app.name).fontWeight(.medium)
                                Text(app.id).font(.caption).foregroundStyle(.secondary)
                                if app.uncertain {
                                    Text(app.shared ? "The developer has other apps on this Mac." : "Changed in the last 30 days.").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer(minLength: 8)
                            Text(Format.date(app.modified)).font(.caption).foregroundStyle(.secondary).help("Last change")
                            Text(Format.size(app.size)).monospacedDigit().frame(minWidth: 70, alignment: .trailing)
                        }.padding(.vertical, 3)
                    }
                }
            }
        }
    }

    private func trash(_ apps: [Leftover]) {
        let names = apps.prefix(8).map { "• " + $0.name + " (" + $0.id + ")" }.joined(separator: "\n") + (apps.count > 8 ? "\n" + String(localized: "And \(apps.count - 8) more.") : "")
        guard Session.confirm(String(localized: "Move the files of these apps to the Trash?"), names + "\n\n" + String(localized: " The space becomes available when you empty the Trash.").trimmingCharacters(in: .whitespaces), String(localized: "Move to Trash")) else { return }
        DeletionQueue.shared.add(search.requests, .trash)
    }
}
