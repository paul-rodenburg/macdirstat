import AppKit
import SwiftUI

// Looks at the text that the sidebar really draws. The selected row has to be the only bold one, whatever the app is doing.
// The list of macOS once left the old row bold and the new row thin, so asking the views for their state isn't enough.
@MainActor final class SidebarChecks {
    static let start = "New Scan", leftovers = "App Leftovers", queue = "Deletion Queue"
    static let results = [Pane.files, .largest, .search], tools = [Pane.duplicates, .unused, .compare, .permissions, .changes]
    static var name = "", looks = 0

    let session: Session
    let window: Window
    // The window can pretend to be the active one, without appearing on the screen.
    final class Window: NSWindow {
        var active = false
        override var isKeyWindow: Bool { active }
        override var isMainWindow: Bool { active }
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { true }
        func setActive(_ value: Bool) {
            active = value
            for name in value ? [NSWindow.didBecomeKeyNotification, NSWindow.didBecomeMainNotification] : [NSWindow.didResignKeyNotification, NSWindow.didResignMainNotification] {
                NotificationCenter.default.post(name: name, object: self)
            }
        }
    }

    // Only the sidebar, or the whole window around it.
    init(whole: Bool = false, height: CGFloat = 760) {
        window = Window(contentRect: NSRect(x: 0, y: 0, width: whole ? 1200 : 320, height: height), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        if whole {
            let before = Self.sessions
            window.contentView = NSHostingView(rootView: WorkspaceView(request: nil).modifier(LanguageEnvironment()).environment(Updates.shared))
            window.contentView!.layoutSubtreeIfNeeded()
            var found: Session?
            AppChecks.wait("opening a window") { found = Self.sessions.first { new in !before.contains { $0 === new } }; return found != nil }
            session = found!
        } else {
            session = Session()
            Router.shared.add(session)
            window.contentView = NSHostingView(rootView: Sidebar(session: session).modifier(LanguageEnvironment()).environment(Updates.shared))
        }
        AppChecks.pump(0.2)
    }

    private static var sessions: [Session] { Mirror(reflecting: Router.shared).children.first { $0.label == "sessions" }!.value as! [Session] }

    func close() {
        window.contentView = nil
        session.discard()
        Router.shared.remove(session)
    }

    // MARK: Looking

    static func all<T: NSView>(_ type: T.Type, in view: NSView) -> [T] { (view as? T).map { [$0] } ?? view.subviews.flatMap { all(type, in: $0) } }
    private static func cell(_ view: NSView) -> NSView? { String(describing: Swift.type(of: view)).hasPrefix("CellHostingView") ? view : view.subviews.lazy.compactMap(cell).first }

    // The amount of drawn text, however light its color is.
    private static func ink(_ view: NSView, _ columns: Range<Int>) -> Double {
        let width = Int(view.bounds.width * 2), height = Int(view.bounds.height * 2)
        guard width > 0, height > 0, let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                                  colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return 0 }
        image.size = view.bounds.size
        view.cacheDisplay(in: view.bounds, to: image)
        var sum = 0, most = 0
        for y in 0..<height {
            let row = image.bitmapData! + y * image.bytesPerRow
            for x in columns.clamped(to: 0..<width) { sum += Int(row[x * 4 + 3]); most = max(most, Int(row[x * 4 + 3])) }
        }
        return most == 0 ? 0 : Double(sum) / Double(most)
    }

    private struct Sample { let thin: Double, bold: Double, width: Int }
    private static var samples = [String: Sample]()
    // How the same text looks outside a list.
    private static func sample(_ text: String, _ appearance: NSAppearance) -> Sample {
        let key = text + appearance.name.rawValue
        if let known = samples[key] { return known }
        func draw(_ weight: Font.Weight) -> (Double, Int) {
            let view = NSHostingView(rootView: Text(verbatim: text).font(.system(size: 13, weight: weight)).fixedSize())
            view.appearance = appearance
            view.frame = NSRect(origin: .zero, size: view.fittingSize)
            view.layoutSubtreeIfNeeded()
            return (ink(view, 0..<10_000), Int(view.bounds.width * 2))
        }
        let (thin, _) = draw(.regular), (bold, width) = draw(.semibold)
        AppChecks.check(bold > thin * 1.12, "\(text) looks different in bold")
        samples[key] = Sample(thin: thin, bold: bold, width: width)
        return samples[key]!
    }

    struct Row { let title: String, bold: Bool, selected: Bool, ratio: Double }

    // Everything in the list in its order, with nil for headers and recent scans.
    var titles: [String?] {
        var result: [String?] = [Self.start]
        if session.phase != .start { result += [nil] + Self.results.map(\.rawValue) + [nil] + Self.tools.map(\.rawValue) }
        result += [nil, Self.leftovers]
        if !DeletionQueue.shared.review.isEmpty { result.append(Self.queue) }
        return result
    }

    // The files and the file types are lists too, but the sidebar is always at the left, or at the right in Arabic.
    var list: NSOutlineView? {
        let lists = Self.all(NSOutlineView.self, in: window.contentView!).filter { $0.numberOfRows > 0 && String(describing: type(of: $0)).contains("OutlineListView") }
        return lists.first { $0.numberOfRows == titles.count || session.phase == .start && $0.numberOfRows >= titles.count }
    }

    static func rows(_ list: NSTableView, _ titles: [String?], from start: Int, mirrored: Bool = false) -> [Row] {
        all(NSTableRowView.self, in: list).compactMap { view in
            let index = list.row(for: view)
            guard titles.indices.contains(index), let title = titles[index], let cell = cell(view), view.frame.intersects(list.visibleRect) else { return nil }
            let sample = sample(title, cell.effectiveAppearance), width = Int(cell.bounds.width * 2)
            let measured = ink(cell, mirrored ? width - start - sample.width - 6..<width - start : start..<start + sample.width + 6)
            // 0 is regular and 1 is bold.
            let ratio = (measured - sample.thin) / (sample.bold - sample.thin)
            return Row(title: title, bold: ratio > 0.5, selected: view.isSelected, ratio: ratio)
        }
    }

    var expected: String {
        switch session.tool {
        case .queue: Self.queue
        case .leftovers: Self.leftovers
        case nil: session.phase == .start ? Self.start : session.pane.rawValue
        }
    }

    // Waits for the last change and looks. Without a wait the texts and the selection only have to agree with each other.
    func look(_ what: String, settled: Bool = true, visible: Bool = true, line: Int = #line) {
        if settled { AppChecks.pump(0.16) }
        window.contentView!.layoutSubtreeIfNeeded()
        guard let list else { return AppChecks.check(false, "\(Self.name), \(what): no sidebar", line: line) }
        let rows = Self.rows(list, titles, from: 58, mirrored: Localization.shared.state.rightToLeft)
        let bold = rows.filter(\.bold).map(\.title), selected = rows.filter(\.selected).map(\.title)
        Self.looks += 1
        let odd = rows.filter { !(-0.35...0.35).contains($0.ratio) && !(0.65...1.35).contains($0.ratio) }
        AppChecks.check(odd.isEmpty, "\(Self.name), \(what): can't measure \(odd)", line: line)
        AppChecks.check(bold == selected, "\(Self.name), \(what): bold \(bold), selected \(selected)", line: line)
        if settled { AppChecks.check(bold == (visible ? [expected] : []), "\(Self.name), \(what): bold \(bold), shown \(expected)", line: line) }
        if settled, list.numberOfRows >= titles.count { AppChecks.check(list.selectedRow >= 0 && titles[list.selectedRow] == expected, "\(Self.name), \(what): the list selects row \(list.selectedRow)", line: line) }
    }

    // MARK: Acting

    var shown: Bool { list.map { $0.visibleRect.width > 150 && $0.convert($0.visibleRect, to: nil).minX >= 0 } ?? false }

    // Selects a row like a click does, if the list allows it.
    func click(_ title: String) {
        guard let list, let index = titles.firstIndex(of: title), let item = list.item(atRow: index) else { return AppChecks.check(false, "\(Self.name): no row \(title)") }
        let wanted = IndexSet(integer: index)
        let allowed = list.delegate?.outlineView?(list, selectionIndexesForProposedSelection: wanted) ?? (list.delegate?.outlineView?(list, shouldSelectItem: item) == false ? list.selectedRowIndexes : wanted)
        list.selectRowIndexes(allowed, byExtendingSelection: false)
    }

    func scan(_ paths: [String]) {
        session.scan(paths)
        AppChecks.wait("\(Self.name): a scan") { session.phase == .ready && session.activity == nil }
    }

    func rest() { AppChecks.wait("\(Self.name): the work") { session.activity == nil && session.phase != .scanning } }

    // Keeps the main thread so busy that views and timers come late.
    static func busy(_ seconds: Double) { let end = Date(timeIntervalSinceNow: seconds); while Date() < end {} }

    // MARK: Cases

    static let cases: [(String, @MainActor (String) -> Void)] = [
        ("starting a scan", { files in
            for whole in [false, true] {
                let it = SidebarChecks(whole: whole)
                it.look("new window")
                for round in 1...3 {
                    it.session.scan([files])
                    for step in 0..<8 { it.look("scan \(round), step \(step)", settled: false); AppChecks.pump(0.02) }
                    it.look("scan \(round)")
                    it.rest()
                    it.look("after scan \(round)")
                    if round == 2 { it.session.close(); it.look("closed") }
                }
                it.close()
            }
        }),
        ("a busy main thread", { files in
            for delay in [0.02, 0.09, 0.11, 0.3] {
                let it = SidebarChecks()
                it.session.scan([files]); busy(delay); it.look("starting", settled: false); it.look("started")
                it.rest(); busy(delay); it.look("ready")
                for pane in Pane.allCases { it.session.pane = pane; busy(delay); AppChecks.pump(0.001); busy(delay); it.look(pane.rawValue) }
                it.session.close(); busy(delay); it.look("closed")
                it.close()
            }
        }),
        ("a long scan", { files in
            let it = SidebarChecks()
            for pane in Pane.allCases {
                it.session.scan([files]); it.session.pause(); it.look("paused after \(pane.rawValue)")
                it.session.pause(); it.rest(); it.session.pane = pane; it.look(pane.rawValue)
            }
            it.session.scan([files]); it.session.pause()
            it.look("paused")
            for pane in Pane.allCases where pane != .files { it.click(pane.rawValue); it.look("clicked on \(pane.rawValue), which has to wait") ; AppChecks.check(it.session.pane == .files, "\(pane) waits for the scan") }
            it.click(start); it.look("clicked on New Scan"); AppChecks.check(it.session.phase == .scanning, "the scan goes on")
            it.click(leftovers); it.look("leftovers"); AppChecks.check(it.session.tool == .leftovers, "leftovers open during a scan")
            it.click(Pane.files.rawValue); it.look("back"); AppChecks.check(it.session.tool == nil, "the files open during a scan")
            it.click(leftovers)
            it.session.pause(); it.rest()
            it.look("the scan ends behind the leftovers")
            it.session.rescan(); it.look("scanning again from there"); it.rest(); it.look("done")
            it.session.scan([files]); it.session.pause(); AppChecks.pump(0.05); it.session.stop(); it.session.pause(); it.rest(); it.look("stopped")
            it.session.scan([files]); it.session.discard(); it.look("cancelled")
            it.session.scan([files]); it.session.discard(); it.session.scan([files]); it.look("cancelled and started again"); it.rest(); it.look("done again")
            it.close()
        }),
        ("every view after every other view", { files in
            let it = SidebarChecks()
            it.scan([files])
            for from in Pane.allCases { for to in Pane.allCases where from != to {
                it.session.pane = from; AppChecks.pump(0.13); it.session.pane = to
                it.look("\(from.rawValue) to \(to.rawValue)")
            } }
            it.close()
        }),
        ("every click after every other click", { files in
            let it = SidebarChecks()
            it.scan([files])
            let rows = Pane.allCases.map(\.rawValue) + [leftovers]
            for from in rows { for to in rows where from != to {
                it.click(from); AppChecks.pump(0.02); it.click(to)
                it.look("\(from) to \(to) at once", settled: false)
                it.look("\(from) to \(to)")
                AppChecks.check(it.expected == to, "\(name): a click opens \(to), not \(it.expected)")
            } }
            it.click(start); it.look("New Scan"); AppChecks.check(it.session.phase == .start, "New Scan closes the scan")
            it.click(leftovers); it.look("leftovers before a scan"); it.click(start); it.look("New Scan again")
            it.click(leftovers); it.session.scan([files]); it.look("a scan from the leftovers"); it.rest(); it.look("done")
            it.close()
        }),
        ("quick changes", { files in
            let it = SidebarChecks()
            it.scan([files])
            for gap in [0, 0.004, 0.03, 0.07, 0.099, 0.101] {
                for (step, pane) in (Pane.allCases + Pane.allCases.reversed()).enumerated() {
                    if step % 3 == 0 { it.click(pane.rawValue) } else { it.session.pane = pane }
                    if gap > 0 { AppChecks.pump(gap) }
                    it.look("\(gap) s apart, step \(step)", settled: false)
                }
                it.session.tool = .leftovers; it.session.tool = nil; it.look("\(gap) s apart")
                it.session.close(); if gap > 0 { AppChecks.pump(gap) }; it.session.scan([files]); it.look("closed and started \(gap) s later"); it.rest()
            }
            it.close()
        }),
        ("work in a view", { files in
            let it = SidebarChecks(whole: true)
            it.scan([files])
            let work: [(String, () -> Void)] = [("duplicates", it.session.findDuplicates), ("search", { it.session.search(SearchQuery(text: "f1")) }), ("permissions", it.session.findPermissions), ("unused", it.session.findUnused),
                                                ("compare", { if let entry = it.session.earlierScans.first { it.session.compare(entry) } }), ("refresh", { it.session.refresh([it.session.tree!.root]) }), ("rescan", it.session.rescan)]
            for (what, begin) in work {
                it.session.pane = .changes; it.look("before \(what)")
                begin(); it.look("\(what) begins", settled: false); it.look(what)
                for other in [Pane.largest, .files] { it.session.pane = other; it.look("\(other.rawValue) during \(what)") }
                if it.session.activity != nil { it.click(start); it.look("clicked on New Scan during \(what)"); AppChecks.check(it.session.phase != .start, "the scan stays open during \(what)") }
                it.rest(); it.look("after \(what)")
                begin(); it.session.activity?.progress?.cancel(); it.look("\(what) cancelled"); it.rest(); it.look("after cancelling \(what)")
            }
            it.session.scan([files]); it.session.search(SearchQuery(text: "f2")); it.look("a search that waits for the scan"); it.rest()
            it.look("the search opens by itself"); AppChecks.check(it.session.pane == .search, "a waiting search opens")
            it.session.pane = .changes; it.look("live changes"); it.session.select(it.session.tree!.root.children[0]); it.look("an item from the live changes")
            it.close()
        }),
        ("reports", { files in
            let it = SidebarChecks()
            it.scan([files])
            let report = URL(fileURLWithPath: files + ".csv")
            do { try Reports.save(it.session.tree!, to: report) } catch { AppChecks.check(false, "saving a report: \(error)") }
            for pane in [Pane.files, .largest, .compare] {
                it.session.pane = pane; it.look(pane.rawValue)
                it.session.openReport(report); it.look("opening", settled: false); it.rest(); it.look("opened from \(pane.rawValue)")
            }
            it.session.openReport(URL(fileURLWithPath: files + "/none.csv")); it.rest(); it.look("a report that doesn't exist")
            it.close()
        }),
        ("the deletion queue", { files in
            let it = SidebarChecks(whole: true), queue = DeletionQueue.shared
            @MainActor func add(_ count: Int) {
                let paths = (0..<count).map { "\(files)/queue \($0)/file" }
                for path in paths { AppChecks.write(path, 10) }
                queue.add(paths.map { .init(path: $0, folder: false, size: 10, count: 1) }, .delete, review: true)
            }
            it.look("empty"); add(3); it.look("filled before a scan")
            it.click(SidebarChecks.queue); it.look("opened before a scan")
            it.session.scan([files]); it.look("a scan from the queue"); it.rest(); it.look("done")
            for pane in Pane.allCases { it.click(pane.rawValue); it.look(pane.rawValue); it.click(SidebarChecks.queue); it.look("queue after \(pane.rawValue)") }
            queue.remove([queue.review[0].id]); it.look("one less")
            queue.remove(Set(queue.review.map(\.id))); it.look("emptied while open"); AppChecks.check(it.session.tool == nil, "an empty queue closes")
            add(5); it.look("filled again"); it.session.tool = .queue; it.look("open again")
            queue.startReview(.delete); it.look("deleting", settled: false); AppChecks.wait("the deletions") { !queue.running && queue.pending.isEmpty }; it.rest()
            it.look("deleted"); AppChecks.check(!Cleanup.exists(files + "/queue 0/file"), "the test files are gone")
            it.session.pane = .largest; add(1); it.look("a new row below the selection"); queue.remove(Set(queue.review.map(\.id))); it.look("the row leaves again")
            it.close()
        }),
        ("a hidden sidebar", { files in
            let it = SidebarChecks(whole: true)
            @MainActor func show(_ value: Bool) {
                // Without a screen, the first try after a scan can bounce back.
                for _ in 0..<4 where it.shown != value {
                    let controller = all(NSSplitView.self, in: it.window.contentView!).lazy.compactMap { $0.delegate as? NSSplitViewController }.first
                    controller?.toggleSidebar(nil)
                    AppChecks.pump(0.45)
                }
                AppChecks.check(it.shown == value, "\(name): the sidebar is \(value ? "shown" : "hidden")")
            }
            @MainActor func hidden(_ what: String, _ change: () -> Void) { show(false); change(); show(true); it.look(what + " while hidden") }
            hidden("a scan") { it.scan([files]) }
            for pane in Pane.allCases { hidden(pane.rawValue) { it.session.pane = pane; AppChecks.pump(0.05) } }
            hidden("a new scan") { it.session.rescan(); it.rest() }
            hidden("leftovers") { it.session.tool = .leftovers }
            hidden("closing") { it.session.close() }
            it.close()
        }),
        ("a low window", { files in
            // Rows outside the window are made again when they come back.
            let it = SidebarChecks(height: 200)
            it.scan([files])
            @MainActor func scroll(_ title: String) { if let index = it.titles.firstIndex(of: title) { it.list?.scrollRowToVisible(index) }; AppChecks.pump(0.03) }
            for pane in Pane.allCases {
                scroll(start); it.session.pane = pane; AppChecks.pump(0.16)
                scroll(leftovers); scroll(pane.rawValue); it.look(pane.rawValue + " after scrolling")
            }
            for height in [760, 160, 500, 220] {
                it.window.setContentSize(NSSize(width: 320, height: height)); AppChecks.pump(0.03)
                scroll(it.expected); it.look("height \(height)")
                it.session.pane = height == 500 ? .files : .unused; AppChecks.pump(0.16); scroll(it.expected); it.look("another view at height \(height)")
            }
            it.close()
        }),
        ("languages, appearance and focus", { files in
            let it = SidebarChecks()
            it.scan([files])
            for (step, language) in ["ar", "nl", "ar", "en"].enumerated() {
                it.session.pane = Pane.allCases[step]; Localization.shared.choose(language); it.look("\(language) with \(it.expected)")
                it.session.pane = Pane.allCases[step + 4]; it.look("another view in \(language)")
                it.session.rescan(); it.look("a scan in \(language)"); it.rest(); it.look("done in \(language)")
            }
            Localization.shared.choose("")
            for (step, name) in [NSAppearance.Name.darkAqua, .aqua, .accessibilityHighContrastDarkAqua, .aqua].enumerated() {
                it.window.appearance = NSAppearance(named: name); it.look(name.rawValue)
                it.session.pane = Pane.allCases[step]; it.look("another view in \(name.rawValue)")
            }
            for active in [true, false, true] {
                it.window.setActive(active); if active, let list = it.list { it.window.makeFirstResponder(list) }
                it.look("active \(active)")
                for pane in [Pane.unused, .files] { it.click(pane.rawValue); it.look("\(pane.rawValue), active \(active)") }
                it.session.rescan(); it.look("a scan, active \(active)"); it.window.setActive(!active); it.rest(); it.look("done, active \(!active)")
            }
            it.close()
        }),
        ("two windows", { files in
            let one = SidebarChecks(), two = SidebarChecks()
            one.scan([files]); two.look("the other window scans"); one.look("ready")
            two.session.scan([files]); one.session.findDuplicates()
            for pane in Pane.allCases { one.session.pane = pane; two.look("scanning beside \(pane.rawValue)"); one.look(pane.rawValue) }
            two.rest(); two.session.pane = .compare; one.session.close(); two.look("the other window closes its scan"); one.look("closed")
            one.close(); two.close()
        }),
        ("the settings", { _ in
            let navigation = SettingsNavigation.shared
            let window = Window(contentRect: NSRect(x: 0, y: 0, width: 740, height: 620), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: SettingsView().modifier(LanguageEnvironment()).environment(Updates.shared))
            @MainActor func look(_ what: String, line: Int = #line) {
                AppChecks.pump(0.2); window.contentView!.layoutSubtreeIfNeeded(); looks += 1
                guard let list = all(NSTableView.self, in: window.contentView!).first(where: { $0.numberOfRows == SettingsTab.allCases.count }) else { return AppChecks.check(false, "\(name), \(what): no list", line: line) }
                let found = rows(list, SettingsTab.allCases.map(\.rawValue), from: 58), bold = found.filter(\.bold).map(\.title)
                AppChecks.check(found.count == SettingsTab.allCases.count && bold == [navigation.tab.rawValue], "\(name), \(what): bold \(bold), shown \(navigation.tab.rawValue) \(found.map(\.ratio))", line: line)
            }
            look("opened")
            // The notifications on the Background page only work in a real app.
            let tabs = SettingsTab.allCases.filter { $0 != .background }
            for from in tabs { for to in tabs where from != to { navigation.tab = from; AppChecks.pump(0.02); navigation.tab = to; look("\(from.rawValue) to \(to.rawValue)") } }
            for _ in 0..<5 { navigation.back(); look("back") }
            for _ in 0..<5 { navigation.forward(); look("forward") }
            for item in SettingsItem.all.filter({ $0.tab != .background }).prefix(20) { navigation.show(item); look(item.title) }
            window.contentView = nil
        }),
    ] + (1...3).map { seed in ("random actions \(seed)", { files in random(files, UInt64(seed)) }) }

    static func random(_ files: String, _ seed: UInt64) {
        var random = AppChecks.Random(seed)
        func number(_ range: Range<Int>) -> Int { Int.random(in: range, using: &random) }
        let it = SidebarChecks(whole: seed % 2 == 0), end = Date(timeIntervalSinceNow: 12), before = AppChecks.failures
        var last = [String]()
        while Date() < end, AppChecks.failures < before + 6 {
            let action = number(0..<14), pane = Pane.allCases[number(0..<8)]
            last = last.suffix(5) + ["\(action) \(pane.rawValue)"]
            switch action {
            case 0: it.session.scan([[files], [files + "/1"]][number(0..<2)])
            case 1: it.session.discard()
            case 2: it.session.stop()
            case 3: it.session.pause()
            case 4, 5, 6: if it.session.phase == .ready { it.session.pane = pane }
            case 7, 8: if it.session.phase != .start { it.click(pane.rawValue) }
            case 9: it.click(leftovers)
            case 10: it.click(start)
            case 11: it.session.findDuplicates()
            case 12: it.session.search(SearchQuery(text: "f1"))
            default: busy(Double(number(0..<150)) / 1000)
            }
            AppChecks.pump([0, 0.001, 0.02, 0.09, 0.12][number(0..<5)])
            it.look("after \(last)", settled: number(0..<4) == 0)
        }
        if it.session.paused { it.session.pause() }
        it.close()
    }

    // Runs one of several parts, so they can run at the same time.
    static func run(_ work: String, part: Int, of parts: Int) {
        let only = ProcessInfo.processInfo.environment["ONLY"]
        for (index, item) in cases.enumerated() where index % parts == part && (only == nil || item.0.contains(only!)) {
            name = item.0
            let files = work + "/case \(index)"
            for number in 0..<600 { AppChecks.write("\(files)/\(number % 6)/\(number % 25)/f\(number).txt", number % 40 * 100) }
            let begin = Date(), before = AppChecks.failures
            item.1(files)
            print("\(AppChecks.failures == before ? "ok" : "FAILED") \(name), \(String(format: "%.1f", Date().timeIntervalSince(begin))) s")
        }
        print("\(looks) looks at the sidebar, \(AppChecks.failures) failures")
    }
}
