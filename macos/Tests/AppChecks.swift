import AppKit
import SwiftUI

// Uses a window like an impatient person: random clicks in the lists and the graph while scans, searches and deletions are running.
// It only works with files in its own temporary folder, never uses the Trash and never shows a question.
@main @MainActor enum AppChecks {
    static var failures = 0
    static func check(_ condition: Bool, _ message: String, line: Int = #line) {
        if !condition { failures += 1; print("FAILED line \(line): \(message)") }
    }

    static func write(_ path: String, _ size: Int) {
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: path, contents: Data(repeating: UInt8(size % 7), count: size))
    }

    static func pump(_ seconds: Double) { RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds)) }
    static func wait(_ text: String, _ done: () -> Bool) {
        let end = Date(timeIntervalSinceNow: 20)
        while !done(), Date() < end { pump(0.01) }
        check(done(), "\(text) ends")
    }

    // Small enough to run without a script around it, but with everything that a window shows for a scan.
    struct Screen: View {
        let session: Session
        let style: GraphStyle
        var body: some View {
            VStack {
                PaneView(session: session)
                GraphView(session: session, options: GraphOptions(style: style), highlight: nil)
            }.modifier(LanguageEnvironment())
        }
    }

    static func main() throws {
        setvbuf(stdout, nil, _IONBF, 0)
        let work = CommandLine.arguments[1], base = work + "/files", seed = UInt64(CommandLine.arguments[2])!, length = Double(CommandLine.arguments[3])!
        let domain = ProcessInfo.processInfo.processName
        precondition(Bundle.main.bundleIdentifier == nil, "never use the settings of the real app")
        defer { UserDefaults.standard.removePersistentDomain(forName: domain) }
        UserDefaults.standard.register(defaults: Preferences.defaults)
        UserDefaults.standard.set(1, forKey: "duplicateMinimum")
        // Every scan reads everything here, except in the checks of quick rescans.
        UserDefaults.standard.set(false, forKey: "instantRescan")
        ScanCache.folder = URL(fileURLWithPath: work + "/Scans")
        History.folder = URL(fileURLWithPath: work + "/History")
        NSApplication.shared.setActivationPolicy(.prohibited)
        // Opening a cleanup tool starts its search, which would look through the real home folder.
        CleanupSearch.finder = { kind, _ in SidebarChecks.madeUp(kind) }
        Missing.tell = { SidebarChecks.told += $0 }

        if CommandLine.arguments.count > 5, CommandLine.arguments[4] == "--sidebar" {
            UserDefaults.standard.register(defaults: ["hasSeenWelcome": true, "duplicateMinimum": 0])
            SidebarChecks.run(base, part: Int(seed), of: Int(CommandLine.arguments[5])!)
            UserDefaults.standard.removePersistentDomain(forName: domain)
            exit(failures == 0 ? 0 : 1)
        }

        var random = Random(seed)
        func number(_ range: Range<Int>) -> Int { Int.random(in: range, using: &random) }
        func path() -> String { base + "/\(number(0..<8))/\(number(0..<12))/f\(number(0..<20)).\(["txt", "jpg", "mov"][number(0..<3)])" }
        for _ in 0..<500 { write(path(), number(0..<30_000)) }

        let queue = DeletionQueue.shared
        let sessions = [Session(), Session()]
        var windows = [NSWindow]()
        for (index, session) in sessions.enumerated() {
            Router.shared.add(session)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: Screen(session: session, style: GraphStyle.allCases[(index + Int(seed)) % 3]))
            windows.append(window)
        }

        // Deletions are started here without the question that the app asks first.
        func requests(_ session: Session) -> [DeletionQueue.Request] {
            session.removable.map {
                precondition($0.path.hasPrefix(base + "/"), "only temporary files")
                return .init(path: $0.path, folder: !$0.isLeaf, size: $0.physical, count: $0.items + 1)
            }
        }
        func anyNode(_ session: Session) -> Node? {
            guard var node = session.tree?.root else { return nil }
            for _ in 0..<number(1..<5) { guard let next = node.children.randomElement(using: &random) else { break }; node = next }
            return node
        }

        // Two requests in the same moment must not start two workers.
        for name in ["first", "second"] { for index in 0..<400 { write(work + "/files/queue \(name)/\(index)", 10) } }
        for name in ["first", "second"] { queue.add([.init(path: base + "/queue " + name, folder: true, size: 1, count: 401)], .delete) }
        var most = 0
        wait("the first deletions") { most = max(most, queue.items.filter { $0.state == .running }.count); return !queue.running && queue.pending.isEmpty }
        check(most == 1 && !Cleanup.exists(base + "/queue first") && !Cleanup.exists(base + "/queue second"), "\(most) deletions at the same time")
        check(queue.history.map(\.item.name) == ["queue first", "queue second"] && queue.history.allSatisfy { $0.item.folder && $0.item.state == .done }, "one history row per deleted folder after the queue clears")
        queue.add([.init(path: base + "/queue first", folder: true, size: 1, count: 401)], .delete)
        wait("a missing item") { !queue.running && queue.pending.isEmpty }
        check(queue.history.count == 2, "an already missing folder is not recorded again")

        // An update shows the notes of every version that was skipped, without Windows releases and drafts.
        func release(_ tag: String, _ build: String?, _ body: String, draft: Bool = false, beta: Bool = false) -> [String: Any] {
            let files = build.map { ["MacDirStat-\($0)-macOS.dmg", "appcast.xml"] } ?? ["WinDirStat.msi"]
            return ["tag_name": tag, "body": body, "draft": draft, "prerelease": beta, "assets": files.map { ["name": $0] }]
        }
        let published = try! JSONSerialization.data(withJSONObject: [
            release("1.9", "1.9.0", "## 1.9\r\n\r\n### New\r\n- Nine"), release("v1.10.1", "1.10.1", "\r\n## v1.10.1\r\n- Ten one"), release("1.10", "1.10.0", "- Ten"),
            release("1.8", "1.8.0", "Installed"), release("1.7", "1.7.0", "Old"), release("1.8.5", "1.8.5", " \r\n"), release("2", nil, "Windows"),
            release("1.12", "1.12.0", "Draft", draft: true), release("1.11", "1.11.0", "Beta", beta: true)])
        func notes(_ beta: Bool, _ installed: String, _ newest: String) -> [String] {
            MacRelease.notes(try! MacRelease.parse(published, prereleases: beta).releases, after: installed, upTo: newest).map { $0.version + "=" + $0.markdown }
        }
        let skipped = notes(false, "1.8.0", "1.10.1").map { $0.replacing(/\n+/, with: "\n") }
        check(skipped == ["1.10.1=- Ten one", "1.10=- Ten", "1.9=### New\n- Nine"], "notes \(skipped)")
        check(!MacRelease.runs("1.2.0", on: 14) && !MacRelease.runs("1.0.0", on: 15) && MacRelease.runs("1.3.0", on: 14) && MacRelease.runs("1.10.0", on: 14) && MacRelease.runs("1.0.0", on: 26), "older versions need macOS 26")
        check(notes(true, "1.10.1", "1.11.0") == ["1.11=Beta"] && notes(false, "1.8.0", "1.9.0").count == 1 && notes(false, "1.10.1", "1.10.1").isEmpty, "notes of the right versions")

        // Refreshing the scanned folder itself replaces the whole scan. Nothing may still use the old one.
        let first = sessions[0]
        first.scan([base])
        wait("a scan") { first.phase == .ready }
        first.search(SearchQuery(text: "f1"))
        wait("a search") { first.activity == nil && first.results != nil }
        check(first.results?.isEmpty == false, "found files")
        first.selection = Array(first.results!.prefix(3))
        first.zoom = first.selection[0].parent
        let old = first.tree!.root, chosen = Set(first.selection.map(\.path))
        first.refresh([old])
        check(first.phase == .scanning && first.activity == nil, "it looks like a new scan")
        wait("a refresh") { first.activity == nil && first.phase == .ready }
        check(first.tree!.root === old && first.scanFraction == 1, "everything is read again")
        check(Set(first.selection.map(\.path)) == chosen && first.selection.allSatisfy { $0.isInside(first.tree!.root) }, "the selection moves to the new scan")
        check(first.zoom?.isInside(first.tree!.root) ?? true, "the zoomed folder moves to the new scan")
        check((first.results ?? []).allSatisfy { $0.isInside(first.tree!.root) }, "results of the old scan are gone")

        // A quick rescan keeps the tree and finds the same as a complete one.
        UserDefaults.standard.set(true, forKey: "instantRescan")
        first.scan([base], everything: true)
        wait("a complete scan") { first.phase == .ready && first.activity == nil }
        if first.tree!.origin != nil {
            let known = first.tree!
            write(base + "/7/fresh/new.txt", 12_345)
            try? FileManager.default.removeItem(atPath: base + "/0/0")
            pump(1.5)
            first.rescan()
            wait("a quick rescan") { first.activity == nil && first.phase == .ready }
            check(first.tree === known && known.find(base + "/7/fresh/new.txt")?.logical == 12_345 && known.find(base + "/0/0") == nil, "a quick rescan finds what changed")
            let other = sessions[1]
            wait("saving the scan") { ScanCache.has([base]) }
            pump(0.5)
            other.scan([base])
            wait("a scan from the saved one") { other.phase == .ready && other.activity == nil }
            check(other.tree?.root.logical == known.root.logical && other.tree?.root.files == known.root.files, "a saved scan is brought up to date")
            other.discard()
        } else { print("this disk keeps no list of changes") }
        UserDefaults.standard.set(false, forKey: "instantRescan")

        // Protecting a folder keeps its files out of every deletion.
        ProtectedFolders.add([base + "/7"])
        first.selection = [first.tree!.find(base + "/7")!, first.tree!.find(base + "/7/fresh/new.txt")!, first.tree!.root]
        check(first.removable.isEmpty, "protected items can't be chosen for deletion")
        queue.add([.init(path: base + "/7/fresh/new.txt", folder: false, size: 1, count: 1)], .delete)
        wait("a refused deletion") { !queue.running && queue.pending.isEmpty }
        check(Cleanup.exists(base + "/7/fresh/new.txt"), "a protected file stays")
        queue.clearResults()
        ProtectedFolders.remove([base + "/7"])

        // A graph that takes long to draw is not drawn again for each step of a new size.
        let canvas = GraphCanvas(first), large = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1600, height: 1000), styleMask: [.titled], backing: .buffered, defer: false)
        large.isReleasedWhenClosed = false
        large.contentView = NSView(frame: NSRect(x: 0, y: 0, width: 1600, height: 1000))
        canvas.frame = NSRect(x: 0, y: 0, width: 1200, height: 900)
        large.contentView!.addSubview(canvas)
        canvas.show(first.tree!.root, GraphOptions(look: GraphPreset.calm.look, labels: true), 0)
        let before = canvas.drawings, center = canvas.node(at: CGPoint(x: 300, y: 450))
        let started = Date()
        for step in 1...20 { canvas.setFrameSize(NSSize(width: 1200 + step * 10, height: 900)); canvas.layoutSubtreeIfNeeded(); pump(0.002) }
        if Date().timeIntervalSince(started) < 0.12 * 4 { check(canvas.drawings - before < 6, "\(canvas.drawings - before) drawings for 20 sizes") }
        check(center != nil && canvas.node(at: CGPoint(x: 350, y: 450)) === center || canvas.drawings > before, "clicks fit the stretched picture")
        let moving = canvas.drawings
        pump(0.4)
        check(canvas.drawings == moving + 1 || canvas.drawings == moving && moving > before, "a sharp drawing at the end")
        canvas.clear()
        large.contentView = nil

        let end = Date(timeIntervalSinceNow: length)
        var steps = 0, action = 0, asked = 0
        while Date() < end {
            steps += 1
            let session = sessions[number(0..<2)]
            action = number(0..<33)
            switch action {
            case 0, 1: session.scan([[base], [base + "/1", base + "/2"], [base + "/3"]][number(0..<3)])
            case 2: session.stop()
            case 3: session.discard()
            case 4: session.pause()
            case 5: session.rescan()
            case 6, 7, 8: session.selection = (0..<number(0..<4)).compactMap { _ in anyNode(session) }
            case 9 where number(0..<2) == 0: if let node = anyNode(session) { session.zoomTo(node) }
            case 10: session.zoomIn()
            case 11: session.zoomOut()
            case 12: session.selectParent()
            case 13: session.findDuplicates()
            case 14: session.search(SearchQuery(text: ["f1", "*.txt", "[", ""][number(0..<4)], mode: SearchQuery.Mode.allCases[number(0..<3)]))
            case 15: session.findPermissions()
            case 16: session.findUnused()
            case 17: if session.idle, let entry = session.earlierScans.randomElement(using: &random) { session.compare(entry) }
            case 18: session.pane = Pane.allCases[number(0..<Pane.allCases.count)]
            case 19: session.refresh(session.selection)
            case 20: UserDefaults.standard.set(number(0..<2) == 0, forKey: "logicalSize"); session.recompute()
            case 21, 22: asked += requests(session).count; queue.add(requests(session), .delete); if number(0..<2) == 0 { queue.add(requests(sessions[0]), .delete) }
            case 23: queue.add(requests(session), .delete, review: true)
            case 24: if queue.items.allSatisfy({ $0.path.hasPrefix(base + "/") }) { queue.startReview(.delete) }
            case 25: queue.stop()
            case 26: if let item = queue.items.randomElement(using: &random) { queue.remove([item.id]) }
            case 27: session.selectExtraCopies()
            case 28: for _ in 0..<30 { write(path(), number(0..<30_000)) }
            case 30: session.compared = Session.Compared.allCases[number(0..<3)]
            case 31: UserDefaults.standard.set(number(0..<2) == 0, forKey: "instantRescan")
            case 32: session.scan([base], everything: true)
            case 29 where number(0..<3) > 0: session.selection = [anyNode(session)].compactMap { $0 }; asked += requests(session).count; queue.add(requests(session), .delete)
            default: try? FileManager.default.removeItem(atPath: (path() as NSString).deletingLastPathComponent)
            }
            pump([0, 0, 0.002, 0.02, 0.1][number(0..<5)])
            check(queue.items.filter { $0.state == .running }.count <= 1, "one deletion at a time, step \(steps)")
            check(queue.total >= 0 && queue.finished >= 0, "progress of the queue \(queue.finished) of \(queue.total)")
            if session.phase == .scanning || session.phase == .ready { check(session.tree != nil || session.phase == .scanning, "a scan has contents") }
            for window in windows { window.contentView?.layoutSubtreeIfNeeded() }
            if number(0..<10) == 0 { windows[number(0..<2)].contentView.map { view in view.bitmapImageRepForCachingDisplay(in: view.bounds).map { view.cacheDisplay(in: view.bounds, to: $0) } } }
            if failures > 5 { break }
        }

        UserDefaults.standard.set(false, forKey: "instantRescan")
        // Everything comes to rest, and then the lists match the disk.
        for session in sessions where session.paused { session.pause() }
        wait("the queue") { !queue.running && queue.pending.isEmpty }
        for session in sessions {
            wait("the work of a window") { session.phase != .scanning && session.activity == nil }
            guard session.phase == .ready, let tree = session.tree else { continue }
            pump(0.1)
            wait("the last update") { session.activity == nil }
            for item in session.selection { check(item.isAlive, "the selection still exists") }
            check(session.zoom?.isAlive ?? true, "the zoomed folder still exists")
            check(tree.root.logical == tree.roots.reduce(0) { $0 + $1.logical }, "totals")
            session.rescan()
            wait("a new scan") { session.phase == .ready && session.activity == nil }
            guard let fresh = session.tree else { check(false, "a new scan has contents"); continue }
            check(fresh !== tree, "rescanning makes a new tree")
            fresh.root.visit { if $0.kind == .file { check(Cleanup.exists($0.path), "\($0.path) exists") } }
        }
        for window in windows { window.contentView = nil }
        for session in sessions { session.discard() }
        pump(2.5)
        print("\(steps) steps, \(asked) deletions, \(failures) failures")
        UserDefaults.standard.removePersistentDomain(forName: domain)
        exit(failures == 0 ? 0 : 1)
    }

    struct Random: RandomNumberGenerator {
        var state: UInt64
        init(_ seed: UInt64) { state = seed }
        mutating func next() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var value = state
            value = (value ^ (value >> 30)) &* 0xBF58476D1CE4E5B9
            value = (value ^ (value >> 27)) &* 0x94D049BB133111EB
            return value ^ (value >> 31)
        }
    }
}
