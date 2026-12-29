import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum Pane: String, CaseIterable, Identifiable {
    case files = "All Files", largest = "Largest Files", duplicates = "Duplicates", search = "Search Results"
    case permissions = "Permissions", changes = "Live Changes", age = "Storage Age"
    var id: Self { self }
    var icon: String {
        switch self {
        case .files: "folder"
        case .largest: "arrow.up.right.square"
        case .duplicates: "square.on.square"
        case .search: "magnifyingglass"
        case .permissions: "lock.shield"
        case .changes: "waveform.path.ecg"
        case .age: "clock.arrow.circlepath"
        }
    }
}

enum Preferences {
    static let defaults: [String: Any] = [
        "confirmTrash": true, "showUnknown": true, "showFree": false, "logicalSize": false, "duplicateMinimum": 1000,
        "treemapStyle": TreemapStyle.rows.rawValue, "graphStyle": GraphStyle.treemap.rawValue, "graphPreset": GraphPreset.calm.rawValue,
        "graphLabels": true, "graphFrames": false, "ageHot": 30, "ageCool": 90, "ageCold": 365,
        "costHot": 0.03, "costCool": 0.02, "costCold": 0.01, "costArchive": 0.005
    ]
    static var logical: Bool { UserDefaults.standard.bool(forKey: "logicalSize") }
    static var free: Bool { UserDefaults.standard.bool(forKey: "showFree") }
    static var unknown: Bool { UserDefaults.standard.bool(forKey: "showUnknown") }
}

enum Format {
    private static let sizes: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowsNonnumericFormatting = false
        return formatter
    }()
    private static let dates: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()
    @MainActor static func size(_ bytes: Int64) -> String { sizes.string(fromByteCount: bytes) }
    @MainActor static func date(_ seconds: Int64) -> String { seconds == 0 ? "" : dates.string(from: Date(timeIntervalSince1970: TimeInterval(seconds))) }
    static func count(_ value: Int, _ name: String) -> String { "\(value.formatted()) \(name)\(value == 1 ? "" : "s")" }
}

@MainActor @Observable
final class Session {
    enum Phase { case start, scanning, ready }
    enum Sheet: Identifiable { case search, dates; var id: Self { self } }

    struct Activity {
        let title: String
        var progress: TaskProgress?
        var fraction: Double?
    }

    private(set) var phase = Phase.start
    private(set) var tree: FileTree?
    private(set) var progress = ScanProgress()
    private(set) var expected: Int64?
    private(set) var started = Date()
    private(set) var duration: TimeInterval = 0
    private(set) var paused = false
    private(set) var targets: [String] = []
    // Views reload when this changes, because nodes are not observable.
    private(set) var revision = 0
    private(set) var activity: Activity?

    var pane = Pane.files
    var selection: [Node] = []
    var zoom: Node?
    var hover: Node?
    var sheet: Sheet?
    var previewURL: URL?
    var error: String?
    var searchText = ""
    var query = SearchQuery()
    private(set) var largest: [Node] = []
    private(set) var duplicates: [DuplicateGroup]?
    private(set) var results: [Node]?
    private(set) var findings: [Node]?
    let watcher = Watcher()

    @ObservationIgnored private var scanner: Scanner?
    @ObservationIgnored weak var window: NSWindow?

    var idle: Bool { activity == nil && phase == .ready }
    var graphRoot: Node? { zoom ?? tree?.root }
    var isBlank: Bool { phase == .start }
    var canChange: Bool { idle && tree?.imported == false }

    var title: String {
        switch phase {
        case .start: "New Scan"
        case .scanning: "Scanning"
        case .ready: tree?.root.kind == .computer ? Format.count(tree!.roots.count, "location") : tree.map { $0.root.kind == .volume ? $0.root.displayName : ($0.root.name as NSString).lastPathComponent } ?? ""
        }
    }

    // MARK: Scanning

    func scan(_ paths: [String]) {
        guard !paths.isEmpty, phase != .scanning, activity == nil else { return }
        close()
        let scanner = Scanner(paths, options: .current())
        self.scanner = scanner
        targets = paths
        started = Date()
        paused = false
        progress = ScanProgress()
        let spaces = paths.map(Volumes.space)
        expected = spaces.contains { $0 == nil } ? nil : spaces.reduce(0) { $0 + $1!.total - $1!.free }
        phase = .scanning
        Recents.add(paths)
        let (logical, free, unknown) = (Preferences.logical, Preferences.free, Preferences.unknown)
        Task {
            while self.scanner === scanner, phase == .scanning {
                progress = scanner.progress
                try? await Task.sleep(for: .milliseconds(120))
            }
        }
        Task {
            let result = await Task.detached(priority: .userInitiated) { UncheckedBox(scanner.run(logical: logical, free: free, unknown: unknown)) }.value
            guard self.scanner === scanner else { return release(result.value) }
            duration = Date().timeIntervalSince(started)
            show(result.value)
        }
    }

    func pause() {
        paused.toggle()
        scanner?.setPaused(paused)
    }

    // Keeps the items that were found.
    func stop() { scanner?.stop() }

    func discard() {
        scanner?.stop()
        close()
    }

    func close() {
        activity?.progress?.cancel()
        scanner = nil
        watcher.stop()
        selection = []
        (zoom, hover, duplicates, results, findings) = (nil, nil, nil, nil, nil)
        largest = []
        searchText = ""
        pane = .files
        phase = .start
        if let old = tree { tree = nil; release(old) }
        revision += 1
    }

    // Freeing millions of items takes a moment, so do it away from the main thread. Views let go of the scan first.
    private func release(_ tree: FileTree) {
        let box = UncheckedBox(tree)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            DispatchQueue.global(qos: .utility).async { withLargeStack { box.clear() } }
        }
    }

    private func show(_ result: FileTree) {
        scanner = nil
        tree = result
        phase = .ready
        updated()
    }

    private func updated() {
        guard let tree else { return }
        func current(_ node: Node) -> Node? { node.isAlive ? node : tree.find(node.path) }
        selection = selection.compactMap(current)
        if let zoom { self.zoom = current(zoom) }
        hover = nil
        largest = tree.largest(1000)
        results = results?.filter(\.isAlive)
        findings = findings?.filter(\.isAlive)
        if let groups = duplicates {
            for group in groups { group.files.removeAll { !$0.isAlive || $0.flags.contains(.sharedLink) } }
            duplicates = groups.filter { $0.files.count > 1 }
        }
        revision += 1
    }

    func recompute() {
        guard let tree, idle else { return }
        if !tree.imported { for node in tree.roots where tree.spaces[ObjectIdentifier(node)] != nil { tree.spaces[ObjectIdentifier(node)] = Volumes.space(node.name) } }
        tree.recompute(logical: Preferences.logical, free: Preferences.free, unknown: Preferences.unknown)
        updated()
    }

    func rescan() {
        guard idle else { return }
        let paths = tree?.roots.map(\.name) ?? targets
        scan(paths)
    }

    func refresh(_ nodes: [Node]) {
        let folders = nodes.compactMap { $0.isLeaf ? $0.parent : $0 }
        update(folders.map(\.path), title: "Refreshing", removing: [])
    }

    // Drops removed items and scans changed folders again.
    private func update(_ paths: [String], title: String, removing removed: [Node]) {
        guard let tree, activity == nil else { return }
        tree.remove(removed.filter { !$0.flags.contains(.root) })
        var unique = [String: Node]()
        for path in paths { if let node = tree.find(path), node.kind != .computer { unique[path] = node } }
        let folders = Cleanup.outermost(Array(unique.values)).filter(\.isAlive).map(\.path)
        guard !folders.isEmpty else { return recompute() }
        activity = Activity(title: title)
        Task {
            let options = ScanOptions.current()
            let wholeDisk = tree.roots.contains { $0.name == "/" }
            let scans = await Task.detached(priority: .userInitiated) {
                UncheckedBox(folders.map { ($0, Cleanup.exists($0) ? Scanner([$0], options: options, wholeDisk: wholeDisk).run() : nil) })
            }.value
            activity = nil
            guard self.tree === tree else { return }
            for (path, scan) in scans.value ?? [] {
                guard let node = tree.find(path) else { continue }
                if let scan {
                    // A location that is the whole scan can't be swapped inside its tree.
                    if node === tree.root { return show(scan) }
                    _ = tree.replace(node, with: scan)
                } else { tree.remove([node]) }
            }
            recompute()
        }
    }

    // MARK: Selection and zoom

    func select(_ node: Node) {
        selection = [node]
        if pane == .changes || pane == .age { pane = .files }
    }

    // One level down in the direction of the item.
    func zoomIn(_ target: Node? = nil) {
        guard let root = graphRoot, let goal = target ?? selection.first, goal !== root, goal.isInside(root) else { return }
        var node = goal
        while let parent = node.parent, parent !== root { node = parent }
        if !node.isLeaf { zoom = node }
    }

    func zoomTo(_ node: Node) { zoom = node.isLeaf ? node.parent : node }

    func zoomOut() {
        guard let zoom, let root = tree?.root else { return }
        let parent = zoom.parent
        self.zoom = parent == nil || parent === root ? nil : parent
    }

    func selectParent() {
        guard let parent = selection.first?.parent, parent.kind != .computer else { return }
        select(parent)
    }

    // MARK: Analysis

    private func analyze<T>(_ title: String, _ work: @escaping (Node, TaskProgress) throws -> T, then finish: @escaping (T) -> Void) {
        guard let tree, activity == nil else { return }
        let progress = TaskProgress()
        activity = Activity(title: title, progress: progress)
        let root = UncheckedBox(tree.root)
        Task {
            while activity?.progress === progress {
                activity?.fraction = progress.fraction
                try? await Task.sleep(for: .milliseconds(120))
            }
        }
        Task {
            let result = await Task.detached(priority: .userInitiated) { UncheckedBox(Result { try work(root.value, progress) }) }.value
            // The tree must outlive the work, also when its window closes.
            withExtendedLifetime(tree) {}
            activity = nil
            guard self.tree === tree, !progress.isCancelled else { return }
            switch result.value! {
            case .success(let value): finish(value)
            case .failure(let failure): error = failure.localizedDescription
            }
        }
    }

    func findDuplicates() {
        let minimum = Int64(UserDefaults.standard.integer(forKey: "duplicateMinimum")) * 1000
        pane = .duplicates
        analyze("Comparing files", { Duplicates.find(in: $0, minimum: minimum, progress: $1) }) { self.duplicates = $0; self.revision += 1 }
    }

    func search(_ query: SearchQuery) {
        self.query = query
        searchText = query.text
        pane = .search
        let logical = Preferences.logical
        analyze("Searching", { try query.run(in: $0, logical: logical, progress: $1) }) { self.results = $0; self.revision += 1 }
    }

    func findPermissions() {
        pane = .permissions
        analyze("Checking permissions", { Permissions.find(in: $0, progress: $1) }) { self.findings = $0; self.revision += 1 }
    }

    // MARK: Reports

    func openReport(_ url: URL) {
        guard phase != .scanning, activity == nil else { return }
        close()
        activity = Activity(title: "Opening report")
        let (logical, free, unknown) = (Preferences.logical, Preferences.free, Preferences.unknown)
        Task {
            let result = await Task.detached { UncheckedBox(Result { try Reports.load(url, logical: logical, free: free, unknown: unknown) }) }.value
            activity = nil
            switch result.value! {
            case .success(let tree): duration = 0; targets = tree.roots.map(\.name); show(tree)
            case .failure(let failure): error = failure.localizedDescription
            }
        }
    }

    func chooseReport() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.commaSeparatedText, .json]
        panel.message = "Choose a scan report saved by MacDirStat or WinDirStat."
        if panel.runModal() == .OK, let url = panel.url { openReport(url) }
    }

    enum Report { case scan, duplicates, permissions }

    func save(_ report: Report) {
        guard let tree, idle else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText, .json]
        panel.showsContentTypes = true
        panel.nameFieldStringValue = switch report {
        case .scan: "\(title) scan"
        case .duplicates: "\(title) duplicates"
        case .permissions: "\(title) permissions"
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let groups = duplicates ?? [], nodes = findings ?? []
        let box = UncheckedBox(tree)
        analyze("Saving report", { _, _ in
            switch report {
            case .scan: try Reports.save(box.value, to: url)
            case .duplicates: try Reports.save(groups, to: url)
            case .permissions: try Reports.savePermissions(nodes, to: url)
            }
        }) { }
    }

    // MARK: Cleanup

    var real: [Node] { selection.filter { $0.kind == .file || $0.kind == .folder || $0.kind == .volume } }
    var removable: [Node] { canChange ? Cleanup.outermost(real).filter { !Cleanup.isProtected($0) } : [] }

    private func confirm(_ title: String, _ text: String, _ button: String, critical: Bool = false) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.alertStyle = critical ? .critical : .warning
        let action = alert.addButton(withTitle: button)
        alert.addButton(withTitle: "Cancel")
        if critical {
            action.hasDestructiveAction = true
            action.keyEquivalent = ""
        }
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func summary(_ nodes: [Node]) -> String {
        let size = Format.size(nodes.reduce(0) { $0 + $1.physical })
        return nodes.count == 1 ? "“\(nodes[0].displayName)” uses \(size)." : "\(nodes.count) items use \(size)."
    }

    // Runs a file operation for each item and then updates the affected folders.
    private func perform(_ title: String, _ nodes: [Node], refresh extra: [String] = [], refreshParents: Bool = false, _ work: @escaping (String) throws -> Void) {
        guard canChange, !nodes.isEmpty else { return }
        let paths = nodes.map(\.path)
        activity = Activity(title: title)
        Task {
            let failures = await Task.detached(priority: .userInitiated) {
                paths.compactMap { path -> String? in
                    do { try work(path); return nil } catch { return error.localizedDescription }
                }
            }.value
            activity = nil
            let gone = zip(nodes, paths).filter { !Cleanup.exists($1) }.map(\.0)
            let changed = refreshParents ? zip(nodes, paths).map { $0.isLeaf ? ($1 as NSString).deletingLastPathComponent : $1 } : []
            update(changed + extra, title: "Refreshing", removing: gone)
            if !failures.isEmpty {
                error = failures.prefix(5).joined(separator: "\n") + (failures.count > 5 ? "\nand \(failures.count - 5) more" : "")
            }
        }
    }

    func trash() {
        let nodes = removable
        guard !nodes.isEmpty else { return }
        if UserDefaults.standard.bool(forKey: "confirmTrash") {
            guard confirm("Move to Trash?", summary(nodes) + " The space becomes available when you empty the Trash.", "Move to Trash") else { return }
        }
        perform("Moving to Trash", nodes, refresh: [NSHomeDirectory() + "/.Trash"]) {
            try FileManager.default.trashItem(at: URL(fileURLWithPath: $0), resultingItemURL: nil)
        }
    }

    func delete() {
        let nodes = removable
        guard !nodes.isEmpty, confirm("Delete Immediately?", summary(nodes) + " You can’t undo this.", "Delete", critical: true) else { return }
        perform("Deleting", nodes) { try FileManager.default.removeItem(atPath: $0) }
    }

    func emptyFolder() {
        let nodes = removable.filter { !$0.isLeaf }
        guard !nodes.isEmpty, confirm("Move the contents to the Trash?", summary(nodes) + " The folders stay in place.", "Move to Trash") else { return }
        perform("Emptying folders", nodes, refresh: [NSHomeDirectory() + "/.Trash"], refreshParents: true) { path in
            for item in try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: path), includingPropertiesForKeys: nil) {
                try FileManager.default.trashItem(at: item, resultingItemURL: nil)
            }
        }
    }

    func removeEmptyFolders() {
        let nodes = Cleanup.outermost(real).filter { !$0.isLeaf }
        guard canChange, !nodes.isEmpty, confirm("Remove empty folders?", "MacDirStat removes the empty folders inside the selection. Apps and other packages are skipped.", "Remove") else { return }
        perform("Removing empty folders", nodes, refreshParents: true) { _ = try Cleanup.removeEmptyFolders(in: $0) }
    }

    func move() {
        let nodes = removable
        guard !nodes.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Move Here"
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        perform("Moving", nodes, refresh: [folder.path]) { path in
            try FileManager.default.moveItem(at: URL(fileURLWithPath: path), to: folder.appendingPathComponent((path as NSString).lastPathComponent))
        }
    }

    func removeQuarantine() {
        let nodes = removable
        guard !nodes.isEmpty, confirm("Remove the download warning?", "macOS no longer checks these items when you open them for the first time. Only do this for files that you trust.", "Remove") else { return }
        perform("Removing quarantine", nodes) { _ = Cleanup.removeQuarantine($0) }
    }

    func setDates(modified: Date, created: Date?) {
        perform("Changing dates", removable, refreshParents: true) {
            var values: [FileAttributeKey: Any] = [.modificationDate: modified]
            if let created { values[.creationDate] = created }
            try FileManager.default.setAttributes(values, ofItemAtPath: $0)
        }
    }

    // The selected files, or every group if none are selected.
    func shareDuplicates() {
        guard let duplicates, canChange else { return }
        let chosen = Set(selection.map(ObjectIdentifier.init))
        var sources = [String: String](), nodes = [Node]()
        for group in duplicates {
            guard chosen.isEmpty || group.files.contains(where: { chosen.contains(ObjectIdentifier($0)) }) else { continue }
            let keeper = group.files.first { !chosen.contains(ObjectIdentifier($0)) } ?? group.files[0]
            for file in group.files where file !== keeper && (chosen.isEmpty || chosen.contains(ObjectIdentifier(file))) && !Cleanup.isProtected(file) {
                let clone = group.clones[ObjectIdentifier(file)]
                if clone != nil && clone == group.clones[ObjectIdentifier(keeper)] { continue }
                nodes.append(file)
                sources[file.path] = keeper.path
            }
        }
        guard !nodes.isEmpty else { return error = "These files already share their storage." }
        guard confirm("Share storage between duplicates?", "\(Format.count(nodes.count, "file")) will become APFS clones of an identical file. Every file stays in place and can be changed separately. Contents are compared again first.", "Share Storage") else { return }
        perform("Sharing storage", nodes) { try Cleanup.replaceWithClone(of: sources[$0]!, at: $0) }
        self.duplicates = nil
    }

    func selectExtraCopies() {
        selection = (duplicates ?? []).flatMap { $0.files.dropFirst() }
    }

    func emptyTrash() {
        guard activity == nil, confirm("Empty the Trash?", "Finder permanently deletes everything in the Trash. You can’t undo this.", "Empty Trash", critical: true) else { return }
        do {
            try Cleanup.emptyTrash()
            if canChange { update([NSHomeDirectory() + "/.Trash"], title: "Refreshing", removing: []) }
        } catch { self.error = error.localizedDescription }
    }

    func run(_ item: CustomCleanup) {
        let nodes = removable.filter(item.accepts)
        guard !nodes.isEmpty else { return }
        if item.confirm {
            guard confirm("Run “\(item.title)”?", "This runs a command on \(Format.count(nodes.count, "item")):\n\n\(item.command)", "Run") else { return }
        }
        perform(item.title, nodes, refreshParents: item.refresh) { try item.run($0) }
    }

    // MARK: Opening

    func open() { for node in real.prefix(20) { NSWorkspace.shared.open(node.url) } }
    func reveal() { NSWorkspace.shared.activateFileViewerSelecting(real.prefix(200).map(\.url)) }
    func preview() { previewURL = previewURL == nil ? real.first?.url : nil }

    func copyPaths() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(real.map(\.path).joined(separator: "\n"), forType: .string)
    }

    func openTerminal() {
        guard let node = real.first, let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else { return }
        let folder = node.isLeaf ? node.url.deletingLastPathComponent() : node.url
        NSWorkspace.shared.open([folder], withApplicationAt: terminal, configuration: NSWorkspace.OpenConfiguration())
    }

    // Adds the item to the scan filters in Settings.
    func exclude() {
        let nodes = Cleanup.outermost(real).filter { !$0.flags.contains(.root) }
        guard canChange, !nodes.isEmpty else { return }
        // Brackets and wildcards in a name are escaped for fnmatch.
        let paths = nodes.map { $0.path.replacing(/[\\*?\[\]]/) { "\\" + $0.output } }
        let old = UserDefaults.standard.string(forKey: "excluded") ?? ""
        UserDefaults.standard.set((old.isEmpty ? [] : [old]).joined() + (old.isEmpty ? "" : "\n") + paths.joined(separator: "\n"), forKey: "excluded")
        tree?.remove(nodes)
        recompute()
    }
}

// Carries values between threads where the code guarantees that only one of them uses it.
final class UncheckedBox<T>: @unchecked Sendable {
    private var stored: T?
    var value: T! { stored }
    init(_ value: T) { stored = value }
    func clear() { stored = nil }
}

enum Recents {
    static func load() -> [[String]] { UserDefaults.standard.array(forKey: "recents") as? [[String]] ?? [] }
    static func add(_ paths: [String]) {
        UserDefaults.standard.set(Array(([paths] + load().filter { $0 != paths }).prefix(8)), forKey: "recents")
    }
    static func clear() { UserDefaults.standard.removeObject(forKey: "recents") }
}

// Lists changes below the scanned folders while they happen.
@MainActor @Observable
final class Watcher {
    struct Change: Identifiable {
        let id: Int
        let date: Date
        let path: String
        let kind: String
        let size: Int64?
        var name: String { (path as NSString).lastPathComponent }
        var folder: String { (path as NSString).deletingLastPathComponent }
    }
    private(set) var changes: [Change] = []
    private(set) var running = false
    @ObservationIgnored private var stream: FSEventStreamRef?
    @ObservationIgnored private var next = 0

    func start(_ paths: [String]) {
        stop()
        // The unretained pointer is safe because stop() ends the stream before the watcher goes away.
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            let list = unsafeBitCast(paths, to: NSArray.self) as! [String]
            let flags = Array(UnsafeBufferPointer(start: flags, count: count))
            let watcher = Unmanaged<Watcher>.fromOpaque(info!).takeUnretainedValue()
            MainActor.assumeIsolated { watcher.add(list, flags) }
        }
        guard let stream = FSEventStreamCreate(nil, callback, &context, paths as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.5,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer)) else { return }
        FSEventStreamSetDispatchQueue(stream, .main)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return
        }
        self.stream = stream
        running = true
    }

    func stop() {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
        stream = nil
        running = false
    }

    func clear() { changes = [] }

    private func add(_ paths: [String], _ flags: [FSEventStreamEventFlags]) {
        var fresh = [Change]()
        for (path, flag) in zip(paths, flags) {
            func has(_ value: Int) -> Bool { flag & FSEventStreamEventFlags(value) != 0 }
            var info = stat()
            let exists = lstat(path, &info) == 0
            let kind = if !exists { "Removed" } else if has(kFSEventStreamEventFlagItemRenamed) { "Moved" }
                else if has(kFSEventStreamEventFlagItemModified) { "Modified" } else if has(kFSEventStreamEventFlagItemCreated) { "Created" } else { "Attributes" }
            next += 1
            fresh.append(Change(id: next, date: Date(), path: path, kind: kind, size: exists && info.st_mode & S_IFMT == S_IFREG ? Int64(info.st_size) : nil))
        }
        changes = Array((fresh.reversed() + changes).prefix(2000))
    }
}
