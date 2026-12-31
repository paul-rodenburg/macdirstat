import AppKit
import SwiftUI

// Looks at the text that the sidebar really draws. The selected row has to be the only bold one, whatever the app is doing.
// The list of macOS once left the old row bold and the new row thin, so asking the views for their state isn't enough.
@MainActor final class SidebarChecks {
    static let start = "New Scan", leftovers = "App Leftovers", queue = "Deletion Queue", history = "History"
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

    static func all<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        // Compiled with the thread sanitizer, a generic function that calls itself here can end up looking for another type.
        func find(_ kind: AnyClass, _ view: NSView) -> [NSView] { view.isKind(of: kind) ? [view] : view.subviews.flatMap { find(kind, $0) } }
        return find(type, view).map { $0 as! T }
    }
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
        if session.phase != .start || !DeletionQueue.shared.history.isEmpty {
            result.append(nil)
            if session.phase != .start { result += Self.results.map(\.rawValue) }
            result.append(Self.history)
        }
        if session.phase != .start {
            let saved = SavedSearches.shared.items.map(\.name)
            if !saved.isEmpty { result += [nil] + saved }
            result += [nil] + Self.tools.map(\.rawValue)
        }
        result.append(nil)
        result += CleanupKind.allCases.map(\.title)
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
        case .history: Self.history
        case .queue: Self.queue
        case let tool?: CleanupKind(rawValue: tool.rawValue)!.title
        case nil: session.phase == .start ? Self.start : SavedSearches.shared.items.first { $0.id == session.savedSearch }?.name ?? session.pane.rawValue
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
        ("saved searches and tools", { files in savedSearches(files) }),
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
                                                ("compare", { if let entry = it.session.earlierScans.first { it.session.compare(entry) } }), ("refresh", { it.session.refresh([it.session.tree!.root]) }), ("rescan", { it.session.rescan() })]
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
        ("the deletion queue and history", { files in
            let it = SidebarChecks(whole: true), queue = DeletionQueue.shared
            let before = queue.history.count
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
            it.click(history); it.look("history before deleting")
            AppChecks.check(it.session.tool == .history && queue.history.count == before, "removed requests are not deletions")
            add(5); it.look("filled again"); it.session.tool = .queue; it.look("open again")
            queue.startReview(.delete); it.look("deleting", settled: false); AppChecks.wait("the deletions") { !queue.running && queue.pending.isEmpty }; it.rest()
            it.look("deleted"); AppChecks.check(!Cleanup.exists(files + "/queue 0/file"), "the test files are gone")
            it.click(history); it.look("history after deleting")
            AppChecks.check(queue.history.dropFirst(before).map(\.item.path) == (0..<5).map { "\(files)/queue \($0)/file" }, "each completed file appears once")
            it.session.pane = .largest; add(1); it.look("a new row below the selection"); queue.remove(Set(queue.review.map(\.id))); it.look("the row leaves again")
            it.session.close(); it.look("history survives closing a scan")
            it.click(history); it.look("history from new scan")
            AppChecks.check(it.session.tool == .history && queue.history.count == before + 5, "history is available between scans")
            it.close()
        }),
        ("the history of deletions", deletionHistory),
        ("the command palette", commandPalette),
        ("Finder tags and similar photos", tagsAndPhotos),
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
        ("tools that start by themselves", { files in toolStarts(files) }),
        ("no doubles in the queue", { files in doubles(files) }),
        ("the progress bar", { files in progress(files) }),
        ("dropping folders", { files in drops(files) }),
        ("opening a recent scan again", { files in reopening(files) }),
        ("sliders above results", { files in sliders(files) }),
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

    // Names in the messages about items that are gone.
    static var told = [String]()

    @MainActor private final class Drag: NSObject, NSDraggingInfo {
        let draggingPasteboard = NSPasteboard(name: .init("MacDirStat drop checks")), draggingDestinationWindow: NSWindow?, draggingSource: Any?
        init(_ window: NSWindow, _ items: [NSPasteboardWriting], from source: Any? = nil) {
            (draggingDestinationWindow, draggingSource) = (window, source)
            draggingPasteboard.clearContents(); draggingPasteboard.writeObjects(items)
        }
        let draggingSourceOperationMask: NSDragOperation = [.copy, .move, .generic, .link], draggingLocation = NSPoint(x: 600, y: 300), draggedImageLocation = NSPoint.zero
        let draggedImage: NSImage? = nil, draggingSequenceNumber = 1, springLoadingHighlight = NSSpringLoadingHighlight.none
        var draggingFormation = NSDraggingFormation.default, animatesToDestination = false, numberOfValidItemsForDrop = 1
        func slideDraggedImage(to point: NSPoint) {}
        func resetSpringLoading() {}
        func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any], using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    }

    // The bar ends full and doesn't go back while it hides.
    private static func progress(_ files: String) {
        let it = SidebarChecks(whole: true); defer { it.close(); KeptScans.shared.clear() }
        let defaults = UserDefaults.standard, previous = defaults.bool(forKey: "instantRescan")
        defer { defaults.set(previous, forKey: "instantRescan") }
        for folder in 0..<30 { for file in 0..<100 { AppChecks.write("\(files)/many/\(folder)/\(file)", 10) } }
        for round in 1...3 {
            defaults.set(round != 1, forKey: "instantRescan")
            var values = [Double]()
            it.session.scan([files + "/many"], everything: true)
            AppChecks.check(it.session.scanFraction == 0, "scan \(round) starts fresh")
            // Observe the last value while the bar is still on screen, before the phase changes to ready.
            withObservationTracking {
                _ = it.session.phase
            } onChange: {
                MainActor.assumeIsolated {
                    AppChecks.check(it.session.scanFraction == 1, "scan \(round) is full before the bar disappears")
                }
            }
            while it.session.phase == .scanning { values.append(it.session.scanFraction); AppChecks.pump(0.005) }
            for _ in 0..<20 { values.append(it.session.scanFraction); AppChecks.pump(0.01) }
            AppChecks.check(values.suffix(20).allSatisfy { $0 == 1 }, "scan \(round) ends full: \(values.suffix(22))")
            it.session.close()
        }
        it.session.scan([files + "/many"], everything: true); AppChecks.pump(0.05)
        it.session.pause(); AppChecks.pump(0.2); let last = it.session.scanFraction
        if it.session.phase == .scanning { it.session.discard(); AppChecks.check(it.session.scanFraction == last, "a cancelled scan keeps its bar: \(last), \(it.session.scanFraction)") }
    }

    private static func drops(_ files: String) {
        let it = SidebarChecks(whole: true), frame = it.window.contentView!.superview!
        defer { it.close(); KeptScans.shared.clear() }
        for name in ["one/a", "two/b"] { AppChecks.write("\(files)/\(name)", 5000) }
        @MainActor func area() -> DropView? {
            let found = all(DropView.self, in: frame)
            AppChecks.check(found.count == 1 && found[0].registeredDraggedTypes.contains(.fileURL), "one view takes files: \(found.count)")
            return found.first
        }
        // The whole window takes a drop, and nothing else in it that takes files is in front.
        @MainActor func drop(_ items: [NSPasteboardWriting], _ what: String, accepted: Bool = true, leaves: Bool = false, from source: Any? = nil) {
            guard let view = area() else { return }
            AppChecks.check(view.convert(view.bounds, to: nil).insetBy(dx: -1, dy: -1).contains(it.window.contentLayoutRect), "\(what): the area covers the window")
            AppChecks.check(view.hitTest(NSPoint(x: 600, y: 300)) == nil, "\(what): clicks go to the views below")
            var lit = [Bool]()
            let targeted = view.targeted
            view.targeted = { lit.append($0); targeted($0) }
            let drag = Drag(it.window, items, from: source)
            AppChecks.check((view.draggingEntered(drag) == .copy) == accepted, "\(what): accepted")
            AppChecks.check(lit == [accepted], "\(what): border \(lit)")
            if leaves { view.draggingExited(drag) } else { AppChecks.check(view.performDragOperation(drag) == accepted, "\(what): dropped") }
            view.draggingEnded(drag)
            AppChecks.check(lit.last == false, "\(what): the border goes away")
            AppChecks.pump(0.1); it.rest()
        }
        func url(_ name: String) -> NSURL { URL(fileURLWithPath: files + name) as NSURL }
        var paths: [String]? { it.session.tree?.roots.map(\.name) }
        drop([url("/one")], "leaving the window", leaves: true); AppChecks.check(it.session.isBlank, "nothing is scanned after leaving")
        drop(["text" as NSString], "text", accepted: false); drop([url("/one")], "an item of this app", accepted: false, from: it.window)
        AppChecks.check(it.session.isBlank, "nothing to scan")
        drop([url("/one")], "a folder"); AppChecks.check(paths == [files + "/one"], "the folder is scanned: \(paths ?? [])")
        drop([url("/two")], "a folder on a scan"); AppChecks.check(paths == [files + "/two"], "it takes the place of the scan: \(paths ?? [])")
        it.session.tool = .goal; AppChecks.pump(0.1)
        drop([url("/one"), url("/two")], "two folders on a tool")
        AppChecks.check(paths == [files + "/one", files + "/two"] && it.session.tool == nil, "both are scanned and shown: \(paths ?? [])")
        it.session.close()
        // The message itself needs a window on the screen, so only its text counts here.
        if let view = area() { _ = view.performDragOperation(Drag(it.window, [url("/one/a")])) }
        // Without a screen it can disappear again right away.
        var message: String?
        for _ in 0..<200 where message == nil { RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.002)); message = it.session.error }
        AppChecks.check(it.session.isBlank && message != nil, "a file gives a message"); it.session.error = nil
    }

    private static func reopening(_ files: String) {
        let kept = KeptScans.shared, it = SidebarChecks(whole: true), hours = 3600.0
        kept.clear(); defer { it.close(); kept.clear(); DeletionQueue.shared.remove(Set(DeletionQueue.shared.review.map(\.id))) }
        for name in ["one/a", "one/b", "one/sub/c", "one/sub/d", "two/x"] { AppChecks.write("\(files)/\(name)", 5000) }
        let one = [files + "/one"], two = [files + "/two"]
        it.scan(one)
        let tree = it.session.tree!, date = tree.scanned
        it.session.findDuplicates(); it.rest(); AppChecks.pump(0.1); it.rest()
        let groups = it.session.duplicates?.count
        AppChecks.write(files + "/one/new", 5000)
        it.click("New Scan"); AppChecks.pump(0.2); AppChecks.check(it.session.isBlank && kept.scans.count == 1, "New Scan keeps the scan")
        it.session.reopen(one)
        AppChecks.check(it.session.phase == .ready && it.session.activity == nil && it.session.tree === tree && it.session.tree!.scanned == date, "it opens at once, without scanning")
        AppChecks.check(it.session.reopened && kept.scans.isEmpty && it.session.duplicates?.count == groups && groups != nil, "with what was found in it")
        it.look("opened again")
        it.session.rescan(); it.rest(); AppChecks.pump(0.1); it.rest()
        AppChecks.check(it.session.tree!.find(files + "/one/new") != nil && !it.session.reopened, "Refresh still reads the changes")

        // A folder in a tab or window of its own.
        do {
            let router = Router.shared, previous = router.openWindow, tree = it.session.tree!, sub = tree.find(files + "/one/sub")!
            var asked = [ScanRequest]()
            router.openWindow = { asked.append($0) }
            defer { router.openWindow = previous }
            it.session.selection = []; AppChecks.check(it.session.openable == nil, "nothing to open")
            it.session.selection = [tree.root]; AppChecks.check(it.session.openable == nil, "the whole scan is already open")
            it.session.selection = [tree.find(files + "/one/b")!]; AppChecks.check(it.session.openable == nil, "a file has no tab")
            it.session.selection = [sub]; AppChecks.check(it.session.openable === sub, "a folder can open")
            let menu = NSMenu(); ItemMenu.fill(menu, it.session)
            let names = menu.items.filter(\.isEnabled).map(\.title)
            AppChecks.check(["Open in New Tab", "Open in New Window", "Scan Again"].allSatisfy { names.contains(Localization.text($0)) }, "the menu of a folder: \(names)")
            AppChecks.write(files + "/one/sub/later", 5000)
            for tab in [true, false] {
                asked = []; it.session.openSeparately(sub, tab: tab)
                guard asked.count == 1, let scan = router.take(asked[0]) else { AppChecks.check(false, "a folder opens"); continue }
                AppChecks.check(router.take(asked[0]) == nil, "a scan opens once")
                let other = Session()
                other.show(scan)
                AppChecks.check(other.phase == .ready && other.activity == nil && other.tree!.roots.map(\.name) == [files + "/one/sub"] && other.tree!.scanned == tree.scanned && other.reopened, "it opens without a scan")
                AppChecks.check(other.tree!.find(files + "/one/sub/c") != nil && other.tree!.find(files + "/one/sub/later") == nil && other.tree!.root.physical == sub.physical, "with what the scan knew")
                AppChecks.check(it.session.tree === tree && sub.isAlive && it.session.selection.first === sub, "the scan itself stays")
                if tab {
                    AppChecks.pump(1); other.rescan()
                    AppChecks.wait("a rescan of the folder") { other.phase == .ready && other.activity == nil }
                    AppChecks.check(other.tree!.find(files + "/one/sub/later") != nil, "Scan Again finds what is new")
                    AppChecks.check(tree.find(files + "/one/sub/later") == nil, "only in its own tab")
                }
                other.close(keep: false)
            }
            try? FileManager.default.removeItem(atPath: files + "/one/sub/later")
        }

        // A folder that is read again works like a new scan, and the rest stays.
        do {
            let tree = it.session.tree!, sub = tree.find(files + "/one/sub")!, other = tree.find(files + "/one/b")!, c = tree.find(files + "/one/sub/c")!
            for index in 0..<40 { AppChecks.write("\(files)/one/sub/more\(index)/x", 5000) }
            for ending in ["cancel", "stop", "finish"] {
                let count = sub.items
                it.session.pane = .largest; it.session.selection = [c]
                it.session.refresh([sub])
                AppChecks.check(it.session.phase == .scanning && it.session.pane == .files && it.session.rescanned.first === sub && it.session.scanFraction == 0, "\(ending): the scan bar shows")
                it.session.pause(); it.look("\(ending): paused")
                AppChecks.check(it.session.tree === tree && other.isAlive, "\(ending): the rest stays")
                switch ending {
                case "cancel": it.session.discard()
                case "stop": it.session.stop()
                default: it.session.pause()
                }
                it.rest(); it.look("\(ending): done")
                AppChecks.check(it.session.phase == .ready && it.session.rescanned.isEmpty && tree.find(files + "/one/sub") === sub && it.session.selection.first === sub, "\(ending): the folder stays selected")
                if ending == "cancel" { AppChecks.check(sub.items == count && c.isAlive && !tree.incomplete, "cancel goes back: \(sub.items), \(count)") }
                if ending == "stop" { AppChecks.check(tree.incomplete, "a stopped scan is incomplete"); tree.incomplete = false }
                if ending == "finish" { AppChecks.check(tree.find(files + "/one/sub/more39/x") != nil && tree.find(files + "/one/sub/c") != nil && it.session.scanFraction == 1 && !tree.incomplete, "it finds everything") }
            }
            for index in 0..<40 { try? FileManager.default.removeItem(atPath: "\(files)/one/sub/more\(index)") }
            it.session.refresh([sub]); it.rest()
            AppChecks.check(sub.items == 2, "and what is gone leaves: \(sub.items)")
            AppChecks.write(files + "/one/brief/x", 5000); it.session.rescan(everything: true); it.rest()
            let brief = it.session.tree!.find(files + "/one/brief")!
            try? FileManager.default.removeItem(atPath: files + "/one/brief")
            it.session.refresh([brief]); it.rest()
            AppChecks.check(it.session.tree!.find(files + "/one/brief") == nil && it.session.tree!.find(files + "/one/b") != nil, "a folder that is gone leaves the scan")
        }

        // Six hours.
        AppChecks.check(KeptScans.isFresh(date, now: date + 6 * hours - 1) && !KeptScans.isFresh(date, now: date + 6 * hours) && !KeptScans.isFresh(date, now: date - 1), "six hours is too old")
        it.session.tree!.scanned = Date() - 6 * hours; it.session.close(); it.session.reopen(one); it.rest()
        AppChecks.check(!it.session.reopened && Date().timeIntervalSince(it.session.tree!.scanned) < 60 && kept.scans.isEmpty, "an old scan is made again")
        it.session.tree!.scanned = Date() - 5.9 * hours; it.session.close(); it.session.reopen(one)
        AppChecks.check(it.session.reopened, "a scan of almost six hours opens")

        // Another scan in between, other settings, and a folder that is gone.
        it.scan(two); AppChecks.check(kept.scans.map(\.paths) == [one], "another scan keeps this one")
        it.session.reopen(one); AppChecks.check(it.session.reopened && kept.scans.map(\.paths) == [two], "they change places")
        it.session.close(); AppChecks.check(kept.scans.map(\.paths) == [one, two], "both are kept")
        let hidden = UserDefaults.standard.object(forKey: "excluded")
        UserDefaults.standard.set("*.nothing", forKey: "excluded"); it.session.reopen(two); it.rest()
        AppChecks.check(!it.session.reopened && it.session.phase == .ready, "other scan settings need a new scan")
        UserDefaults.standard.set(hidden, forKey: "excluded"); it.session.close()

        // Items that went away while the scan was closed, by this app and by Finder.
        let path = files + "/one/a"
        try? FileManager.default.removeItem(atPath: path); Router.shared.deleted([path], changed: [])
        it.session.reopen(one); it.rest(); AppChecks.pump(0.1); it.rest()
        AppChecks.check(it.session.reopened && it.session.tree!.find(path) == nil && it.session.tree!.find(files + "/one/b") != nil, "a deletion in between leaves the scan")
        told = []
        try? FileManager.default.removeItem(atPath: files + "/one/sub")
        it.session.selection = [it.session.tree!.find(files + "/one/sub/c")!]; it.session.trash(); AppChecks.pump(0.1); it.rest()
        AppChecks.check(told == ["c"] && it.session.tree!.find(files + "/one/sub") == nil, "a folder deleted in Finder leaves the scan: \(told)")
        for (name, act) in [("delete", { it.session.delete() }), ("trash", { it.session.trash() }), ("queue", { it.session.addToQueue() }), ("move", { it.session.move() }), ("open", { it.session.open() }), ("reveal", { it.session.reveal() }),
                            ("preview", { it.session.preview() }), ("quarantine", { it.session.removeQuarantine() }), ("dates", { it.session.setDates(modified: Date(), created: nil) }), ("terminal", { it.session.openTerminal() })] as [(String, () -> Void)] {
            let file = files + "/one/" + name
            AppChecks.write(file, 5000); it.session.rescan(everything: true); it.rest(); AppChecks.pump(0.05); it.rest(); told = []
            guard let node = it.session.tree!.find(file) else { AppChecks.check(false, "\(name): not in the scan"); continue }
            it.session.selection = [node]; try? FileManager.default.removeItem(atPath: file)
            act(); AppChecks.pump(0.1); it.rest()
            AppChecks.check(told == [name] && it.session.tree!.find(file) == nil && it.session.selection.isEmpty, "\(name) of a file that is gone: \(told)")
            AppChecks.check(DeletionQueue.shared.review.isEmpty && !DeletionQueue.shared.running, "\(name): nothing is deleted")
        }
        // The Scan button on the New Scan page, with folders that can't be read, as without Full Disk Access.
        let closed = files + "/one/closed"
        AppChecks.write(closed + "/x", 5000); chmod(closed, 0); defer { chmod(closed, 0o755) }
        let disk = Location.volumes()[0].path
        it.session.scan(one, everything: true); it.rest(); AppChecks.pump(0.1); it.rest()
        let partly = it.session.tree!; AppChecks.check(partly.unreadable > 0, "a folder can't be read")

        it.session.close(); it.session.reopen(one); AppChecks.check(it.session.tree === partly && it.session.reopened, "a scan with unreadable folders opens again")
        it.session.close(); kept.clear()
        // The first disk is chosen on that page. A small made-up scan stands in for it.
        let standIn = Scanner(one, options: .current()).run()
        kept.add(.init(paths: [disk], tree: standIn, options: .current(), measure: [], started: Date(), duration: 1, isCloudFolder: false, earlier: [], duplicates: nil, folders: nil, unused: nil, used: [:], findings: nil))
        AppChecks.pump(0.3)
        let enter = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: it.window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!
        AppChecks.check(it.window.performKeyEquivalent(with: enter), "Return presses Scan"); AppChecks.pump(0.1)
        AppChecks.check(it.session.reopened && it.session.tree === standIn, "the Scan button opens the kept scan of a disk")
        if it.session.phase == .scanning { it.session.discard() }
        // Too many items leave the memory.
        it.session.close(); kept.clear(); AppChecks.check(kept.scans.isEmpty, "nothing is kept after clearing")
    }

    private static func doubles(_ files: String) {
        let queue = DeletionQueue.shared, it = SidebarChecks(whole: true), search = CleanupSearch.shared(.leftovers), finder = CleanupSearch.finder
        defer { CleanupSearch.finder = finder; it.close() }
        func request(_ path: String) -> DeletionQueue.Request { .init(path: path, folder: false, size: 1, count: 1) }
        func add(_ paths: String...) { queue.add(paths.map(request), .delete, review: true) }
        func names() -> [String] { queue.review.map(\.name).sorted() }
        for name in ["app/one", "app/two", "app/three", "other/one", "gone/x"] { AppChecks.write("\(files)/\(name)", 10_000) }
        // The same file through a link, with another disk path and in other capitals.
        let real = Cleanup.place(files + "/app/one")
        try? FileManager.default.createSymbolicLink(atPath: files + "/link", withDestinationPath: files + "/app")
        add(files + "/app/one", files + "/app/one", files + "/link/one", "/System/Volumes/Data" + real)
        add(files + "/link/one"); add(real)
        AppChecks.check(names() == ["one"], "one file is in the queue once: \(names())")
        add(files + "/other/one"); AppChecks.check(names() == ["one", "one"], "files with the same name are different")
        add(files + "/app/two", files + "/app"); AppChecks.check(names() == ["app", "one"], "a folder replaces what is inside it: \(names())")
        add(files + "/link/two"); AppChecks.check(names() == ["app", "one"], "nothing inside a queued folder is added")
        add(files + "/link"); AppChecks.check(names() == ["app", "link", "one"], "a link is not the folder that it leads to")
        queue.remove(Set(queue.review.map(\.id)))

        // The same file from a tool and from a scan.
        func item(_ name: String, _ paths: [String]) -> CleanupItem { CleanupItem(id: name, title: name, files: paths.map { .init(path: files + "/" + $0, folder: false, size: 10_000, count: 0, modified: 1) }) }
        let list = [item("App", ["app/one", "app/two"]), item("Other", ["other/one"]), item("Gone", ["gone/x"])]
        CleanupSearch.finder = { _, _ in list }
        search.run(); AppChecks.wait("a list") { !search.searching }
        it.scan([files])
        func node(_ name: String) -> Node { it.session.tree!.find(files + "/" + name)! }
        search.addToQueue(search.items!.filter { $0.title == "App" })
        it.session.selection = [node("app/one")]; it.session.addToQueue()
        AppChecks.check(names() == ["one", "two"], "a scan and a tool add a file once: \(names())")
        AppChecks.check(CleanupSearch.isQueued(search.items![0]) && !CleanupSearch.isQueued(search.items![1]), "the tool knows what is in the queue")

        // Deleted elsewhere: the person hears about it and it leaves every list.
        told = []
        try? FileManager.default.removeItem(atPath: files + "/gone/x"); try? FileManager.default.removeItem(atPath: files + "/app/two")
        search.chosen = ["Gone"]; search.addToQueue(search.selected)
        AppChecks.check(told == ["Gone"] && search.items!.map(\.title) == ["App", "Other"] && search.chosen.isEmpty, "a tool removes what is gone: \(told)")
        AppChecks.check(search.items![0].files.count == 1, "an item keeps its other files")
        it.rest(); told = []
        try? FileManager.default.removeItem(atPath: files + "/app/three")
        it.session.selection = [node("app/three"), node("other/one")]; it.session.addToQueue()
        AppChecks.check(told == ["three"] && names() == ["one", "one", "two"], "a scan skips what is gone: \(told) \(names())")
        AppChecks.pump(0.2); it.rest(); AppChecks.check(it.session.tree!.find(files + "/app/three") == nil, "it left the scan")
        told = []
        let gone = Missing.check(queue.review.map { ($0.path, $0.name) })
        AppChecks.check(told == ["two"] && gone.count == 1 && names() == ["one", "one"], "the queue drops what is gone")
        queue.remove(Set(queue.review.map(\.id)))

        // Deleting for good also works from a tool, and only for the chosen items.
        search.chosen = ["App", "Other"]
        search.delete(search.items!.filter { $0.title == "Other" }, .delete)
        AppChecks.wait("deleting from a tool") { !queue.running && queue.pending.isEmpty && !search.working }; AppChecks.pump(0.2); search.update()
        AppChecks.check(!Cleanup.exists(files + "/other/one") && Cleanup.exists(files + "/app/one") && search.items!.map(\.title) == ["App"] && search.chosen == ["App"], "only that item was deleted")
        AppChecks.check(queue.batches.isEmpty, "it didn't go to the Trash"); it.rest()
    }

    nonisolated static func madeUp(_ kind: CleanupKind) -> [CleanupItem] {
        let year = Int64(Date().timeIntervalSince1970) - 370 * 86_400
        return (0..<40).map { index in
            var item = CleanupItem(id: "/nowhere/\(kind.rawValue)/\(index)", title: "Item \(index)", action: .command([]), section: index % kind.sections.count, bytes: Int64(index) * 100_000_000, used: index % 4 == 0 ? 0 : year + Int64(index) * 8 * 86_400)
            item.isOld = kind == .installers && index % 2 == 1
            // Downloads have two dates that are far apart, from now to three years ago.
            if kind == .installers {
                let now = Int64(Date().timeIntervalSince1970)
                (item.used, item.added) = (now - Int64(index) * 27 * 86_400, now - Int64((index * 7) % 40) * 27 * 86_400)
            }
            return item
        }
    }

    private static func toolStarts(_ files: String) {
        let it = SidebarChecks(whole: true)
        func search(_ kind: CleanupKind) -> CleanupSearch { CleanupSearch.shared(kind) }
        for kind in CleanupKind.allCases {
            it.click(kind.title); it.look(kind.title); AppChecks.wait(kind.title) { !search(kind).searching }
            AppChecks.check((search(kind).items != nil) == !kind.hasOptions, "\(kind.title) \(kind.hasOptions ? "waits for its options" : "starts by itself")")
        }
        search(.leftovers).chosen = ["/nowhere/leftovers/3"]
        it.click(start); it.click(leftovers); AppChecks.pump(0.2)
        AppChecks.check(search(.leftovers).chosen.count == 1, "opening a tool again keeps its list")
        search(.uninstaller).run(); search(.uninstaller).progress?.cancel(); AppChecks.wait("stopping") { !search(.uninstaller).searching }

        let fresh = SidebarChecks(whole: true); fresh.scan([files])
        // A hidden tool must not make the scan wider than its place between the side panels.
        @MainActor func place() -> NSRect {
            guard let view = fresh.session.window?.contentView else { return .zero }
            return all(NSScrollView.self, in: view).filter { $0.documentView is NSOutlineView && $0.frame.width > 330 }.map { $0.convert($0.bounds, to: nil) }.max { $0.width < $1.width } ?? .zero
        }
        fresh.click(Pane.largest.rawValue); AppChecks.pump(0.5); let before = place()
        fresh.click(leftovers); AppChecks.pump(0.5); fresh.click(Pane.largest.rawValue); AppChecks.pump(0.8)
        AppChecks.check(before.width > 0 && place() == before, "a list keeps its place after a tool: \(before) \(place())")
        fresh.close()

        let old = UserDefaults.standard.integer(forKey: "downloadMonths")
        search(.installers).run(); AppChecks.wait("old downloads") { search(.installers).items != nil }
        let counts = Steps.months.map { months in UserDefaults.standard.set(months, forKey: "downloadMonths"); return search(.installers).items!.count }
        AppChecks.check(counts == counts.sorted(by: >) && Set(counts).count == counts.count, "the slider chooses from the old downloads: \(counts)")
        everyOption()
        UserDefaults.standard.set(1, forKey: "downloadMonths")
        // Nothing on a page may be wider than the smallest window, because that would push the page aside.
        search(.goal).run(); AppChecks.wait("a goal") { search(.goal).items != nil }
        for language in ["en", "de", "hu", "ar"] {
            Localization.shared.choose(language)
            for kind in CleanupKind.allCases {
                for filter in [CleanupFilter(), CleanupFilter(large: true, unused: true)] {
                    var widest = CGFloat(0)
                    let view = NSHostingView(rootView: CleanupView(kind: kind, filter: filter).modifier(LanguageEnvironment()).frame(minWidth: 420, maxWidth: 420).frame(height: 600))
                    view.frame = NSRect(x: 0, y: 0, width: 420, height: 600)
                    view.layoutSubtreeIfNeeded(); AppChecks.pump(0.05)
                    // System controls are real views, and stand where the page puts them.
                    for control in all(NSControl.self, in: view) { let frame = control.convert(control.bounds, to: view); widest = max(widest, frame.maxX, 420 - frame.minX) }
                    AppChecks.check(widest <= 421, "\(kind.title) fits in a narrow window in \(language): \(widest)")
                }
            }
        }
        Localization.shared.choose("")

        UserDefaults.standard.set(true, forKey: "downloadsByAdded")
        AppChecks.check(search(.installers).items!.allSatisfy(\.byAdded) && search(.installers).items!.filter(\.isOld).allSatisfy { $0.note == String(localized: "Added a long time ago") }, "the list can use the date of adding")
        UserDefaults.standard.removeObject(forKey: "downloadsByAdded")
        search(.installers).chosen = ["/nowhere/installers/1", "/nowhere/installers/2"]; UserDefaults.standard.set(1, forKey: "downloadMonths")
        AppChecks.check(search(.installers).selected.map(\.title) == ["Item 2"], "a hidden download is never deleted")
        UserDefaults.standard.set(old, forKey: "downloadMonths")

        it.scan([files])
        it.click(Pane.permissions.rawValue); it.look("permissions"); it.rest(); AppChecks.check(it.session.findings != nil, "permissions are checked right away")
        it.click(Pane.changes.rawValue); it.look("live changes"); AppChecks.check(it.session.watcher.running, "watching starts right away")
        it.session.watcher.stop(); AppChecks.pump(0.3); AppChecks.check(!it.session.watcher.running, "watching stays stopped")
        // Buttons that can't do anything in a view don't belong above it.
        @MainActor func buttons(_ name: String) -> (search: Bool, count: Int) {
            it.click(name); AppChecks.pump(0.3)
            let items = (it.session.window?.toolbar?.items ?? []).filter { if #available(macOS 15, *) { !$0.isHidden } else { true } }
            return (items.contains { $0 is NSSearchToolbarItem }, items.count)
        }
        let scan = buttons(Pane.files.rawValue), tool = buttons(leftovers), changes = buttons(Pane.changes.rawValue), again = buttons(Pane.files.rawValue)
        AppChecks.check(scan.search && changes.search && !tool.search && again == scan, "the search field only shows with a scan: \(scan) \(tool) \(changes) \(again)")
        AppChecks.check(tool.count < changes.count && changes.count < scan.count, "each view has its own buttons: \(scan) \(changes) \(tool)")
        it.session.watcher.stop()
        it.session.rescan(); it.rest(); it.click(Pane.compare.rawValue); it.look("comparing"); it.rest()
        AppChecks.check(it.session.comparison != nil || it.session.earlierScans.isEmpty, "scans are compared right away")
        // Stopping has to leave the page alone, and not start again.
        let busy = SidebarChecks(whole: true); busy.scan([files])
        busy.session.pane = .permissions
        for _ in 0..<200 where busy.session.activity == nil { AppChecks.pump(0.001) }
        busy.session.activity?.progress?.cancel(); busy.rest(); AppChecks.pump(0.4)
        AppChecks.check(busy.session.findings == nil && busy.session.activity == nil, "a stopped check doesn't start again")
        busy.close(); it.close()
    }

    // Every row that a tool shows has to fit every option that is on, and nothing that fits may be missing.
    private static func everyOption() {
        let settings = UserDefaults.standard
        func ago(_ months: Int) -> Int64 { Int64(Calendar.current.date(byAdding: .month, value: -months, to: Date())!.timeIntervalSince1970) }
        defer { settings.removeObject(forKey: "downloadsByAdded") }
        for kind in CleanupKind.allCases {
            let search = CleanupSearch.shared(kind)
            if search.found == nil { search.run(); AppChecks.wait(kind.title) { search.items != nil } }
            for byAdded in kind == .installers ? [false, true] : [false] { for months in kind == .installers ? Steps.months : [3] {
                settings.set(byAdded, forKey: "downloadsByAdded"); settings.set(months, forKey: "downloadMonths")
                let mode = "\(kind.title), \(byAdded ? "added" : "used") \(months) months", items = search.items!
                func fits(_ item: CleanupItem) -> Bool { kind != .installers || (byAdded ? item.added : item.used) < ago(months) }
                AppChecks.check(Set(items.map(\.id)) == Set(search.found!.filter(fits).map(\.id)), "\(mode): \(items.count) items")
                if kind == .installers {
                    AppChecks.check(items.allSatisfy { $0.date < ago(months) && $0.date == (byAdded ? $0.added : $0.used) }, "\(mode): each visible date is old enough")
                    AppChecks.check(Set(items.map(\.section)) == [0, 1], "\(mode): installers and other files follow the same time")
                }
                for number in -1..<kind.sections.count { for large in [false, true] { for unused in [false, true] { for text in ["", "item 1"] {
                    let section = number < 0 ? nil : number
                    let filter = CleanupFilter(section: section, text: text, large: large, unused: unused), shown = Set(filter.apply(items).map(\.id))
                    let expected = items.filter { item in
                        if let section, item.section != section { return false }
                        if large, item.size <= 1_000_000_000 { return false }
                        if unused, item.used == 0 || item.used >= ago(6) { return false }
                        return text.isEmpty || item.title.lowercased().contains(text)
                    }
                    AppChecks.check(shown == Set(expected.map(\.id)), "\(mode): \(filter)")
                } } } }
                for order in CleanupOrder.allCases {
                    let sorted = order.sorted(items), dates = sorted.map(\.date).filter { $0 > 0 }
                    AppChecks.check(sorted.count == items.count && (order != .old || dates == dates.sorted()) && (order != .new || dates == dates.sorted(by: >)), "\(mode): \(order)")
                }
            } }
        }
    }

    private static func sliders(_ files: String) {
        let settings = UserDefaults.standard, it = SidebarChecks(whole: true)
        defer { for key in ["duplicateMinimum", "unusedMinimum", "unusedMonths"] { settings.removeObject(forKey: key) } }
        for (name, size) in [("a", 50_000), ("b", 300_000), ("c", 2_000_000)] { for copy in 1...2 { AppChecks.write("\(files)/copies \(copy)/\(name)", size) } }
        // Only a file with an earlier creation date counts as unused.
        for (months, size) in [(2, 12_000_000), (5, 60_000_000), (14, 61_000_000), (30, 13_000_000)] {
            let path = "\(files)/old \(months)", date = Calendar.current.date(byAdding: .month, value: -months, to: Date())!
            AppChecks.write(path, size)
            var times = [timeval(tv_sec: Int(date.timeIntervalSince1970), tv_usec: 0), timeval(tv_sec: Int(date.timeIntervalSince1970), tv_usec: 0)]
            utimes(path, &times)
        }
        it.scan([files])
        func set(_ value: Int, _ key: String) { settings.set(value, forKey: key); it.session.optionsChanged() }

        settings.set(1000, forKey: "duplicateMinimum")
        it.session.findDuplicates(); it.rest(); it.look("duplicates")
        AppChecks.check(it.session.duplicates?.count == 1, "duplicates over 1 MB: \(it.session.duplicates?.count ?? -1)")
        set(10_000, "duplicateMinimum"); AppChecks.check(it.session.duplicates?.isEmpty == true && it.session.activity == nil, "a higher minimum needs no search")
        set(1000, "duplicateMinimum"); AppChecks.pump(0.7); AppChecks.check(it.session.duplicates?.count == 1 && it.session.activity == nil, "going back needs no search either")
        it.session.selection = it.session.duplicates![0].files
        set(100_000, "duplicateMinimum"); AppChecks.check(it.session.selection.isEmpty, "hidden files aren't selected")
        set(100, "duplicateMinimum"); AppChecks.wait("comparing smaller files") { it.session.duplicates?.count == 2 }; it.rest()
        set(0, "duplicateMinimum"); AppChecks.pump(1.5); it.rest()
        let steps = Set(it.session.duplicates!.map(\.hash)), count = it.session.duplicates!.count
        it.session.findDuplicates(); it.rest()
        AppChecks.check(count == it.session.duplicates!.count && steps == Set(it.session.duplicates!.map(\.hash)), "small steps find the same as one search")
        it.session.compared = .folders; settings.set(1000, forKey: "duplicateMinimum")
        it.session.findDuplicates(); it.rest(); AppChecks.check(it.session.duplicateFolders?.count == 1, "duplicate folders: \(it.session.duplicateFolders?.count ?? -1)")
        set(10_000, "duplicateMinimum"); AppChecks.check(it.session.duplicateFolders?.isEmpty == true, "large folders only")
        set(1000, "duplicateMinimum"); AppChecks.check(it.session.duplicateFolders?.count == 1, "the folders return")

        settings.set(24, forKey: "unusedMonths"); settings.set(1000, forKey: "unusedMinimum")
        it.session.findUnused(); it.rest(); AppChecks.check(it.session.unused?.isEmpty == true, "nothing is that large and old")
        for (months, size, expected) in [(1, 10, 4), (3, 10, 3), (3, 50, 2), (12, 10, 2), (24, 10, 1), (24, 50, 0), (1, 10, 4)] {
            settings.set(months, forKey: "unusedMonths"); set(size, "unusedMinimum")
            AppChecks.check(it.session.unused?.count == expected && it.session.activity == nil, "unused for \(months) months over \(size) MB: \(it.session.unused?.map(\.name) ?? [])")
        }

        for months in Steps.months { for size in Steps.unused {
            settings.set(months, forKey: "unusedMonths"); set(size, "unusedMinimum")
            let expected = [(2, 12), (5, 60), (14, 61), (30, 13)].filter { $0.0 >= months && $0.1 >= size }.map { "old \($0.0)" }
            AppChecks.check(Set(it.session.unused!.map(\.name)) == Set(expected) && it.session.unused!.allSatisfy { $0.physical >= Int64(size) * 1_000_000 }, "unused for \(months) months over \(size) MB")
        } }
        for folders in [false, true] {
            it.session.compared = folders ? .folders : .files; settings.set(0, forKey: "duplicateMinimum"); it.session.findDuplicates(); it.rest()
            let all = (folders ? it.session.duplicateFolders : it.session.duplicates)!
            for size in Steps.duplicates {
                set(size, "duplicateMinimum")
                let shown = (folders ? it.session.duplicateFolders : it.session.duplicates)!
                AppChecks.check(shown.count == all.filter { $0.size >= Int64(size) * 1000 }.count && shown.allSatisfy { $0.size >= Int64(size) * 1000 }, "duplicate \(folders ? "folders" : "files") over \(size) kB: \(shown.count)")
            }
            AppChecks.check(!all.isEmpty, "there are duplicates to choose from")
        }

        let items = madeUp(.goal)
        for order in CleanupOrder.allCases { AppChecks.check(Set(order.sorted(items).map(\.id)).count == 40, "\(order) keeps everything") }
        AppChecks.check(CleanupOrder.large.sorted(items)[0].title == "Item 39" && CleanupOrder.small.sorted(items)[0].title == "Item 0", "by size")
        AppChecks.check(CleanupOrder.first.sorted(items)[2].title == "Item 2" && CleanupOrder.last.sorted(items)[0].title == "Item 39", "by name, with numbers in their order")
        AppChecks.check(CleanupOrder.old.sorted(items)[0].title == "Item 1" && CleanupOrder.old.sorted(items).last!.used == 0 && CleanupOrder.new.sorted(items)[0].title == "Item 39" && CleanupOrder.new.sorted(items).last!.used == 0, "by date")
        AppChecks.check(CleanupFilter(section: 1).apply(items).count == 10 && CleanupFilter(text: "item 3").apply(items).count == 11 && CleanupFilter(large: true).apply(items).count == 29, "filters")
        AppChecks.check(CleanupFilter(unused: true).apply(items).allSatisfy { $0.used > 0 } && !CleanupFilter(unused: true).apply(items).isEmpty, "an unknown date doesn't count as unused")
        it.close()
    }

    private static func savedSearches(_ files: String) {
        let it = SidebarChecks(whole: true), saved = SavedSearches.shared
        saved.items = []
        defer { saved.items = [] }
        for tool in CleanupKind.allCases { it.click(tool.title); it.look("\(tool.title) before a scan"); AppChecks.check(it.session.tool == tool.tool, "\(tool.title) opens") }
        it.scan([files]); it.look("no saved searches")
        let first = saved.add("Text", SearchQuery(text: "*.txt", mode: .wildcard)); it.look("a saved search appears")
        _ = saved.add("Numbers", SearchQuery(text: "f1"))
        it.look("another one")
        let rows = ["Text", "Numbers", Pane.search.rawValue, Pane.files.rawValue] + CleanupKind.allCases.map(\.title)
        for from in rows { for to in rows where from != to {
            it.click(from); it.rest(); it.click(to)
            it.look("\(from) to \(to) at once", settled: false); it.rest(); it.look("\(from) to \(to)")
            AppChecks.check(it.expected == to, "\(name): a click opens \(to), not \(it.expected)")
        } }
        it.click("Text"); it.rest()
        saved.rename(first.id, "Words"); it.look("renamed while open")
        it.session.rescan(); it.look("scanning again"); it.click("Words"); it.look("clicked during a scan"); it.rest(); it.look("done")
        it.click("Words"); it.rest(); it.session.pane = .search; saved.remove(first.id); it.look("removed while open")
        saved.items = []; it.look("all removed")
        it.close()
    }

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
    static func deletionHistory(_ files: String) {
        let it = SidebarChecks(whole: true), other = SidebarChecks(), queue = DeletionQueue.shared, start = queue.history.count
        let trash = files + " trash", usual = DeletionJob.moveToTrash
        try? FileManager.default.createDirectory(atPath: trash, withIntermediateDirectories: true)
        DeletionJob.moveToTrash = { path in
            let place = trash + "/" + UUID().uuidString
            try FileManager.default.moveItem(atPath: path, toPath: place)
            return place
        }
        defer { DeletionJob.moveToTrash = usual }
        @MainActor func delete(_ name: String, _ mode: DeletionJob.Mode, folder: Bool = false, count: Int = 1) {
            queue.add([.init(path: "\(files)/history/\(name)", folder: folder, size: 10, count: count)], mode)
            AppChecks.wait("deleting \(name)") { !queue.running && queue.pending.isEmpty }
        }
        var new: ArraySlice<DeletionQueue.Record> { queue.history.dropFirst(start) }
        AppChecks.write(files + "/history/keep", 1)

        // The same path twice is two deletions, and only the right one is put back.
        for _ in 0..<2 { AppChecks.write(files + "/history/twice", 10); delete("twice", .trash) }
        it.click(history); it.look("two deletions"); other.look("another window")
        AppChecks.check(new.map(\.item.name) == ["twice", "twice"] && !Cleanup.exists(files + "/history/twice"), "the same path has two rows")
        queue.putBack(); AppChecks.wait("putting back") { !queue.restoring }
        AppChecks.check(new.map(\.restored) == [false, true] && Cleanup.exists(files + "/history/twice"), "only the last one is restored: \(new.map(\.restored))")
        it.look("restored")
        queue.putBack(); AppChecks.wait("putting back over a new file") { !queue.restoring }
        AppChecks.check(new.map(\.restored) == [false, true], "a file that can't return isn't marked as restored")
        it.session.error = nil

        // A folder with something inside that can't be deleted.
        for name in ["a", "b", "locked/c"] { AppChecks.write(files + "/history/part/\(name)", 10) }
        chmod(files + "/history/part/locked", 0o500)
        delete("part", .delete, folder: true, count: 5)
        AppChecks.check(new.last?.part == 2 && Cleanup.exists(files + "/history/part/locked/c"), "a partly deleted folder is in the history: \(String(describing: new.last?.part))")
        if case .failed? = new.last?.item.state {} else { AppChecks.check(false, "with its problem") }
        it.look("partly deleted"); queue.clearResults()
        // Nothing is gone, so there is nothing to remember.
        let rows = queue.history.count
        chmod(files + "/history/part", 0o500); delete("part", .delete, folder: true, count: 3); delete("missing", .delete)
        AppChecks.check(queue.history.count == rows, "failures without a deletion aren't in the history")
        chmod(files + "/history/part", 0o700); chmod(files + "/history/part/locked", 0o700); queue.clearResults()
        delete("part", .delete, folder: true, count: 3)
        AppChecks.check(new.last?.part == nil && new.last?.item.state == .done, "the rest is deleted later")

        queue.recordEmptyFolders(["\(files)/history/Émpty"])
        AppChecks.check(queue.records("").first?.item.name == "Émpty" && queue.records("").map(\.id) == queue.history.map(\.id).reversed(), "the newest is first")
        AppChecks.check(queue.records("history/emp").map(\.item.name) == ["Émpty"] && queue.records("no such thing").isEmpty, "the history can be searched")
        AppChecks.check(Set(queue.history.map(\.id)).count == queue.history.count, "every row has its own number")
        it.look("many rows"); other.look("another window again")
        it.close(); other.close()
    }

    static func tagsAndPhotos(_ files: String) {
        let it = SidebarChecks(whole: true), settings = UserDefaults.standard, base = files + "/tagged"
        defer { for key in ["photoMinimum", "duplicateMinimum"] { settings.removeObject(forKey: key) } }
        // The same drawing in two sizes, and another one.
        func draw(_ name: String, _ side: Int, _ seed: Int) {
            let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            context.scaleBy(x: Double(side) / 100, y: Double(side) / 100)
            for index in 0..<40 {
                let value = (index + 3) * (seed * 7919 + 104_729)
                context.setFillColor(CGColor(srgbRed: Double(value % 11) / 10, green: Double(value % 7) / 6, blue: Double(value % 5) / 4, alpha: 1))
                context.fillEllipse(in: CGRect(x: value % 83, y: value % 89, width: 10 + value % 37, height: 10 + value % 41))
            }
            try? NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: base + "/" + name))
        }
        AppChecks.write(base + "/a.txt", 10); AppChecks.write(base + "/b.txt", 10)
        draw("large.png", 900, 1); draw("small.png", 300, 1); draw("other.png", 900, 2)
        it.scan([files]); it.look("a scan")
        let nodes = ["a", "b"].map { it.session.tree!.find(base + "/\($0).txt")! }

        // The menu shows which tags the selection has, and changes them.
        @MainActor func tag(_ title: String) -> NSMenuItem? {
            let menu = NSMenu()
            ItemMenu.fill(menu, it.session)
            return menu.items.compactMap(\.submenu).first { $0.title == "Finder Tags" }?.items.first { $0.title == title }
        }
        @MainActor func press(_ item: NSMenuItem?) {
            guard let item, let menu = item.menu else { return AppChecks.check(false, "no such tag in the menu") }
            let before = TagCache.shared.revision
            menu.performActionForItem(at: menu.index(of: item))
            AppChecks.wait("a tag") { TagCache.shared.revision != before }
        }
        let name = FinderTags.favorites[0].name
        it.session.selection = [nodes[0]]; AppChecks.check(tag(name)?.state == .off, "no tag yet")
        press(tag(name)); AppChecks.check(tag(name)?.state == .on && FinderTags.read(nodes[0].path).map(\.name) == [name], "a tag is set")
        it.session.selection = nodes; AppChecks.check(tag(name)?.state == .mixed, "one of two has the tag")
        press(tag(name)); AppChecks.check(tag(name)?.state == .on && FinderTags.read(nodes[1].path).map(\.name) == [name], "now both have it")
        it.session.setTag("Mine", true); AppChecks.wait("a new tag") { FinderTags.read(nodes[1].path).count == 2 }; AppChecks.pump(0.1)
        press(tag("Mine")); AppChecks.check(FinderTags.read(nodes[0].path).map(\.name) == [name], "a tag of your own is in the menu")
        it.session.search(SearchQuery(tag: name)); it.rest(); it.look("a search for a tag")
        AppChecks.check(it.session.results?.map(\.name).sorted() == ["a.txt", "b.txt"], "files with this tag")
        it.session.pane = .files; it.session.selection = nodes; press(tag(name))
        AppChecks.check(nodes.allSatisfy { FinderTags.read($0.path).isEmpty }, "the tag is gone from both")

        it.session.compared = .photos; it.click(Pane.duplicates.rawValue); it.look("before looking for photos")
        settings.set(0, forKey: "photoMinimum"); settings.set(100_000, forKey: "duplicateMinimum")
        it.session.findDuplicates(); it.rest(); it.look("similar photos")
        AppChecks.check(it.session.similarPhotos?.map { $0.files.map(\.name) } == [["large.png", "small.png"]], "similar photos: \(it.session.similarPhotos?.map { $0.files.map(\.name) } ?? [])")
        it.session.selectExtraCopies(); AppChecks.check(it.session.selection.map(\.name) == ["small.png"], "the largest photo isn't selected")
        settings.set(100_000, forKey: "photoMinimum"); it.session.optionsChanged()
        AppChecks.check(it.session.similarPhotos?.isEmpty == true && it.session.selection.isEmpty, "small photos can be left out")
        settings.set(0, forKey: "photoMinimum"); it.session.optionsChanged(); AppChecks.check(it.session.similarPhotos?.count == 1 && it.session.activity == nil, "and they return")
        // A photo that is gone from the disk leaves the group, and a group of one isn't a group.
        try? FileManager.default.removeItem(atPath: base + "/small.png"); it.session.refresh([it.session.tree!.find(base)!]); it.rest()
        AppChecks.check(it.session.similarPhotos?.isEmpty != false, "a deleted photo leaves its group")
        it.close()
    }

    static func commandPalette(_ files: String) {
        let it = SidebarChecks(whole: true)
        @MainActor func names(_ text: String) -> [String] {
            var found = [(node: Node, rank: Int)](), done = false
            Task { await PaletteSearch.files(text, in: it.session, slice: .microseconds(50)) { found = $0 }; done = true }
            AppChecks.wait("looking for \(text)") { done }
            return found.map(\.node.name)
        }
        it.session.showsPalette = true; it.look("open before a scan")
        AppChecks.check(names("a").isEmpty, "no files without a scan")
        it.session.showsPalette = false; it.look("closed again")
        for (path, size) in [("Déjà Vu/my notes.txt", 9000), ("deja.txt", 50_000), ("x/notes deja", 100), ("日本/写真.jpg", 100)] { AppChecks.write(files + "/palette/" + path, size) }
        it.scan([files])
        AppChecks.check(names("deja") == ["deja.txt", "Déjà Vu", "notes deja"], "names with accents, the best ones first: \(names("deja"))")
        AppChecks.check(names("NOTES my") == ["my notes.txt"] && names("写真") == ["写真.jpg"] && names("no such file").isEmpty && names("  ").isEmpty, "all words count")
        AppChecks.check(PaletteSearch.words(" Één  Twee ") == ["een", "twee"] && PaletteSearch.rank("Old Downloads", ["down"]) == 1 && PaletteSearch.rank("Old Downloads", ["load"]) == 2 && PaletteSearch.rank("Old", ["down"]) == nil, "ranks")

        // The commands of a menu, as it is at that moment.
        final class Target: NSObject { var runs = [String](); @objc func run(_ item: NSMenuItem) { runs.append(item.title) } }
        let target = Target(), main = NSMenu(), menu = NSMenu(title: "Tools"), more = NSMenu(title: "More")
        for menu in [main, menu, more] { menu.autoenablesItems = false }
        main.addItem(withTitle: "App", action: nil, keyEquivalent: "").submenu = NSMenu(title: "App")
        main.addItem(withTitle: "Tools", action: nil, keyEquivalent: "").submenu = menu
        for (title, key, on) in [("Paint", "p", true), ("Off", "", false)] { let item = menu.addItem(withTitle: title, action: #selector(Target.run), keyEquivalent: key); item.target = target; item.isEnabled = on }
        menu.addItem(.separator())
        menu.addItem(withTitle: "More", action: nil, keyEquivalent: "").submenu = more
        let deep = more.addItem(withTitle: "Deep", action: #selector(Target.run), keyEquivalent: "D"); deep.target = target
        deep.keyEquivalentModifierMask = [.command, .option]
        let commands = PaletteSearch.commands(in: main)
        AppChecks.check(commands.map(\.title) == ["Paint", "Deep"] && commands.map(\.keys) == ["⌘P", "⌥⇧⌘D"], "commands \(commands.map { $0.title + $0.keys })")
        commands.last?.run(); commands.first?.run()
        menu.items[0].isEnabled = false; commands.first?.run()
        more.removeAllItems(); commands.last?.run()
        AppChecks.check(target.runs == ["Deep", "Paint"], "commands run only while they are possible: \(target.runs)")

        var opened = 0
        @MainActor func find(_ text: String) -> [PaletteSearch.Item] {
            let words = PaletteSearch.words(text), nodes = (it.session.tree?.find(files + "/palette/deja.txt")).map { [($0, PaletteSearch.rank($0.name, words) ?? 9)] } ?? []
            return PaletteSearch.find(text, commands: commands, files: text == "deja" ? nodes : [], in: it.session) { opened += 1 }
        }
        AppChecks.check(find("tools deep").map(\.title) == ["Deep"] && find("duplicate hash").contains { $0.kind == .setting }, "commands by menu, and settings")
        AppChecks.check(Set(find("").map(\.id)).count == find("").count && find("").contains { $0.title == "Paint" }, "everything without a text")
        find("duplicate hash").first { $0.kind == .setting }?.run()
        AppChecks.check(opened == 1 && SettingsNavigation.shared.tab == .general, "a setting opens its page")
        // Every edge follows the mouse and the other ones stay, between the smallest and the largest size and inside the window.
        let large = CGSize(width: 1600, height: 1200), middle = CGRect(x: 500, y: 100, width: 620, height: 400)
        @MainActor func resize(_ edge: PaletteEdge, _ x: CGFloat, _ y: CGFloat) -> CGRect { PalettePlace.resize(middle, edge, by: CGSize(width: x, height: y), in: large) }
        AppChecks.check(resize(.right, 40, 90) == CGRect(x: 500, y: 100, width: 660, height: 400) && resize(.left, 40, 90) == CGRect(x: 540, y: 100, width: 580, height: 400) && resize(.bottom, 40, 90) == CGRect(x: 500, y: 100, width: 620, height: 490)
            && resize(.bottomLeft, -40, -50) == CGRect(x: 460, y: 100, width: 660, height: 350) && resize(.bottomRight, 40, 50) == CGRect(x: 500, y: 100, width: 660, height: 450), "each edge of the palette")
        AppChecks.check(PalettePlace.standard.frame(in: large).origin == CGPoint(x: 490, y: 70) && PalettePlace.inside(middle.offsetBy(dx: 30, dy: 20), large).origin == CGPoint(x: 530, y: 120), "the palette starts in the middle and moves")
        for window in [large, CGSize(width: 760, height: 560), CGSize(width: 420, height: 300), .zero] { for far in [-9999.0, 0, 9999] {
            let room = CGRect(x: 12, y: 12, width: max(0, window.width - 24), height: max(0, window.height - 24))
            let places = [0, 5000].map { PalettePlace(width: $0, height: $0, x: far, top: far).frame(in: window) }, start = PalettePlace.standard.frame(in: window)
            for frame in places + [PalettePlace.inside(start.offsetBy(dx: far, dy: far), window)] + PaletteEdge.allCases.flatMap({ edge in [start, places[0]].map { PalettePlace.resize($0, edge, by: CGSize(width: far, height: far), in: window) } }) {
                let small = window.width < 444
                AppChecks.check(small || room.insetBy(dx: -0.01, dy: -0.01).contains(frame) && frame.width >= 419.9 && frame.width <= 1000.1 && frame.height >= 239.9 && frame.height <= 900.1, "palette \(frame) in \(window)")
            }
            for frame in places { AppChecks.check(frame.width >= 0 && frame.height >= 0 && frame.width <= room.width && frame.height <= room.height, "palette \(frame) fits in \(window)") }
        } }
        let settings = ["paletteWidth", "paletteHeight", "paletteX", "paletteTop"]
        for values in [[420.0, 240, 0, 70], [5000, 5000, 5000, 5000], [-5, -5, -5000, -5000], [620, 0, 100, 5000]] {
            for (key, value) in zip(settings, values) { UserDefaults.standard.set(value, forKey: key) }
            it.session.showsPalette = true; it.look("palette at \(values)"); it.session.showsPalette = false
        }
        for key in settings { UserDefaults.standard.removeObject(forKey: key) }
        // The top row tells a drag from a click, and leaves the text itself to the text field.
        var moves = [CGSize](), ends = 0, clicks = 0
        let grip = PaletteGrip.Grip(frame: NSRect(x: 10, y: 0, width: 400, height: 40)), around = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 40))
        around.addSubview(grip)
        @MainActor func use(_ text: String, fromRight: Bool = false) { grip.grip = PaletteGrip(text: text, fromRight: fromRight, moved: { moves.append($0) }, ended: { ends += 1 }, clicked: { clicks += 1 }) }
        @MainActor func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) -> NSEvent { NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: y), modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)! }
        use("")
        grip.mouseDown(with: mouse(.leftMouseDown, 50, 20)); grip.mouseDragged(with: mouse(.leftMouseDragged, 51, 20)); grip.mouseUp(with: mouse(.leftMouseUp, 51, 20))
        AppChecks.check(clicks == 1 && moves.isEmpty && ends == 0, "a click on the top row")
        grip.mouseDown(with: mouse(.leftMouseDown, 50, 20)); grip.mouseDragged(with: mouse(.leftMouseDragged, 80, 5)); grip.mouseDragged(with: mouse(.leftMouseDragged, 51, 20)); grip.mouseUp(with: mouse(.leftMouseUp, 51, 20))
        AppChecks.check(clicks == 1 && moves == [CGSize(width: 30, height: 15), CGSize(width: 1, height: 0)] && ends == 1, "a drag of the top row: \(moves)")
        AppChecks.check(grip.hitTest(NSPoint(x: 15, y: 20)) === grip && grip.hitTest(NSPoint(x: 5, y: 20)) == nil, "an empty field moves everywhere")
        use("hello"); AppChecks.check(grip.hitTest(NSPoint(x: 15, y: 20)) == nil && grip.hitTest(NSPoint(x: 300, y: 20)) === grip, "text can be selected")
        use("hello", fromRight: true); AppChecks.check(grip.hitTest(NSPoint(x: 15, y: 20)) === grip && grip.hitTest(NSPoint(x: 400, y: 20)) == nil, "text from right to left can be selected")
        it.session.showsPalette = true; it.look("open after a scan")
        find("history").first { $0.kind == .page }?.run(); it.look("history from the palette")
        AppChecks.check(it.session.tool == .history, "a page opens")
        find("deja").first { $0.kind == .file }?.run(); it.look("a file from the palette")
        AppChecks.check(it.session.selection.map(\.name) == ["deja.txt"] && it.session.pane == .files && it.session.tool == nil, "a file is selected")
        // The scan changes while the palette is looking through it.
        var last = [String](), done = false
        Task { await PaletteSearch.files("deja", in: it.session, slice: .microseconds(1)) { last = $0.map(\.node.name) }; done = true }
        it.session.recompute()
        AppChecks.wait("a search during a change") { done }
        AppChecks.check(last == ["deja.txt", "Déjà Vu", "notes deja"], "a search starts again: \(last)")
        it.session.showsPalette = false; it.look("closed")
        it.close()
    }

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
