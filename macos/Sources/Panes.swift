import Charts
import SwiftUI

struct PaneView: View {
    @Bindable var session: Session

    var body: some View {
        switch session.pane {
        case .files:
            if let root = session.tree?.root { FileOutline(session: session, content: .tree(root), pane: .files) }
        case .largest: FileOutline(session: session, content: .list(session.largest), pane: .largest).id(Pane.largest)
        case .search:
            if let results = session.results {
                VStack(spacing: 0) {
                    bar(results.count >= SearchQuery.limit ? "First \(results.count.formatted()) results" : Format.count(results.count, "result")) {
                        Button("Edit Search…") { session.sheet = .search }
                    }
                    if results.isEmpty { ContentUnavailableView.search(text: session.query.text).frame(maxHeight: .infinity) }
                    else { FileOutline(session: session, content: .list(results), pane: .search) }
                }
            } else {
                empty("Search this scan", "magnifyingglass", "Find files and folders by name, size or owner.", "Search…") { session.sheet = .search }
            }
        case .duplicates: duplicates
        case .permissions:
            if let findings = session.findings {
                VStack(spacing: 0) {
                    bar(Format.count(findings.count, "finding")) { Button("Save Report…") { session.save(.permissions) }.disabled(findings.isEmpty) }
                    if findings.isEmpty { ContentUnavailableView("Nothing unusual", systemImage: "checkmark.shield").frame(maxHeight: .infinity) }
                    else { FileOutline(session: session, content: .list(findings), pane: .permissions) }
                }
            } else {
                empty("Check permissions", "lock.shield", "Find items that everyone can change, that run as another user or that have a different owner than their folder.", "Check Permissions") { session.findPermissions() }
            }
        case .changes: ChangesView(session: session)
        case .age: AgeView(session: session)
        }
    }

    private func bar(_ text: String, @ViewBuilder _ actions: () -> some View) -> some View {
        HStack {
            Text(text).foregroundStyle(.secondary)
            Spacer()
            actions()
        }.padding(.horizontal, 16).padding(.vertical, 8)
    }

    private func empty(_ title: String, _ icon: String, _ text: String, _ button: String, _ action: @escaping () -> Void) -> some View {
        ContentUnavailableView {
            Label(title, systemImage: icon)
        } description: { Text(text) } actions: {
            Button(button, action: action).buttonStyle(.glassProminent).disabled(!session.idle)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var duplicates: some View {
        if let groups = session.duplicates {
            VStack(spacing: 0) {
                bar("\(Format.count(groups.count, "group")) · \(Format.size(groups.reduce(0) { $0 + $1.reclaimable })) can be freed") {
                    Button("Select Extra Copies") { session.selectExtraCopies() }.disabled(groups.isEmpty).help("Selects all but the oldest file in each group")
                    Button("Share Storage…") { session.shareDuplicates() }.disabled(groups.isEmpty || !session.canChange).help("Turns duplicates into APFS clones without removing files")
                    Button("Save Report…") { session.save(.duplicates) }.disabled(groups.isEmpty)
                }
                if groups.isEmpty { ContentUnavailableView("No duplicates", systemImage: "checkmark.circle").frame(maxHeight: .infinity) }
                else { FileOutline(session: session, content: .groups(groups), pane: .duplicates) }
            }
        } else if session.tree?.imported == true {
            ContentUnavailableView("Not available in reports", systemImage: "square.on.square", description: Text("Scan the folders on this Mac to compare files."))
        } else {
            ContentUnavailableView {
                Label("Find duplicate files", systemImage: "square.on.square")
            } description: {
                Text("MacDirStat compares the full contents of files with the same size. It skips files that are only in the cloud.")
            } actions: {
                MinimumSizePicker()
                Button("Find Duplicates") { session.findDuplicates() }.buttonStyle(.glassProminent).disabled(!session.idle)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

struct MinimumSizePicker: View {
    var title = "Smallest file"
    @AppStorage("duplicateMinimum") private var minimum = 1000
    var body: some View {
        Picker(title, selection: $minimum) {
            Text("1 byte").tag(0)
            Text("100 KB").tag(100)
            Text("1 MB").tag(1000)
            Text("10 MB").tag(10_000)
            Text("100 MB").tag(100_000)
        }.fixedSize()
    }
}

struct ChangesView: View {
    let session: Session
    @State private var selection: Set<Int> = []

    var body: some View {
        let watcher = session.watcher
        VStack(spacing: 0) {
            HStack {
                Text(watcher.running ? "Watching for changes" : "Not watching").foregroundStyle(.secondary)
                Spacer()
                Button("Clear") { watcher.clear() }.disabled(watcher.changes.isEmpty)
                Button("Refresh Changed Folders") {
                    guard let tree = session.tree else { return }
                    // Find the closest folder that is part of the scan.
                    var nodes = [Node]()
                    for folder in Set(watcher.changes.map(\.folder)) {
                        var path = folder
                        while path.count > 1 {
                            if let node = tree.find(path) { nodes.append(node); break }
                            path = (path as NSString).deletingLastPathComponent
                        }
                    }
                    watcher.clear()
                    session.refresh(nodes)
                }.disabled(watcher.changes.isEmpty || !session.canChange)
                Button(watcher.running ? "Stop" : "Start Watching") {
                    if watcher.running { watcher.stop() } else { watcher.start(session.tree?.roots.map(\.name) ?? []) }
                }.disabled(!session.canChange)
            }.padding(.horizontal, 16).padding(.vertical, 8)
            Table(watcher.changes, selection: $selection) {
                TableColumn("Time") { Text($0.date, format: .dateTime.hour().minute().second()).monospacedDigit().foregroundStyle(.secondary) }.width(80)
                TableColumn("Change", value: \.kind).width(80)
                TableColumn("Name", value: \.name).width(min: 120, ideal: 240)
                TableColumn("File Size") { Text($0.size.map(Format.size) ?? "").monospacedDigit().foregroundStyle(.secondary) }.width(80)
                TableColumn("Location") { Text($0.folder).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary) }
            }
            .scrollContentBackground(.hidden).alternatingRowBackgrounds(.disabled)
            .contextMenu(forSelectionType: Int.self) { ids in
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting(watcher.changes.filter { ids.contains($0.id) && Cleanup.exists($0.path) }.map { URL(fileURLWithPath: $0.path) })
                }
            }
            .overlay { if watcher.changes.isEmpty { ContentUnavailableView(watcher.running ? "No changes yet" : "See files change while you work", systemImage: Pane.changes.icon) } }
        }
    }
}

struct AgeView: View {
    let session: Session
    @AppStorage("ageHot") private var hot = 30
    @AppStorage("ageCool") private var cool = 90
    @AppStorage("ageCold") private var cold = 365
    @AppStorage("costHot") private var costHot = 0.03
    @AppStorage("costCool") private var costCool = 0.02
    @AppStorage("costCold") private var costCold = 0.01
    @AppStorage("costArchive") private var costArchive = 0.005
    @State private var age: StorageAge?

    private struct Key: Equatable { let revision: Int; let days: [Int] }
    private var days: [Int] { [hot, max(hot, cool), max(hot, cool, cold)] }

    var body: some View {
        let limits = days, prices = [costHot, costCool, costCold, costArchive]
        let ranges = ["Changed in the last \(limits[0]) days", "\(limits[0])–\(limits[1]) days ago", "\(limits[1])–\(limits[2]) days ago", "More than \(limits[2]) days ago"]
        ScrollView {
            if let age {
                VStack(alignment: .leading, spacing: 16) {
                    Chart(age.tiers) { tier in
                        BarMark(x: .value("Size", tier.bytes), y: .value("Tier", tier.name), height: .fixed(18)).cornerRadius(5)
                            .annotation(position: .trailing) { Text(Format.size(tier.bytes)).font(.caption).foregroundStyle(.secondary) }
                    }
                    .chartXAxis(.hidden).chartYAxis { AxisMarks(preset: .aligned, position: .leading) { AxisValueLabel(centered: true).font(.callout) } }.chartXScale(range: .plotDimension(endPadding: 70)).frame(height: 130)
                    Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 9) {
                        GridRow {
                            Text("Tier"); Text("Files"); Text("Price per GB"); Text("Per month"); Text("Last change")
                        }.font(.callout).foregroundStyle(.secondary)
                        ForEach(age.tiers) { tier in
                            GridRow {
                                Text(tier.name).fontWeight(.medium)
                                Text(tier.files.formatted()).monospacedDigit()
                                TextField("Price", value: [$costHot, $costCool, $costCold, $costArchive][tier.id], format: .number.precision(.fractionLength(0...4))).frame(width: 70).labelsHidden()
                                Text(Double(tier.bytes) / 1e9 * prices[tier.id], format: .currency(code: Locale.current.currency?.identifier ?? "USD")).monospacedDigit()
                                Text(ranges[tier.id]).foregroundStyle(.secondary)
                            }
                        }
                    }
                    HStack(spacing: 16) {
                        Stepper("Hot: \(hot) days", value: $hot, in: 1...3650)
                        Stepper("Cool: \(cool) days", value: $cool, in: 1...3650, step: 5)
                        Stepper("Cold: \(cold) days", value: $cold, in: 1...7300, step: 5)
                    }.font(.callout)
                    Text("An estimate of what these files would cost in cloud storage. Edit the prices to match your provider.").font(.caption).foregroundStyle(.secondary)
                }.padding(18).frame(maxWidth: 760)
            }
        }
        .frame(maxWidth: .infinity)
        .onAppear(perform: calculate)
        .onChange(of: Key(revision: session.revision, days: limits)) { calculate() }
    }

    private func calculate() { age = session.graphRoot.map { StorageAge($0, days: days, logical: session.tree?.useLogical ?? false) } }
}

struct InspectorView: View {
    let session: Session
    @Binding var highlight: Int32?
    @State private var tab = "Types"

    var body: some View {
        VStack(spacing: 0) {
            Picker("Inspector", selection: $tab) {
                Text("File Types").tag("Types")
                Text("Details").tag("Details")
            }.viewSwitcher().labelsHidden().padding(10)
            if tab == "Types" { types } else { DetailsView(session: session) }
        }
    }

    private var types: some View {
        let _ = session.revision
        let logical = session.tree?.useLogical ?? false
        let total = max(1, session.tree?.used(logical) ?? 1)
        return List(selection: $highlight) {
            ForEach(session.tree?.types.prefix(500) ?? []) { type in
                HStack(spacing: 9) {
                    RoundedRectangle(cornerRadius: 4).fill(Color(cgColor: GraphPreset.calm.look.flat(type.color))).frame(width: 15, height: 15)
                        .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(.primary.opacity(0.15)) }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(type.title).lineLimit(1)
                        Text(Format.count(type.files, "file")).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    VStack(alignment: .trailing, spacing: 1) {
                        Text(Format.size(type.size(logical)))
                        Text(Double(type.size(logical)) / Double(total), format: .percent.precision(.fractionLength(1))).font(.caption).foregroundStyle(.secondary)
                    }.monospacedDigit()
                }
                .tag(type.id).accessibilityElement(children: .combine)
                .contextMenu {
                    if !type.name.isEmpty {
                        Button("Find “.\(type.name)” Files") {
                            session.search(SearchQuery(text: "*." + type.name, mode: .wildcard, target: .files))
                        }
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .safeAreaInset(edge: .bottom) {
            if highlight != nil { Button("Show All Types") { highlight = nil }.buttonStyle(.glass).padding(10) }
        }
        .help("Select a type to highlight it in the graph")
    }
}

struct DetailsView: View {
    let session: Session
    @State private var hash = ""
    @State private var hashing = false

    var body: some View {
        let _ = session.revision
        if let node = session.selection.first, session.selection.count == 1 {
            Form {
                Section {
                    HStack(spacing: 12) {
                        Image(nsImage: Icons.image(node)).resizable().frame(width: 44, height: 44)
                        VStack(alignment: .leading) {
                            Text(node.displayName).font(.headline).lineLimit(3).textSelection(.enabled)
                            Text(kind(node)).font(.callout).foregroundStyle(.secondary)
                        }
                    }
                }
                Section {
                    LabeledContent("Size on disk", value: Format.size(node.physical))
                    LabeledContent("File size", value: Format.size(node.logical))
                    if !node.isLeaf {
                        LabeledContent("Files", value: node.files.formatted())
                        LabeledContent("Folders", value: node.folders.formatted())
                    }
                    if node.isReal {
                        LabeledContent("Last change", value: Format.date(node.modified))
                        LabeledContent("Owner", value: Owners.name(node.owner))
                        LabeledContent("Permissions") { Text(Permissions.text(node)).monospaced() }
                    }
                }
                if node.isReal {
                    if session.tree?.imported == false, let list = Permissions.accessList(node.path) {
                        Section("Access Control List") { Text(list).font(.caption).textSelection(.enabled) }
                    }
                    Section("Location") { Text(node.path).font(.callout).textSelection(.enabled) }
                    if node.kind == .file, session.tree?.imported == false, node.flags.isDisjoint(with: [.cloudOnly, .symlink]) {
                        Section("SHA-256") {
                            if hash.isEmpty {
                                Button(hashing ? "Calculating…" : "Calculate") { calculate(node) }.disabled(hashing)
                            } else { Text(hash).font(.caption.monospaced()).textSelection(.enabled) }
                        }
                    }
                }
            }
            .formStyle(.grouped).scrollContentBackground(.hidden)
            .onChange(of: ObjectIdentifier(node)) { hash = ""; hashing = false }
        } else {
            ContentUnavailableView(session.selection.isEmpty ? "No selection" : Format.count(session.selection.count, "item") + " selected", systemImage: "info.circle").frame(maxHeight: .infinity)
        }
    }

    private func kind(_ node: Node) -> String {
        switch node.kind {
        case .volume: "Volume"
        case .folder: "Folder"
        case .free: "Available space"
        case .unknown: "Snapshots, other volumes, purgeable space and items that can’t be read"
        case .computer: "Several locations"
        case .file: node.flags.contains(.symlink) ? "Symbolic link" : UTTypeName.text(node.name)
        }
    }

    private func calculate(_ node: Node) {
        hashing = true
        let path = node.path
        Task {
            let result = await Task.detached { Duplicates.hash(path) }.value
            guard hashing, session.selection.first === node else { return }
            hash = result ?? "This file can’t be read."
            hashing = false
        }
    }
}

struct SearchSheet: View {
    let session: Session
    @Environment(\.dismiss) private var dismiss
    @State private var query = SearchQuery()
    @State private var minimum = ""
    @State private var maximum = ""

    var body: some View {
        VStack(spacing: 0) {
            Form {
                TextField("Name", text: $query.text)
                Picker("Match", selection: $query.mode) { ForEach(SearchQuery.Mode.allCases) { Text($0.rawValue).tag($0) } }
                Picker("Find", selection: $query.target) { ForEach(SearchQuery.Target.allCases) { Text($0.rawValue).tag($0) } }
                Toggle("Match uppercase and lowercase", isOn: $query.caseSensitive)
                Toggle("Search the whole path", isOn: $query.wholePath)
                Section {
                    TextField("At least (MB)", text: $minimum)
                    TextField("At most (MB)", text: $maximum)
                    TextField("Owner", text: $query.owner)
                }
            }.formStyle(.grouped)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Search") {
                    query.minimum = bytes(minimum)
                    query.maximum = bytes(maximum)
                    dismiss()
                    session.search(query)
                }.keyboardShortcut(.defaultAction)
            }.padding(20)
        }
        .frame(width: 460, height: 440)
        .onAppear {
            query = session.query
            if !session.searchText.isEmpty { query.text = session.searchText }
            minimum = text(query.minimum)
            maximum = text(query.maximum)
        }
    }

    private func bytes(_ text: String) -> Int64 {
        let value = (try? Double(text, format: .number)) ?? 0
        return value > 0 && value < 1e12 ? Int64(value * 1_000_000) : 0
    }
    private func text(_ bytes: Int64) -> String { bytes == 0 ? "" : (Double(bytes) / 1_000_000).formatted() }
}

struct DatesSheet: View {
    let session: Session
    @Environment(\.dismiss) private var dismiss
    @State private var modified = Date()
    @State private var created = Date()
    @State private var changesCreated = false

    var body: some View {
        VStack(spacing: 0) {
            Form {
                DatePicker("Last change", selection: $modified)
                Toggle("Also set the creation date", isOn: $changesCreated)
                if changesCreated { DatePicker("Created", selection: $created) }
            }.formStyle(.grouped)
            HStack {
                Text(Format.count(session.removable.count, "item")).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Set Dates") { dismiss(); session.setDates(modified: modified, created: changesCreated ? created : nil) }.keyboardShortcut(.defaultAction)
            }.padding(20)
        }
        .frame(width: 420, height: 240)
        .onAppear { if let node = session.removable.first { modified = Date(timeIntervalSince1970: TimeInterval(node.modified)) } }
    }
}
