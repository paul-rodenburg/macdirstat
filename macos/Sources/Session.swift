import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum Pane: String, CaseIterable, Identifiable {
    case files = "All Files", largest = "Largest Files", duplicates = "Duplicates", search = "Search Results"
    case permissions = "Permissions", changes = "Live Changes", unused = "Unused Files", compare = "Compare Scans"
    var id: Self { self }
    var icon: String {
        switch self {
        case .files: "folder"
        case .largest: "arrow.up.right.square"
        case .duplicates: "square.on.square"
        case .search: "magnifyingglass"
        case .permissions: "lock.shield"
        case .changes: "waveform.path.ecg"
        case .unused: "clock.arrow.circlepath"
        case .compare: "arrow.left.arrow.right"
        }
    }
}

enum Preferences {
    static let defaults: [String: Any] = [
        "confirmTrash": true, "showUnknown": true, "showFree": false, "logicalSize": false, "duplicateMinimum": 1000, "photoMinimum": 100,
        "treemapStyle": TreemapStyle.rows.rawValue, "graphStyle": GraphStyle.treemap.rawValue, "graphPreset": GraphPreset.calm.rawValue,
        "graphLabels": true, "graphFrames": false, "keepHistory": true, "unusedMinimum": 100, "unusedMonths": 12,
        "instantRescan": true, "hideProtected": false, "goal": 20, "downloadMonths": 3
    ]
    static var logical: Bool { UserDefaults.standard.bool(forKey: "logicalSize") }
    static var free: Bool { UserDefaults.standard.bool(forKey: "showFree") }
    static var unknown: Bool { UserDefaults.standard.bool(forKey: "showUnknown") }
}

enum Format {
    static func size(_ bytes: Int64) -> String { bytes.formatted(Localization.shared.state.sizes) }
    static func date(_ seconds: Int64) -> String { seconds == 0 ? "" : Date(timeIntervalSince1970: TimeInterval(seconds)).formatted(Localization.shared.state.dates) }
    static func count(_ value: Int, _ name: String) -> String { Localization.count(value, name) }
}

@MainActor @Observable
final class Session {
    enum Phase { case start, scanning, ready }
    enum Sheet: Identifiable { case welcome, news(since: String), search, dates, device, cloud; var id: String { "\(self)" } }

    struct Activity {
        let title: String
        var progress: TaskProgress?
        var fraction: Double?
        var detail: String?
    }

    private(set) var phase = Phase.start
    private(set) var tree: FileTree?
    private(set) var progress = ScanProgress()
    private(set) var scanFraction = 0.0
    private(set) var expected: Int64?
    private(set) var started = Date()
    private(set) var duration: TimeInterval = 0
    private(set) var paused = false
    private(set) var targets: [String] = []
    // Views reload when this changes, because nodes are not observable.
    private(set) var revision = 0
    private(set) var activity: Activity? {
        // Deletions that finished during other work can now leave the scan.
        didSet { if activity == nil, !gone.isEmpty || !stale.isEmpty { DispatchQueue.main.async { self.settle() } } }
    }

    // Views that don’t belong to a scan.
    enum Tool: String { case history, queue, goal, uninstaller, leftovers, developer, installers }
    var pane = Pane.files { didSet { tool = nil; savedSearch = nil } }
    // The saved search whose results are shown.
    private(set) var savedSearch: UUID?
    var tool: Tool?
    // The connection that the sheet opens with.
    var connection: CloudTarget?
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
    // Folders with exactly the same contents.
    private(set) var duplicateFolders: [DuplicateGroup]?
    // Photos that look nearly the same. Their groups have the best version first.
    private(set) var similarPhotos: [DuplicateGroup]?
    enum Compared: CaseIterable { case files, folders, photos }
    var compared = Compared.files
    var groups: [DuplicateGroup]? {
        switch compared {
        case .files: duplicates
        case .folders: duplicateFolders
        case .photos: similarPhotos
        }
    }
    var showsPalette = false
    private(set) var results: [Node]?
    private(set) var findings: [Node]?
    private(set) var unused: [Node]?
    // When the files in that list were last used.
    private(set) var used: [ObjectIdentifier: Int64] = [:]
    struct ComparisonResult {
        let before: Date
        let after: Date
        // One of the scans leaves out small items.
        let partial: Bool
        let items: [Difference]
        var change: Int64 { items.reduce(0) { $0 + $1.change } }
        // The totals already stand above the list, so one scanned folder shows its contents right away.
        var rows: [Difference] { items.count == 1 ? items[0].children ?? items : items }
    }
    private(set) var comparison: ComparisonResult?
    // Everything found with the widest options so far. The lists show the part that matches the options, so changing those needs no new search.
    @ObservationIgnored private var allDuplicates: (groups: [DuplicateGroup], from: Int64)?
    @ObservationIgnored private var allFolders: (groups: [DuplicateGroup], from: Int64)?
    @ObservationIgnored private var allPhotos: (groups: [DuplicateGroup], from: Int64)?
    @ObservationIgnored private var allUnused: [Unused.Item]?
    @ObservationIgnored private var widening: Task<Void, Never>?
    private(set) var earlierScans: [History.Entry] = []
    let watcher = Watcher()

    @ObservationIgnored private var scanner: Scanner?
    @ObservationIgnored weak var window: NSWindow?
    // Deletions that this scan still has to take in.
    @ObservationIgnored private var gone: [String] = []
    @ObservationIgnored private var stale: Set<String> = []
    @ObservationIgnored private var searchWhenDone = false
    // The settings of this scan, or nil when parts of it follow other ones.
    @ObservationIgnored private var options: ScanOptions?
    // The folders of this scan that are being read again.
    private(set) var rescanned: [Node] = []
    @ObservationIgnored private var goesBack = false
    // This scan was closed before and opened again.
    private(set) var reopened = false
    // Scans the same server again.
    @ObservationIgnored private var repeatRemote: (() -> Void)?
    // Files in a cloud folder often use no space on this Mac, so their full size says more.
    private(set) var isCloudFolder = false
    var logical: Bool { isCloudFolder || Preferences.logical }

    var idle: Bool { activity == nil && phase == .ready }
    var graphRoot: Node? { zoom ?? tree?.root }
    var isBlank: Bool { phase == .start }
    // Another scan can take the place of this one, because it can be opened again.
    var canReplace: Bool { phase == .start && activity == nil || canChange }
    var canChange: Bool { idle && tree?.isLocal == true }
    var canRescan: Bool { canChange || idle && repeatRemote != nil }
    // Opening items is also possible while the scan is running.
    var canOpen: Bool { (idle || phase == .scanning) && tree?.isLocal == true }

    var title: String {
        switch phase {
        case .start: String(localized: "New Scan")
        case .scanning, .ready: tree?.root.kind == .computer ? Format.count(tree!.roots.count, "location") : tree.map { $0.root.kind == .volume ? $0.root.displayName : ($0.root.name as NSString).lastPathComponent } ?? ""
        }
    }

    // MARK: Scanning

    // Opens a scan that was closed a while ago, or scans the locations if there is none.
    func reopen(_ paths: [String]) {
        guard phase != .scanning, activity == nil else { return }
        if let kept = KeptScans.shared.take(paths) { show(kept) } else { scan(paths) }
    }

    // Shows a scan that was made before, or a part of one.
    func show(_ kept: KeptScans.Scan) {
        close()
        let paths = kept.paths
        targets = paths
        (options, started, duration, isCloudFolder, reopened) = (kept.options, kept.started, kept.duration, kept.isCloudFolder, true)
        let known = Set(kept.earlier.map(\.date))
        earlierScans = History.entries(paths).filter { known.contains($0.date) }
        (allDuplicates, allFolders, allPhotos, allUnused, used, findings) = (kept.duplicates, kept.folders, kept.photos, kept.unused, kept.used, kept.findings)
        (gone, stale) = (kept.gone, kept.stale)
        if kept.measure != measure { withLargeStack { kept.tree.recompute(logical: self.logical, free: Preferences.free, unknown: Preferences.unknown) } }
        Recents.shared.add(paths)
        show(kept.tree)
    }

    // The selected folder, if it can get a tab or window of its own.
    var openable: Node? {
        guard idle, tool == nil, let tree, tree.isLocal, real.count == 1, let node = real.first, !node.isLeaf, node !== tree.root else { return nil }
        return node
    }

    // The new tab or window gets a copy of what this scan knows about the folder, so nothing is read again.
    func openSeparately(_ node: Node, tab: Bool) {
        guard idle, let tree, tree.isLocal, !node.isLeaf, node.isInside(tree.root) else { return }
        let path = node.path
        // This scan doesn’t have the contents of these folders, or only as one item.
        if !node.flags.isDisjoint(with: [.sealed, .skippedMount]) || path == "/System/Volumes" || path.hasPrefix("/System/Volumes/") {
            return tab ? Router.shared.openTab([path]) : Router.shared.scan([path], newWindow: true)
        }
        let isCloud = Self.isCloud([path]), measure = [isCloud || Preferences.logical, Preferences.free, Preferences.unknown]
        let (options, started, duration) = (options, started, duration), box = UncheckedBox(tree), chosen = UncheckedBox(node)
        func copy() -> FileTree {
            var part: FileTree!
            withLargeStack {
                part = box.value!.part(chosen.value!)
                part.recompute(logical: measure[0], free: measure[1], unknown: measure[2])
            }
            return part
        }
        func open(_ part: FileTree) {
            Router.shared.show(.init(paths: [path], tree: part, options: options, measure: measure, started: started, duration: duration, isCloudFolder: isCloud, earlier: History.entries([path]),
                                     duplicates: nil, folders: nil, unused: nil, used: [:], findings: nil), tab: tab)
        }
        // Copying millions of items takes a moment.
        if node.items < 200_000 { open(copy()) } else { analyze(String(localized: "Opening folder"), { _, _ in copy() }) { open($0) } }
    }

    private var measure: [Bool] { [logical, Preferences.free, Preferences.unknown] }

    // Starts from the last scan of the same locations if there is one, unless everything has to be read again.
    func scan(_ paths: [String], everything: Bool = false) {
        guard !paths.isEmpty, phase != .scanning, activity == nil else { return }
        if !everything, ScanCache.isOn {
            let current = tree?.origin != nil && tree?.incomplete == false && tree?.roots.map(\.name) == paths ? tree : nil
            if current != nil || ScanCache.has(paths) { return scanChanges(paths, current) }
        }
        close(keep: tree?.roots.map(\.name) != paths)
        KeptScans.shared.forget(paths)
        let options = ScanOptions.current(), origin = ScanCache.isOn ? ScanOrigin(paths, options) : nil
        let scanner = Scanner(paths, options: options)
        self.scanner = scanner
        self.options = options
        searchWhenDone = false
        scanFraction = 0
        targets = paths
        started = Date()
        paused = false
        progress = ScanProgress()
        isCloudFolder = Self.isCloud(paths)
        let spaces = paths.map(Volumes.space)
        expected = spaces.contains { $0 == nil } ? nil : spaces.total { $0!.total - $0!.free }
        phase = .scanning
        Recents.shared.add(paths)
        let logical = logical
        Task {
            let live = await Task.detached(priority: .userInitiated) { UncheckedBox(scanner.start(logical: logical)) }.value
            guard self.scanner === scanner, let tree = live.value else { return live.value.map(Self.release) ?? () }
            self.tree = tree
            follow(scanner, tree)
            let spaces = await Task.detached(priority: .userInitiated) { scanner.wait() }.value
            guard self.scanner === scanner else { return }
            withLargeStack { scanner.finish(tree, spaces, logical: self.logical, free: Preferences.free, unknown: Preferences.unknown) }
            // finish clears the live estimates. Keep the bar full while saving, or at its last value if stopped.
            if !tree.incomplete { scanFraction = 1 }
            progress = scanner.progress
            duration = Date().timeIntervalSince(started)
            tree.origin = tree.incomplete ? nil : origin
            await save(tree, paths)
            guard self.scanner === scanner else { return }
            show(tree)
            keep(tree, paths)
            if searchWhenDone { search(query) }
        }
    }

    private static func isCloud(_ paths: [String]) -> Bool {
        paths.allSatisfy { path in ["/Library/Mobile Documents/", "/Library/CloudStorage/"].contains { path.hasPrefix(NSHomeDirectory() + $0) } }
    }

    // Nothing changes the tree while this copies it. Writing the copy goes on in the background.
    private func save(_ tree: FileTree, _ paths: [String]) async {
        guard ScanCache.isOn, tree.origin != nil else { return }
        let box = UncheckedBox(tree)
        guard let data = await Task.detached(priority: .userInitiated, operation: { ScanCache.encode(box.value) }).value else { return }
        Task.detached(priority: .utility) { try? ScanCache.save(data, paths) }
    }

    // Only reads the folders that changed since the last scan, which is in this window or was saved.
    private func scanChanges(_ paths: [String], _ current: FileTree?) {
        if current == nil {
            close()
            targets = paths
        }
        KeptScans.shared.forget(paths)
        tool = nil
        let progress = TaskProgress(), options = ScanOptions.current(), box = UncheckedBox(current), start = Date()
        activity = Activity(title: String(localized: "Looking for changes"), progress: progress)
        Recents.shared.add(paths)
        Task {
            let work = await Task.detached(priority: .userInitiated) { () -> UncheckedBox<(FileTree, Rescan.Result)?> in
                guard let tree = box.value ?? ScanCache.load(paths), let result = Rescan.read(tree, options: options, progress: progress) else { return UncheckedBox(nil) }
                return UncheckedBox((tree, result))
            }.value
            withExtendedLifetime(current) {}
            guard activity?.progress === progress else { return }
            guard !progress.isCancelled, current == nil || current === tree else { return activity = nil }
            guard let (tree, result) = work.value ?? nil else {
                activity = nil
                return scan(paths, everything: true)
            }
            isCloudFolder = Self.isCloud(paths)
            let logical = logical
            withLargeStack {
                Rescan.apply(result, to: tree)
                tree.recompute(logical: logical, free: Preferences.free, unknown: Preferences.unknown)
            }
            await save(tree, paths)
            guard activity?.progress === progress else { return }
            activity = nil
            guard !progress.isCancelled || current != nil else { return }
            (started, duration, self.options, reopened) = (start, Date().timeIntervalSince(start), options, false)
            show(tree)
            keep(tree, paths)
        }
    }

    // Adds what was found to the tree, so the list and the graph fill up during the scan.
    private func follow(_ scanner: Scanner, _ tree: FileTree) {
        Task {
            var next = Date()
            while self.scanner === scanner, tree.isReading {
                progress = scanner.progress
                if Date() >= next, !paused || tree.root.files != progress.files {
                    let begin = Date()
                    scanner.advance(tree, logical: logical)
                    if let value = progress(tree.root) { scanFraction = value }
                    revision += 1
                    // Views update before this continues. When that takes long, update less often.
                    try? await Task.sleep(for: .milliseconds(20))
                    next = begin.addingTimeInterval(min(2, max(0.5, Date().timeIntervalSince(begin) * 3)))
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    // How much of a folder is scanned, or nil if it is complete.
    func progress(_ node: Node) -> Double? {
        guard phase == .scanning, let value = tree?.progress(node) else { return nil }
        // The used space of a disk is known, which is more precise than counting folders.
        if node === tree?.root, let expected, expected > 0 { return min(0.99, Double(node.physical) / Double(expected)) }
        return min(0.99, value)
    }

    // Saves the large items of this scan, to compare a later scan with it.
    private func keep(_ tree: FileTree, _ paths: [String]) {
        earlierScans = History.entries(paths)
        guard History.isOn, !tree.incomplete else { return }
        var rows = ""
        withLargeStack { rows = History.rows(tree) }
        let size = tree.used(false), items = tree.roots.reduce(0) { $0 + $1.items }, date = tree.scanned, text = rows
        Task.detached(priority: .utility) { try? History.save(text, paths: paths, date: date, size: size, items: items) }
    }

    func scan(_ device: MTPDevice) {
        scanRemote(device.name) { options, progress in try device.scan(options: options, progress: progress) }
    }

    func scan(_ target: CloudTarget, _ credentials: CloudCredentials) {
        if target.service == .sftp {
            return scanRemote(target.name) { options, progress in
                try SFTPScanner(target, credentials, options: options, progress: progress) { question, isSecret, isChoice in
                    DispatchQueue.main.sync { MainActor.assumeIsolated { Self.answer(question, target.name, isSecret: isSecret, isChoice: isChoice) } }
                }.scan()
            }
        }
        scanRemote(target.name) { options, progress in try await CloudScanner(target, credentials, options: options, progress: progress).scan() }
    }

    private func scanRemote(_ name: String, _ work: @escaping @Sendable (ScanOptions, TaskProgress) async throws -> FileTree) {
        guard phase != .scanning, activity == nil else { return }
        close()
        let progress = TaskProgress(), options = ScanOptions.current()
        let again = { [weak self] in self?.scanRemote(name, work) }
        activity = Activity(title: String(localized: "Scanning") + " " + name, progress: progress)
        Task {
            while activity?.progress === progress {
                if progress.files > 0 { activity?.detail = Format.count(progress.files, "file") }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> UncheckedBox<Result<FileTree, Error>> in
                do { return UncheckedBox(.success(try await work(options, progress))) } catch { return UncheckedBox(.failure(error)) }
            }.value
            guard activity?.progress === progress else { return }
            activity = nil
            guard !progress.isCancelled else { return }
            switch result.value! {
            case .success(let tree):
                repeatRemote = { again() }
                show(tree)
            case .failure(let failure): error = failure.localizedDescription
            }
        }
    }

    func pause() {
        paused.toggle()
        scanner?.setPaused(paused)
    }

    // Keeps the items that were found.
    func stop() { scanner?.stop() }

    // What was there before comes back when folders are only read again.
    func discard() {
        scanner?.stop()
        guard rescanned.isEmpty else { return goesBack = true }
        close(keep: false)
    }

    func close(keep: Bool = true) {
        if keep, idle, let tree, tree.isLocal, !tree.incomplete, let options {
            KeptScans.shared.add(.init(paths: tree.roots.map(\.name), tree: tree, options: options, measure: measure, started: started, duration: duration, isCloudFolder: isCloudFolder, earlier: earlierScans,
                                       duplicates: allDuplicates, folders: allFolders, photos: allPhotos, unused: allUnused, used: used, findings: findings, gone: gone, stale: stale))
            self.tree = nil
        }
        (options, reopened, rescanned, goesBack) = (nil, false, [], false)
        activity?.progress?.cancel()
        scanner = nil
        watcher.stop()
        watcher.clear()
        targets = []
        (gone, stale) = ([], [])
        previewURL = nil
        selection = []
        (zoom, hover, duplicates, duplicateFolders, similarPhotos, results, findings) = (nil, nil, nil, nil, nil, nil, nil)
        forgetFound()
        (unused, used, comparison, earlierScans, repeatRemote, isCloudFolder) = (nil, [:], nil, [], nil, false)
        largest = []
        searchText = ""
        pane = .files
        phase = .start
        if let old = tree { tree = nil; Self.release(old) }
        revision += 1
    }

    // Freeing millions of items takes a moment, so do it away from the main thread. Views let go of the scan first.
    static func release<T>(_ items: T) {
        let box = UncheckedBox(items)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            DispatchQueue.global(qos: .utility).async { withLargeStack { box.clear() } }
        }
    }

    private func show(_ result: FileTree) {
        scanner = nil
        let old = tree === result ? nil : tree
        tree = result
        phase = .ready
        if let old {
            // Items only know their folders while their scan exists, so nothing may keep items of the old one.
            old.root.flags.insert(.removed)
            (duplicates, duplicateFolders, similarPhotos, results, findings, unused, used, comparison) = (nil, nil, nil, nil, nil, nil, [:], nil)
            forgetFound()
        }
        updated()
        if let old { Self.release(old) }
        settle()
    }

    func deleted(_ paths: [String], changed: Set<String>) {
        guard phase == .scanning || tree?.isLocal == true else { return }
        gone += paths
        stale.formUnion(changed)
        settle()
    }

    private func settle() {
        guard canChange, let tree, !gone.isEmpty || !stale.isEmpty else { return }
        let nodes = Cleanup.outermost(gone.compactMap(tree.find).filter { !$0.flags.contains(.root) && !Cleanup.exists($0.path) })
        let changed = stale.filter { tree.find($0) != nil }
        (gone, stale) = ([], [])
        guard !nodes.isEmpty || !changed.isEmpty else { return }
        update(Array(changed), title: String(localized: "Refreshing"), removing: nodes)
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
        allUnused?.removeAll { !$0.node.isAlive }
        if let all = allDuplicates {
            for group in all.groups { group.files.removeAll { !$0.isAlive || $0.flags.contains(.sharedLink) } }
            allDuplicates!.groups = all.groups.filter { $0.files.count > 1 }
        }
        if let all = allFolders {
            for group in all.groups { group.files.removeAll { !$0.isAlive } }
            allFolders!.groups = all.groups.filter { $0.files.count > 1 }
        }
        if let all = allPhotos {
            for group in all.groups { group.files.removeAll { !$0.isAlive } }
            allPhotos!.groups = all.groups.filter { $0.files.count > 1 }
        }
        applyOptions()
    }

    func recompute() {
        guard let tree, idle else { return }
        if tree.isLocal { for node in tree.roots where tree.spaces[ObjectIdentifier(node)] != nil { tree.spaces[ObjectIdentifier(node)] = Volumes.space(node.name) } }
        tree.recompute(logical: logical, free: Preferences.free, unknown: Preferences.unknown)
        updated()
    }

    func rescan(everything: Bool = false) {
        if idle, let repeatRemote { return repeatRemote() }
        guard canChange else { return }
        let paths = tree?.roots.map(\.name) ?? targets
        scan(paths, everything: everything)
    }

    // Reads folders again like a new scan does, with its progress and with sizes that grow in the list.
    func refresh(_ nodes: [Node]) {
        guard canChange, let tree else { return }
        var unique = [ObjectIdentifier: Node]()
        for node in nodes {
            // Only folders can be read, so a file follows the folder around it.
            guard let folder = node.isLeaf ? node.parent : node else { continue }
            for item in folder.kind == .computer ? folder.children : [folder] { unique[ObjectIdentifier(item)] = item }
        }
        let folders = Cleanup.outermost(Array(unique.values)).filter(\.isAlive), paths = folders.map(\.path)
        guard !folders.isEmpty else { return }
        let whole = tree.roots.allSatisfy { root in folders.contains { $0 === root } }, wholeDisk = tree.roots.contains { $0.name == "/" }
        let options = ScanOptions.current(), locations = tree.roots.map(\.name), begin = Date(), logical = logical
        let origin = whole && ScanCache.isOn ? ScanOrigin(locations, options) : nil
        let scanner = Scanner(paths, options: options, wholeDisk: wholeDisk, part: true)
        self.scanner = scanner
        if pane != .files || tool != nil {
            pane = .files
            selection = folders
        }
        (rescanned, goesBack, searchWhenDone, paused, scanFraction, progress, hover) = (folders, false, false, false, 0, ScanProgress(), nil)
        let spaces = folders.map { $0.kind == .volume ? Volumes.space($0.path) : nil }
        expected = !whole || spaces.contains { $0 == nil } ? nil : spaces.total { $0!.total - $0!.free }
        phase = .scanning
        Task {
            let found = await Task.detached(priority: .userInitiated) {
                paths.map { path -> stat? in var info = stat(); return stat(path, &info) == 0 ? info : nil }
            }.value
            guard self.scanner === scanner, self.tree === tree else { return }
            let all = Array(zip(folders, found))
            let there = all.compactMap { node, info in info.map { (node: node, info: $0) } }
            // A scan always keeps its own locations, also when they are gone.
            if !goesBack { tree.remove(all.filter { $1 == nil && !$0.flags.contains(.root) }.map(\.0)) }
            if !there.isEmpty, !goesBack {
                scanner.start(tree, again: there, logical: logical)
                revision += 1
                follow(scanner, tree)
                let spaces = await Task.detached(priority: .userInitiated) { scanner.wait() }.value
                guard self.scanner === scanner, self.tree === tree else { return }
                let keeping = !goesBack
                withLargeStack { scanner.finishAgain(tree, spaces, keeping: keeping, logical: self.logical, free: Preferences.free, unknown: Preferences.unknown) }
                if keeping {
                    if scanner.isStopped { tree.incomplete = true } else { scanFraction = 1 }
                    progress = scanner.progress
                    if whole, there.count == folders.count {
                        (tree.scanned, tree.origin, tree.incomplete) = (Date(), scanner.isStopped ? nil : origin, scanner.isStopped)
                        (self.options, started, duration, reopened) = (options, begin, Date().timeIntervalSince(begin), false)
                        await save(tree, locations)
                        guard self.scanner === scanner, self.tree === tree else { return }
                        KeptScans.shared.forget(locations)
                        keep(tree, locations)
                    } else {
                        // A tree with parts that follow other settings can't be the start of a quick rescan.
                        if tree.origin?.options != options { tree.origin = nil }
                        if self.options != options { self.options = nil }
                    }
                }
            } else { withLargeStack { tree.recompute(logical: self.logical, free: Preferences.free, unknown: Preferences.unknown) } }
            let read = whole && !goesBack
            self.scanner = nil
            (rescanned, goesBack, phase) = ([], false, .ready)
            if read {
                // Nothing may keep items that aren't in the scan anymore, because they take as much memory as the scan.
                (duplicates, duplicateFolders, similarPhotos, results, findings, unused, used, comparison) = (nil, nil, nil, nil, nil, nil, [:], nil)
                forgetFound()
            }
            updated()
            if read { Self.release(tree.takeRemoved()) }
            settle()
            if searchWhenDone { search(query) }
        }
    }

    // Reads folders again without leaving the view.
    func reload(_ nodes: [Node]) {
        guard canChange else { return }
        let folders = nodes.compactMap { $0.isLeaf ? $0.parent : $0 }
        update(folders.map(\.path), title: String(localized: "Refreshing"), removing: [])
    }

    // Drops removed items and scans changed folders again.
    private func update(_ paths: [String], title: String, removing removed: [Node]) {
        guard let tree, activity == nil else { return }
        tree.remove(removed.filter { !$0.flags.contains(.root) })
        var unique = [String: Node]()
        for path in paths {
            guard var node = tree.find(path) else { continue }
            // Only folders can be read, so a file follows the folder around it.
            if node.isLeaf, let parent = node.parent { node = parent }
            if node.kind != .computer { unique[node.path] = node }
        }
        let folders = Cleanup.outermost(Array(unique.values)).filter(\.isAlive).map(\.path)
        guard !folders.isEmpty else { return recompute() }
        activity = Activity(title: title)
        Task {
            let options = ScanOptions.current()
            // A tree with parts that follow other settings can't be the start of a quick rescan.
            if tree.origin?.options != options { tree.origin = nil }
            if self.options != options { self.options = nil }
            let wholeDisk = tree.roots.contains { $0.name == "/" }
            let scans = await Task.detached(priority: .userInitiated) {
                UncheckedBox(folders.map { ($0, Cleanup.exists($0) ? Scanner([$0], options: options, wholeDisk: wholeDisk, part: true).run() : nil) })
            }.value
            activity = nil
            guard self.tree === tree else { return }
            for (path, scan) in scans.value ?? [] {
                guard let node = tree.find(path) else { continue }
                if let scan {
                    // A location that is the whole scan can't be swapped inside its tree.
                    if node === tree.root {
                        scan.origin = tree.origin
                        return show(scan)
                    }
                    _ = tree.replace(node, with: scan)
                } else { tree.remove([node]) }
            }
            recompute()
        }
    }

    // MARK: Selection and zoom

    func select(_ node: Node) {
        selection = [node]
        if pane == .changes { pane = .files }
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

    private func analyze<T>(_ title: String, _ work: @escaping (Node, TaskProgress) throws -> T, cancelled: @escaping () -> Void = {}, then finish: @escaping (T) -> Void) {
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
            guard self.tree === tree else { return }
            guard !progress.isCancelled else { return cancelled() }
            switch result.value! {
            case .success(let value): finish(value)
            case .failure(let failure): error = failure.localizedDescription
            }
        }
    }

    func findDuplicates() {
        guard canChange else { return }
        if compared == .folders { return findDuplicateFolders() }
        if compared == .photos { return findSimilarPhotos() }
        let algorithm = DuplicateHash.current, minimum = duplicateMinimum
        pane = .duplicates
        analyze(String(localized: "Comparing files"), { Duplicates.find(in: $0, minimum: minimum, algorithm: algorithm, progress: $1) }) { self.allDuplicates = ($0, minimum); self.applyOptions() }
    }

    private func findDuplicateFolders() {
        let algorithm = DuplicateHash.current, minimum = duplicateMinimum
        pane = .duplicates
        analyze(String(localized: "Comparing folders"), { DuplicateFolders.find(in: $0, minimum: minimum, algorithm: algorithm, progress: $1) }, cancelled: resetMinimum) { self.allFolders = ($0, minimum); self.applyOptions() }
    }

    private func findSimilarPhotos() {
        let minimum = duplicateMinimum
        pane = .duplicates
        analyze(String(localized: "Comparing photos"), { SimilarPhotos.find(in: $0, minimum: minimum, progress: $1) }, cancelled: resetMinimum) { self.allPhotos = ($0, minimum); self.applyOptions() }
    }

    // The smallest size that the last search looked at.
    private var searchedFrom: Int64? {
        switch compared {
        case .files: allDuplicates?.from
        case .folders: allFolders?.from
        case .photos: allPhotos?.from
        }
    }

    // Smaller versions of a photo are often below the size that matters for other files, so photos have their own setting.
    var minimumKey: String { compared == .photos ? "photoMinimum" : "duplicateMinimum" }
    private var duplicateMinimum: Int64 { Self.minimum(minimumKey) }
    private static func minimum(_ key: String) -> Int64 { Int64(UserDefaults.standard.integer(forKey: key)) * 1000 }

    private func forgetFound() {
        widening?.cancel()
        (allDuplicates, allFolders, allPhotos, allUnused) = (nil, nil, nil, nil)
    }

    private func applyOptions() {
        let minimum = Self.minimum("duplicateMinimum"), smallest = Self.minimum("photoMinimum")
        duplicates = allDuplicates.map { $0.groups.filter { $0.size >= minimum } }
        duplicateFolders = allFolders.map { $0.groups.filter { $0.size >= minimum } }
        // Similar photos have different sizes, so a group can lose some of them.
        similarPhotos = allPhotos.map { $0.groups.compactMap { group in
            let files = group.files.filter { $0.logical >= smallest }
            return files.count == group.files.count ? group : files.count < 2 ? nil : DuplicateGroup(algorithm: group.algorithm, hash: "", size: files[0].logical, files: files, clones: group.clones)
        } }
        unused = allUnused.map { all in
            let minimum = Int64(UserDefaults.standard.integer(forKey: "unusedMinimum")) * 1_000_000
            let limit = Int64(Calendar.current.date(byAdding: .month, value: -UserDefaults.standard.integer(forKey: "unusedMonths"), to: Date())!.timeIntervalSince1970)
            return all.filter { $0.node.physical >= minimum && $0.used < limit }.map(\.node)
        }
        // What is no longer in the list can't stay selected.
        let shown: [Node]? = switch pane {
        case .unused: unused
        case .duplicates: groups?.flatMap(\.files)
        default: nil
        }
        if let shown, !selection.isEmpty {
            let known = Set(shown.map(ObjectIdentifier.init)), kept = selection.filter { known.contains(ObjectIdentifier($0)) }
            if kept.count < selection.count { selection = kept }
        }
        revision += 1
    }

    // Shows what matches the sliders at once. Smaller files than before still have to be compared, when the slider rests.
    func optionsChanged() {
        applyOptions()
        widening?.cancel()
        guard pane == .duplicates, let from = searchedFrom, duplicateMinimum < from else { return }
        widening = Task {
            try? await Task.sleep(for: .milliseconds(500))
            while !Task.isCancelled, activity != nil { try? await Task.sleep(for: .milliseconds(100)) }
            guard !Task.isCancelled, pane == .duplicates, canChange else { return }
            switch compared {
            case .files: findSmallerDuplicates()
            case .folders: findDuplicateFolders()
            case .photos: findSimilarPhotos()
            }
        }
    }

    private func findSmallerDuplicates() {
        let algorithm = DuplicateHash.current, minimum = duplicateMinimum
        guard let known = allDuplicates, minimum < known.from else { return }
        analyze(String(localized: "Comparing files"), { Duplicates.find(in: $0, minimum: minimum, below: known.from, algorithm: algorithm, progress: $1) }, cancelled: resetMinimum) { new in
            guard let known = self.allDuplicates else { return }
            self.allDuplicates = ((known.groups + new).sorted { ($0.reclaimable, $0.physical) > ($1.reclaimable, $1.physical) }, minimum)
            self.applyOptions()
        }
    }

    // A stopped search leaves the slider at the size that the list has.
    private func resetMinimum() {
        guard let from = searchedFrom, duplicateMinimum < from else { return }
        UserDefaults.standard.set(Int(from / 1000), forKey: minimumKey)
    }

    func run(_ saved: SavedSearch) {
        guard idle else { return }
        search(saved.query)
        savedSearch = saved.id
    }

    // The search whose results are shown was just saved.
    func mark(_ saved: SavedSearch) { if pane == .search, saved.query == query { savedSearch = saved.id } }

    // Opens the inspector with an explanation of the selection.
    func explain() {
        UserDefaults.standard.set(true, forKey: "inspector")
        UserDefaults.standard.set("Details", forKey: "inspectorTab")
    }

    func search(_ query: SearchQuery) {
        self.query = query
        searchText = query.text
        if phase == .scanning { return searchWhenDone = true }
        pane = .search
        let logical = logical
        let box = tree.map(UncheckedBox.init)
        analyze(String(localized: "Searching"), { try query.run(in: $0, logical: logical, tree: box?.value, progress: $1) }) { self.results = $0; self.revision += 1 }
    }

    func findPermissions() {
        guard tree?.isRemote != true else { return }
        pane = .permissions
        analyze(String(localized: "Checking permissions"), { Permissions.find(in: $0, progress: $1) }) { self.findings = $0; self.revision += 1 }
    }

    func findUnused() {
        guard canChange else { return }
        // The widest options, so that the sliders only have to choose from this.
        let minimum = Int64(min(Steps.unused[0], UserDefaults.standard.integer(forKey: "unusedMinimum"))) * 1_000_000
        let before = Calendar.current.date(byAdding: .month, value: -Steps.months[0], to: Date())!
        pane = .unused
        analyze(String(localized: "Looking for unused files"), { Unused.find(in: $0, minimum: minimum, before: before, progress: $1) }) { items in
            self.used = Dictionary(items.map { (ObjectIdentifier($0.node), $0.used) }, uniquingKeysWith: { first, _ in first })
            self.allUnused = items
            self.applyOptions()
        }
    }

    // MARK: Comparison

    func compare(_ entry: History.Entry) { compare { try History.load(entry) } }

    func compareReport() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.commaSeparatedText, .json]
        panel.message = String(localized: "Choose a scan report saved by MacDirStat or WinDirStat.")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        compare { try Reports.load(url, logical: false, free: false, unknown: false) }
    }

    private func compare(_ load: @escaping () throws -> FileTree) {
        guard let tree, idle else { return }
        let logical = logical, current = UncheckedBox(tree)
        pane = .compare
        analyze(String(localized: "Comparing scans"), { _, progress -> ComparisonResult in
            let other = try load(), tree = current.value!
            var result: Result<ComparisonResult, Error>!
            withLargeStack {
                result = Result {
                    // Reports can be opened in any order, so the dates decide which scan is older.
                    let (old, new) = other.scanned <= tree.scanned ? (other, tree) : (tree, other)
                    guard !Set(old.roots.map(\.name)).isDisjoint(with: new.roots.map(\.name)) else {
                        throw AppError(String(localized: "These scans are of different locations."))
                    }
                    return ComparisonResult(before: old.scanned, after: new.scanned, partial: other.minimum > 0, items: Comparison.run(old, new, logical: logical, progress: progress))
                }
            }
            return try result.get()
        }) { self.comparison = $0 }
    }

    // MARK: Reports

    func openReport(_ url: URL) {
        guard phase != .scanning, activity == nil else { return }
        close()
        activity = Activity(title: String(localized: "Opening report"))
        let (logical, free, unknown) = (logical, Preferences.free, Preferences.unknown)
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
        panel.message = String(localized: "Choose a scan report saved by MacDirStat or WinDirStat.")
        if panel.runModal() == .OK, let url = panel.url { openReport(url) }
    }

    enum Report { case scan, duplicates, permissions }

    func save(_ report: Report) {
        guard let tree, idle else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText, .json]
        panel.offerFormats()
        panel.nameFieldStringValue = switch report {
        case .scan: "\(title) scan"
        case .duplicates: "\(title) duplicates"
        case .permissions: "\(title) permissions"
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let groups = duplicates ?? [], nodes = findings ?? []
        let box = UncheckedBox(tree)
        analyze(String(localized: "Saving report"), { _, _ in
            switch report {
            case .scan: try Reports.save(box.value, to: url)
            case .duplicates: try Reports.save(groups, to: url)
            case .permissions: try Reports.savePermissions(nodes, to: url)
            }
        }) { }
    }

    // MARK: Cleanup

    var real: [Node] { selection.filter { $0.kind == .file || $0.kind == .folder || $0.kind == .volume } }
    var removable: [Node] { canChange ? Cleanup.outermost(real).filter { !Cleanup.isProtected($0) && !DeletionQueue.shared.isDeleting($0.path) } : [] }
    // Items that can be moved or changed now, without disturbing a deletion inside them.
    var editable: [Node] { removable.filter { !DeletionQueue.shared.containsDeletion($0.path) } }

    static func confirm(_ title: String, _ text: String, _ button: String, critical: Bool = false) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.alertStyle = critical ? .critical : .warning
        let action = alert.addButton(withTitle: button)
        alert.addButton(withTitle: String(localized: "Cancel"))
        if critical {
            action.hasDestructiveAction = true
            action.keyEquivalent = ""
        }
        return alert.runModal() == .alertFirstButtonReturn
    }

    // Shows a question of a server. Returns nil when the person cancels.
    private static func answer(_ question: String, _ server: String, isSecret: Bool, isChoice: Bool) -> String? {
        if isChoice { return confirm(String(localized: "Connect to this server for the first time?"), server + "\n\n" + question.replacing(/\s*Are you sure[\s\S]*$/, with: "") + "\n\n" + String(localized: "Compare this fingerprint with that of your server if you can."), String(localized: "Connect")) ? "yes" : nil }
        let alert = NSAlert(), field = isSecret ? NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24)) : NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        alert.messageText = server
        alert.informativeText = question
        alert.accessoryView = field
        alert.addButton(withTitle: String(localized: "Connect"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.window.initialFirstResponder = field
        return alert.runModal() == .alertFirstButtonReturn ? field.stringValue : nil
    }

    private func summary(_ nodes: [Node]) -> String {
        let size = Format.size(nodes.reduce(0) { $0 + $1.physical })
        return nodes.count == 1 ? String(localized: "“\(nodes[0].displayName)” uses \(size).") : String(localized: "\(nodes.count) items use \(size).")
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
            update(changed + extra, title: String(localized: "Refreshing"), removing: gone)
            if !failures.isEmpty {
                error = failures.prefix(5).joined(separator: "\n") + (failures.count > 5 ? String(localized: "\nand \(failures.count - 5) more") : "")
            }
        }
    }

    private func requests(_ nodes: [Node]) -> [DeletionQueue.Request] {
        nodes.map { .init(path: $0.path, folder: !$0.isLeaf, size: $0.physical, count: $0.items + 1) }
    }

    // Without the items that something else already deleted.
    private func present(_ nodes: [Node]) -> [Node] {
        let gone = Missing.check(nodes.map { ($0.path, $0.displayName) })
        return gone.isEmpty ? nodes : nodes.filter { !gone.contains($0.path) }
    }

    func trash() {
        let nodes = present(removable), list = requests(nodes)
        guard !nodes.isEmpty else { return }
        if UserDefaults.standard.bool(forKey: "confirmTrash") {
            guard Self.confirm(String(localized: "Move to Trash?"), summary(nodes) + String(localized: " The space becomes available when you empty the Trash."), String(localized: "Move to Trash")) else { return }
        }
        DeletionQueue.shared.add(list, .trash)
    }

    func delete() {
        let nodes = present(removable), list = requests(nodes)
        guard !nodes.isEmpty, Self.confirm(String(localized: "Delete Immediately?"), summary(nodes) + String(localized: " You can’t undo this."), String(localized: "Delete"), critical: true) else { return }
        DeletionQueue.shared.add(list, .delete)
    }

    // Nothing is deleted until the person starts the queue.
    func addToQueue() { DeletionQueue.shared.add(requests(present(removable)), .delete, review: true) }

    func emptyFolder() {
        let nodes = present(removable.filter { !$0.isLeaf })
        guard !nodes.isEmpty, Self.confirm(String(localized: "Move the contents to the Trash?"), summary(nodes) + String(localized: " The folders stay in place."), String(localized: "Move to Trash")) else { return }
        var list = [DeletionQueue.Request]()
        for folder in nodes {
            let path = folder.path
            let known = Dictionary(folder.children.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
            do {
                // The folder can also hold items that the scan left out.
                for name in try FileManager.default.contentsOfDirectory(atPath: path) {
                    let node = known[name]
                    list.append(.init(path: path + "/" + name, folder: node.map { !$0.isLeaf } ?? false, size: node?.physical ?? 0, count: (node?.items ?? 0) + 1))
                }
            } catch { self.error = error.localizedDescription }
        }
        DeletionQueue.shared.add(list, .trash)
    }

    func removeEmptyFolders() {
        let nodes = present(Cleanup.outermost(real)).filter { !$0.isLeaf && !DeletionQueue.shared.isDeleting($0.path) && !DeletionQueue.shared.containsDeletion($0.path) }
        guard canChange, !nodes.isEmpty, Self.confirm(String(localized: "Remove empty folders?"), String(localized: "MacDirStat removes the empty folders inside the selection. Apps and other packages are skipped."), String(localized: "Remove")) else { return }
        perform(String(localized: "Removing empty folders"), nodes, refreshParents: true) { path in
            let removed = Cleanup.removeEmptyFolders(in: path)
            Task { @MainActor in DeletionQueue.shared.recordEmptyFolders(removed) }
        }
    }

    func move() {
        let nodes = present(editable)
        guard !nodes.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = String(localized: "Move Here")
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        perform(String(localized: "Moving"), nodes, refresh: [folder.path]) { path in
            try FileManager.default.moveItem(at: URL(fileURLWithPath: path), to: folder.appendingPathComponent((path as NSString).lastPathComponent))
        }
    }

    func removeQuarantine() {
        let nodes = present(editable)
        guard !nodes.isEmpty, Self.confirm(String(localized: "Remove the download warning?"), String(localized: "macOS no longer checks these items when you open them for the first time. Only do this for files that you trust."), String(localized: "Remove")) else { return }
        perform(String(localized: "Removing quarantine"), nodes) { _ = Cleanup.removeQuarantine($0) }
    }

    func setDates(modified: Date, created: Date?) {
        perform(String(localized: "Changing dates"), present(editable), refreshParents: true) {
            var values: [FileAttributeKey: Any] = [.modificationDate: modified]
            if let created { values[.creationDate] = created }
            try FileManager.default.setAttributes(values, ofItemAtPath: $0)
        }
    }

    // Finder shows the same tags, because they are stored with the files.
    func setTag(_ name: String, _ isOn: Bool) {
        let nodes = present(editable), paths = nodes.map(\.path)
        guard !paths.isEmpty else { return }
        Task {
            let failures = await Task.detached(priority: .userInitiated) {
                paths.compactMap { path -> String? in do { try FinderTags.change(name, isOn, path); return nil } catch { return error.localizedDescription } }
            }.value
            TagCache.shared.clear()
            if !failures.isEmpty { error = failures.prefix(5).joined(separator: "\n") + (failures.count > 5 ? String(localized: "\nand \(failures.count - 5) more") : "") }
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
        guard !nodes.isEmpty else { return error = String(localized: "These files already share their storage.") }
        guard Self.confirm(String(localized: "Share storage between duplicates?"), String(localized: "\(Format.count(nodes.count, "file")) will become APFS clones of an identical file. Every file stays in place and can be changed separately. Contents are compared again first."), String(localized: "Share Storage")) else { return }
        perform(String(localized: "Sharing storage"), nodes, refreshParents: true) { try Cleanup.replaceWithClone(of: sources[$0]!, at: $0) }
        (self.duplicates, allDuplicates) = (nil, nil)
    }

    func selectExtraCopies() {
        selection = (groups ?? []).flatMap { $0.files.dropFirst() }
    }

    func emptyTrash() {
        guard Self.confirm(String(localized: "Empty the Trash?"), String(localized: "Finder permanently deletes everything in the Trash. You can’t undo this."), String(localized: "Empty Trash"), critical: true) else { return }
        DeletionQueue.shared.emptyTrash()
    }

    func run(_ item: CustomCleanup) {
        let nodes = present(editable.filter(item.accepts))
        guard !nodes.isEmpty else { return }
        if item.confirm {
            guard Self.confirm(String(localized: "Run “\(item.title)”?"), String(localized: "This runs a command on \(Format.count(nodes.count, "item")):") + "\n\n" + item.command, String(localized: "Run")) else { return }
        }
        perform(item.title, nodes, refreshParents: item.refresh) { try item.run($0) }
    }

    // MARK: Opening

    func open() { guard canOpen else { return }; for node in present(Array(real.prefix(20))) { NSWorkspace.shared.open(node.url) } }
    func reveal() { guard canOpen else { return }; let nodes = present(Array(real.prefix(200))); if !nodes.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(nodes.map(\.url)) } }
    func preview() { guard canOpen else { return }; previewURL = previewURL == nil ? present(Array(real.prefix(1))).first?.url : nil }

    func copyPaths() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(real.map(\.path).joined(separator: "\n"), forType: .string)
    }

    func openTerminal() {
        guard canOpen, let node = present(Array(real.prefix(1))).first, let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else { return }
        let folder = node.isLeaf ? node.url.deletingLastPathComponent() : node.url
        NSWorkspace.shared.open([folder], withApplicationAt: terminal, configuration: NSWorkspace.OpenConfiguration())
    }

    var protectable: [Node] { tree?.isLocal == true ? real.filter { !$0.isLeaf } : [] }

    // Keeps folders safe from everything that deletes or changes files.
    func setProtected(_ value: Bool) {
        let paths = protectable.map(\.path)
        if value { ProtectedFolders.add(paths) } else { ProtectedFolders.remove(paths) }
        revision += 1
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
            let kind = if !exists { String(localized: "Removed") } else if has(kFSEventStreamEventFlagItemRenamed) { String(localized: "Moved") }
                else if has(kFSEventStreamEventFlagItemModified) { String(localized: "Modified") } else if has(kFSEventStreamEventFlagItemCreated) { String(localized: "Created") } else { String(localized: "Attributes") }
            next += 1
            fresh.append(Change(id: next, date: Date(), path: path, kind: kind, size: exists && info.st_mode & S_IFMT == S_IFREG ? Int64(info.st_size) : nil))
        }
        changes = Array((fresh.reversed() + changes).prefix(2000))
    }
}
