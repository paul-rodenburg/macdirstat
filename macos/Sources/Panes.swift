import SwiftUI

struct PaneView: View {
    @Bindable var session: Session

    var body: some View {
        if session.tree?.isRemote == true && [.permissions, .changes, .duplicates, .unused].contains(session.pane) {
            ContentUnavailableView(session.tree?.isDevice == true ? String(localized: "Unavailable for MTP devices") : String(localized: "Unavailable for servers"), systemImage: session.tree?.isDevice == true ? "cable.connector" : "cloud",
                                   description: Text("This tool needs local files."))
        } else {
            localPane
        }
    }

    @ViewBuilder private var localPane: some View {
        switch session.pane {
        case .files:
            if let root = session.tree?.root { FileOutline(session: session, content: .tree(root), pane: .files) }
        case .largest: FileOutline(session: session, content: .list(session.largest), pane: .largest).id(Pane.largest)
        case .search:
            if let results = session.results {
                VStack(spacing: 0) {
                    bar(results.count >= SearchQuery.limit ? String(localized: "First \(results.count.formatted()) results") : Format.count(results.count, "result")) {
                        if session.savedSearch == nil {
                            Button("Save Search…") {
                                if let name = SavedSearches.askName(session.query.text) { session.mark(SavedSearches.shared.add(name, session.query)) }
                            }
                        }
                        Button("Edit Search…") { session.sheet = .search }
                    }
                    if results.isEmpty { ContentUnavailableView.search(text: session.query.text).frame(maxHeight: .infinity) }
                    else { FileOutline(session: session, content: .list(results), pane: .search) }
                }
            } else {
                SearchStart(session: session)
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
                AutoStart(ready: session.idle, start: session.findPermissions) {
                    StartPage(icon: "lock.shield", title: String(localized: "Check permissions"), text: String(localized: "Find items that everyone can change, that run as another user or that have a different owner than their folder."),
                              button: String(localized: "Check Permissions"), start: session.findPermissions)
                }
            }
        case .changes: ChangesView(session: session)
        case .unused: unused
        case .compare: CompareView(session: session)
        }
    }

    @ViewBuilder private var unused: some View {
        if let files = session.unused {
            VStack(spacing: 0) {
                HStack {
                    Text(Format.count(files.count, "file") + " · " + Format.size(files.reduce(0) { $0 + $1.physical })).foregroundStyle(.secondary).lineLimit(1)
                    Spacer(minLength: 8)
                    UnusedOptionsButton(session: session)
                }.padding(.horizontal, 16).padding(.vertical, 8)
                if files.isEmpty { ContentUnavailableView("No unused files", systemImage: "checkmark.circle").frame(maxHeight: .infinity) }
                else { FileOutline(session: session, content: .list(files), pane: .unused).id(Pane.unused) }
            }
        } else if session.tree?.imported == true {
            ContentUnavailableView("Not available in reports", systemImage: Pane.unused.icon, description: Text("Scan the folders on this Mac to find unused files."))
        } else {
            StartPage(icon: Pane.unused.icon, title: String(localized: "Find large files you no longer use"), text: String(localized: "Lists large files and apps that nobody opened or changed for a long time. Files that belong to macOS or to apps are left out."),
                      points: [String(localized: "Large files"), String(localized: "Apps")], button: String(localized: "Find Unused Files"), enabled: session.canChange, start: session.findUnused) {
                VStack(spacing: 18) { UnusedOptions(session: session) }
            }
        }
    }

    private func bar(_ text: String, @ViewBuilder _ actions: () -> some View) -> some View {
        // A row that is too wide would push the whole page aside, so the buttons become a menu then.
        ViewThatFits(in: .horizontal) {
            HStack {
                Text(text).foregroundStyle(.secondary).lineLimit(1).fixedSize()
                Spacer()
                actions()
            }
            HStack {
                Text(text).foregroundStyle(.secondary).lineLimit(1).frame(minWidth: 0, alignment: .leading)
                Spacer(minLength: 8)
                Menu("More Options…", systemImage: "ellipsis") { actions() }.labelStyle(.iconOnly).menuIndicator(.hidden).buttonStyle(.glass).buttonBorderShape(.circle).fixedSize()
            }
        }.padding(.horizontal, 16).padding(.vertical, 8)
    }

    private var duplicates: some View {
        VStack(spacing: 0) {
            // Before a search the choice is part of the start page.
            if session.groups != nil {
                HStack {
                    DuplicateKind(session: session)
                    Spacer(minLength: 8)
                    DuplicateOptionsButton(session: session).id(session.minimumKey)
                }.padding(.horizontal, 16).padding(.top, 10)
            }
            switch session.compared {
            case .files: duplicateFiles
            case .folders: duplicateFolders
            case .photos: similarPhotos
            }
        }
    }

    private func duplicateStart(_ title: String, _ text: String, points: [String] = [String(localized: "Same size"), String(localized: "Same contents"), String(localized: "Extra copies")],
                                icon: String = Pane.duplicates.icon, button: String = String(localized: "Find Duplicates")) -> some View {
        StartPage(icon: icon, title: title, text: text, points: points,
                  button: button, enabled: session.canChange, start: session.findDuplicates) {
            VStack(spacing: 18) {
                DuplicateKind(session: session)
                DuplicateOptions(session: session).id(session.minimumKey)
            }
        }
    }

    @ViewBuilder private var similarPhotos: some View {
        if let groups = session.similarPhotos {
            VStack(spacing: 0) {
                bar(String(localized: "\(Format.count(groups.count, "group")) · \(Format.size(groups.reduce(0) { $0 + $1.reclaimable })) can be freed")) {
                    Button("Select Extra Copies") { session.selectExtraCopies() }.disabled(groups.isEmpty).help("Selects all but the largest photo in each group")
                }
                if groups.isEmpty { ContentUnavailableView("No similar photos", systemImage: "checkmark.circle").frame(maxHeight: .infinity) }
                else { FileOutline(session: session, content: .groups(groups), pane: .duplicates, thumbnails: true).id("photos") }
            }
        } else if session.tree?.imported == true {
            ContentUnavailableView("Not available in reports", systemImage: "photo.on.rectangle.angled", description: Text("Scan the folders on this Mac to compare files.")).frame(maxHeight: .infinity)
        } else {
            duplicateStart(String(localized: "Find similar photos"), String(localized: "Finds photos that look nearly the same. They are compared on this Mac. Photos in a photo library, inside apps or only in the cloud are left out."),
                           points: [String(localized: "Bursts"), String(localized: "Edited versions"), String(localized: "Other sizes")], icon: "photo.on.rectangle.angled", button: String(localized: "Find Similar Photos"))
        }
    }

    @ViewBuilder private var duplicateFolders: some View {
        if let groups = session.duplicateFolders {
            VStack(spacing: 0) {
                bar(String(localized: "\(Format.count(groups.count, "group")) · \(Format.size(groups.reduce(0) { $0 + $1.reclaimable })) can be freed")) {
                    Button("Select Extra Copies") { session.selectExtraCopies() }.disabled(groups.isEmpty).help("Selects all but the oldest folder in each group")
                }
                if groups.isEmpty { ContentUnavailableView("No duplicates", systemImage: "checkmark.circle").frame(maxHeight: .infinity) }
                else { FileOutline(session: session, content: .groups(groups), pane: .duplicates).id("folders") }
            }
        } else if session.tree?.imported == true {
            ContentUnavailableView("Not available in reports", systemImage: "square.on.square", description: Text("Scan the folders on this Mac to compare files.")).frame(maxHeight: .infinity)
        } else {
            duplicateStart(String(localized: "Find duplicate folders"), String(localized: "Finds folders with exactly the same files and subfolders. Folders with items that can’t be read or that are only in the cloud are left out."))
        }
    }

    @ViewBuilder private var duplicateFiles: some View {
        if let groups = session.duplicates {
            VStack(spacing: 0) {
                bar(String(localized: "\(Format.count(groups.count, "group")) · \(Format.size(groups.reduce(0) { $0 + $1.reclaimable })) can be freed")) {
                    Button("Select Extra Copies") { session.selectExtraCopies() }.disabled(groups.isEmpty).help("Selects all but the oldest file in each group")
                    Button("Share Storage…") { session.shareDuplicates() }.disabled(groups.isEmpty || !session.canChange).help("Turns duplicates into APFS clones without removing files")
                    Button("Save Report…") { session.save(.duplicates) }.disabled(groups.isEmpty)
                }
                if groups.isEmpty { ContentUnavailableView("No duplicates", systemImage: "checkmark.circle").frame(maxHeight: .infinity) }
                else { FileOutline(session: session, content: .groups(groups), pane: .duplicates).id("files") }
            }
        } else if session.tree?.imported == true {
            ContentUnavailableView("Not available in reports", systemImage: "square.on.square", description: Text("Scan the folders on this Mac to compare files."))
        } else {
            duplicateStart(String(localized: "Find duplicate files"), String(localized: "MacDirStat compares the full contents of files with the same size. It skips files that are only in the cloud."))
        }
    }
}

struct DuplicateKind: View {
    @Bindable var session: Session
    var body: some View {
        GlassSwitch(title: "Duplicates", selection: $session.compared, items: [(.files, "Files"), (.folders, "Folders"), (.photos, "Similar Photos")], padding: 16).disabled(!session.idle)
    }
}

struct DuplicateOptions: View {
    let session: Session
    @AppStorage private var minimum: Int
    init(session: Session) {
        self.session = session
        _minimum = AppStorage(wrappedValue: 1000, session.minimumKey)
    }
    var body: some View {
        StepSlider(title: String(localized: "Larger than"), steps: Steps.duplicates, name: Steps.kilobytes, value: $minimum)
            .onChange(of: minimum) { session.optionsChanged() }
    }
}

private struct DuplicateOptionsButton: View {
    let session: Session
    @AppStorage private var minimum: Int
    init(session: Session) {
        self.session = session
        _minimum = AppStorage(wrappedValue: 1000, session.minimumKey)
    }
    var body: some View {
        OptionsButton(summary: String(localized: "Larger than") + " " + Steps.kilobytes(minimum), all: Steps.duplicates.map { String(localized: "Larger than") + " " + Steps.kilobytes($0) }) { DuplicateOptions(session: session) }
    }
}

// Finding by name starts here. The sheet has the other conditions.
private struct SearchStart: View {
    @Bindable var session: Session
    @FocusState private var focused: Bool

    private func search() {
        guard session.idle, !session.searchText.isEmpty else { return }
        var query = session.query
        query.text = session.searchText
        session.search(query)
    }

    var body: some View {
        StartPage(icon: "magnifyingglass", title: String(localized: "Search this scan"), text: String(localized: "Find files and folders by name, size or owner."),
                  points: [String(localized: "Name"), String(localized: "Size"), String(localized: "Category"), String(localized: "Owner")],
                  button: String(localized: "Search"), buttonIcon: "magnifyingglass", enabled: session.idle && !session.searchText.isEmpty, start: search) {
            VStack(spacing: 14) {
                GlassSearchField(text: $session.searchText, prompt: "Name", height: 40, submit: search).font(.title3).focused($focused)
                Button("More Options…") { session.sheet = .search }.buttonStyle(.link).disabled(!session.idle)
            }
        }
        // Typing can begin right after a click. With the arrow keys, the sidebar keeps the keyboard.
        .onAppear { if [.leftMouseDown, .leftMouseUp].contains(NSApp.currentEvent?.type) { focused = true } }
    }
}

struct HashPicker: View {
    @AppStorage("duplicateHash") private var algorithm = DuplicateHash.sha256
    var body: some View {
        Picker("Duplicate hash", selection: $algorithm) {
            ForEach(DuplicateHash.allCases, id: \.self) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
        }
    }
}

struct MinimumSizePicker: View {
    var title = String(localized: "Smallest file")
    @AppStorage("duplicateMinimum") private var minimum = 1000
    var body: some View {
        Picker(title, selection: $minimum) {
            Text("1 byte").tag(0)
            Text("100 KB").tag(100)
            Text("1 MB").tag(1000)
            Text("10 MB").tag(10_000)
            Text("100 MB").tag(100_000)
        }
    }
}

struct ChangesView: View {
    let session: Session
    @State private var selection: Set<Int> = []
    @State private var opened = false

    var body: some View {
        let watcher = session.watcher
        VStack(spacing: 0) {
            HStack {
                Text(watcher.running ? String(localized: "Watching for changes") : String(localized: "Not watching")).foregroundStyle(.secondary)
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
                Button(watcher.running ? String(localized: "Stop") : String(localized: "Start Watching")) {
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
            .background(ColumnHelp(texts: [
                String(localized: "When MacDirStat noticed the change."), String(localized: "What happened to the item."),
                Column.name.help, Column.logical.help, Column.path.help
            ]))
            .contextMenu(forSelectionType: Int.self) { ids in
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting(watcher.changes.filter { ids.contains($0.id) && Cleanup.exists($0.path) }.map { URL(fileURLWithPath: $0.path) })
                }
            }
            .task(id: session.canChange) {
                guard session.canChange, !opened else { return }
                opened = true
                // Watching begins when this opens, unless it was stopped with a list that may still be of use.
                if !watcher.running, watcher.changes.isEmpty { watcher.start(session.tree?.roots.map(\.name) ?? []) }
            }
            .overlay { if watcher.changes.isEmpty { ContentUnavailableView(watcher.running ? String(localized: "No changes yet") : String(localized: "See files change while you work"), systemImage: Pane.changes.icon) } }
        }
    }
}

struct InspectorView: View {
    let session: Session
    @Binding var highlight: Highlight?
    @AppStorage("inspectorTab") private var tab = "Types"
    @AppStorage("showCategories") private var categories = true

    var body: some View {
        VStack(spacing: 0) {
            Picker("Inspector", selection: $tab) {
                Text("File Types").tag("Types")
                Text("Details").tag("Details")
            }.viewSwitcher().labelsHidden().padding(.vertical, 10)
            if tab == "Types" {
                Picker("Categories", selection: $categories) {
                    Text("Categories").tag(true)
                    Text("Extensions").tag(false)
                }.pickerStyle(.menu).labelsHidden().fixedSize().padding(.bottom, 4)
                types
            } else { DetailsView(session: session) }
        }
    }

    private var types: some View {
        let _ = session.revision
        let logical = session.tree?.useLogical ?? false
        let total = max(1, session.tree?.used(logical) ?? 1)
        func row(_ title: String, _ files: Int, _ size: Int64, _ icon: some View) -> some View {
            HStack(spacing: 9) {
                icon
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).lineLimit(1)
                    Text(Format.count(files, "file")).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                VStack(alignment: .trailing, spacing: 1) {
                    Text(Format.size(size))
                    Text(Double(size) / Double(total), format: .share).font(.caption).foregroundStyle(.secondary)
                }.monospacedDigit()
            }.accessibilityElement(children: .combine)
        }
        return List(selection: $highlight) {
            if categories {
                ForEach(session.tree?.categories ?? []) { item in
                    row(item.id.title, item.files, item.size(logical), Image(systemName: item.id.icon).foregroundStyle(.tint).frame(width: 20))
                        .tag(Highlight.category(item.id))
                        .contextMenu { Button("Show Files") { session.search(SearchQuery(target: .files, category: item.id)) } }
                }
            } else { ForEach(session.tree?.types.prefix(500) ?? []) { type in
                row(type.title, type.files, type.size(logical), RoundedRectangle(cornerRadius: 4).fill(Color(cgColor: GraphPreset.calm.look.flat(type.color))).frame(width: 15, height: 15)
                    .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(.primary.opacity(0.15)) })
                .tag(Highlight.type(type.id))
                .contextMenu {
                    if !type.name.isEmpty {
                        Button("Find “.\(type.name)” Files") {
                            session.search(SearchQuery(text: "*." + type.name, mode: .wildcard, target: .files))
                        }
                    }
                }
            } }
        }
        .onChange(of: categories) { highlight = nil }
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
                    if session.tree?.isRemote != true { LabeledContent("Size on disk", value: Format.size(node.physical)) }
                    LabeledContent("File size", value: Format.size(node.logical))
                    if node.flags.contains(.sharedBlocks), let map = session.tree?.blocks[ObjectIdentifier(node)] {
                        LabeledContent("Counted elsewhere", value: Format.size(map.physical - node.physical)).help("Shares storage with another file. Shared parts count once.")
                    }
                    if !node.isLeaf {
                        LabeledContent("Files", value: node.files.formatted())
                        LabeledContent("Folders", value: node.folders.formatted())
                    }
                    if node.isReal {
                        LabeledContent("Last change", value: Format.date(node.modified))
                        if session.tree?.isRemote != true {
                            LabeledContent("Owner", value: Owners.name(node.owner))
                            LabeledContent("Permissions") { Text(Permissions.text(node)).monospaced() }
                        }
                    }
                }
                if node.isReal, session.tree?.isLocal == true, let about = Explanation.find(node.path) {
                    Section("What Is This?") {
                        VStack(alignment: .leading, spacing: 6) {
                            if let place = about.place { Text("Part of “\(place)”").font(.caption).foregroundStyle(.secondary) }
                            Text(about.text).fixedSize(horizontal: false, vertical: true)
                            Label(about.advice, systemImage: about.icon).font(.callout.weight(.medium)).foregroundStyle(about.verdict == .safe ? .green : about.verdict == .careful ? .orange : .red)
                        }
                    }
                }
                if node.isReal {
                    if session.tree?.isLocal == true, let list = Permissions.accessList(node.path) {
                        Section("Access Control List") { Text(list).font(.caption).textSelection(.enabled) }
                    }
                    if session.tree?.isLocal == true { TagList(path: node.path) }
                    Section("Location") { Text(node.path).font(.callout).textSelection(.enabled) }
                    if node.kind == .file, session.tree?.isLocal == true, node.flags.isDisjoint(with: [.cloudOnly, .symlink]) {
                        Section("SHA-256") {
                            if hash.isEmpty {
                                Button(hashing ? String(localized: "Calculating…") : String(localized: "Calculate")) { calculate(node) }.disabled(hashing)
                            } else { Text(hash).font(.caption.monospaced()).textSelection(.enabled) }
                        }
                    }
                }
            }
            .formStyle(.grouped).scrollContentBackground(.hidden)
            .onChange(of: ObjectIdentifier(node)) { hash = ""; hashing = false }
        } else {
            ContentUnavailableView(session.selection.isEmpty ? String(localized: "No selection") : String(localized: "\(Format.count(session.selection.count, "item")) selected"), systemImage: "info.circle").frame(maxHeight: .infinity)
        }
    }

    private func kind(_ node: Node) -> String {
        switch node.kind {
        case .volume: String(localized: "Volume")
        case .folder: String(localized: "Folder")
        case .free: String(localized: "Available space")
        case .unknown: String(localized: "Snapshots, other volumes, purgeable space and items that can’t be read")
        case .computer: String(localized: "Several locations")
        case .file: node.flags.contains(.symlink) ? String(localized: "Symbolic link") : UTTypeName.text(node.name)
        }
    }

    private func calculate(_ node: Node) {
        hashing = true
        let path = node.path
        Task {
            let result = await Task.detached { Duplicates.hash(path) }.value
            guard hashing, session.selection.first === node else { return }
            hash = result ?? String(localized: "This file can’t be read.")
            hashing = false
        }
    }
}

private struct TagList: View {
    let path: String
    @State private var tags = [FinderTags.Tag]()

    var body: some View {
        Section("Finder Tags") {
            if tags.isEmpty { Text("No tags").foregroundStyle(.secondary) }
            ForEach(tags, id: \.self) { tag in
                Label { Text(tag.name) } icon: { Image(nsImage: FinderTags.image(tag)) }
            }
        }
        .task(id: "\(TagCache.shared.revision) " + path) { let path = path; tags = await Task.detached { FinderTags.read(path) }.value }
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
                Picker("Match", selection: $query.mode) { ForEach(SearchQuery.Mode.allCases) { Text(LocalizedStringKey($0.rawValue)).tag($0) } }
                Picker("Find", selection: $query.target) { ForEach(SearchQuery.Target.allCases) { Text(LocalizedStringKey($0.rawValue)).tag($0) } }
                if query.target != .folders {
                    Picker("Category", selection: $query.category) {
                        Text("Any").tag(Category?.none)
                        ForEach(Category.allCases) { Text($0.title).tag(Category?.some($0)) }
                    }
                }
                Toggle("Match uppercase and lowercase", isOn: $query.caseSensitive)
                Toggle("Search the whole path", isOn: $query.wholePath)
                Section {
                    TextField("At least (MB)", text: $minimum)
                    TextField("At most (MB)", text: $maximum)
                    if session.tree?.isRemote != true { TextField("Owner", text: $query.owner) }
                    if session.tree?.isLocal == true {
                        Picker("Finder tag", selection: $query.tag) {
                            Text("Any").tag(String?.none)
                            Text("With a tag").tag(String?.some(""))
                            Divider()
                            ForEach(tags, id: \.self) { Text($0).tag(String?.some($0)) }
                        }
                    }
                }
            }.formStyle(.grouped)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Search") {
                    if query.target == .folders { query.category = nil }
                    query.minimum = bytes(minimum)
                    query.maximum = bytes(maximum)
                    dismiss()
                    session.search(query)
                }.keyboardShortcut(.defaultAction)
            }.padding(20)
        }
        .frame(width: 460, height: 520)
        .onAppear {
            query = session.query
            if session.tree?.isRemote == true { query.owner = "" }
            if session.tree?.isLocal != true { query.tag = nil }
            if !session.searchText.isEmpty { query.text = session.searchText }
            minimum = text(query.minimum)
            maximum = text(query.maximum)
        }
    }

    // A saved search can have a tag that isn't in Finder's menu.
    private var tags: [String] {
        let names = FinderTags.favorites.map(\.name)
        return names + (query.tag.map { $0.isEmpty || names.contains($0) ? [] : [$0] } ?? [])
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
