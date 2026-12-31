import AppKit
import SwiftUI

// Finds commands, settings, scans and everything in the open scan by typing a part of the name.
@MainActor
enum PaletteSearch {
    struct Item: Identifiable {
        enum Kind: Int { case page, command, search, recent, file, setting }
        let id: String
        let kind: Kind
        let title: String
        var detail = ""
        var icon = ""
        var image: NSImage?
        var keys = ""
        var size: Int64 = 0
        var rank = 0
        let run: () -> Void
    }

    // Words without capitals and accents.
    nonisolated static func fold(_ text: String) -> String { text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil) }
    nonisolated static func words(_ text: String) -> [String] { fold(text).split(whereSeparator: \.isWhitespace).map(String.init) }

    // How well a name fits: 0 starts with the text, 1 has words that start with it, 2 has it somewhere. Every word has to be there.
    nonisolated static func rank(_ name: String, _ words: [String]) -> Int? {
        let name = fold(name)
        guard words.allSatisfy(name.contains) else { return nil }
        if name.hasPrefix(words.joined(separator: " ")) { return 0 }
        let parts = name.split { !$0.isLetter && !$0.isNumber }
        return words.allSatisfy { word in parts.contains { $0.hasPrefix(word) } } ? 1 : 2
    }

    // MARK: Commands

    // The commands come from the menus of the app, so they are always the same ones and only those that work now.
    static func commands(in menu: NSMenu? = nil) -> [Item] {
        guard let main = menu ?? NSApp.mainMenu else { return [] }
        let skipped = [String(localized: "Command Palette…")]
        var result = [Item](), seen = Set<String>()
        func add(_ menu: NSMenu, _ path: [String], only: [String]? = nil) {
            menu.delegate?.menuNeedsUpdate?(menu)
            menu.update()
            for item in menu.items where !item.isSeparatorItem && !item.isHidden && item.isEnabled && !item.title.isEmpty {
                let place = path + [item.title]
                if let child = item.submenu {
                    if only == nil, child !== NSApp.servicesMenu { add(child, place) }
                } else if item.action != nil, only?.contains(item.title) ?? true, !skipped.contains(item.title), seen.insert(place.joined(separator: "\n")).inserted {
                    result.append(Item(id: "command:" + place.joined(separator: "\n"), kind: .command, title: item.title, detail: path.joined(separator: " › "), icon: item.state == .on ? "checkmark" : "command", keys: keys(item)) { perform(place, in: main) })
                }
            }
        }
        // The menu of the app itself comes last.
        for (index, item) in Array(main.items.enumerated().dropFirst()) + Array(main.items.enumerated().prefix(1)) {
            guard let menu = item.submenu, menu !== NSApp.windowsMenu else { continue }
            if index == 0 { add(menu, [item.title], only: [String(localized: "About MacDirStat"), String(localized: "Check for Updates…"), String(localized: "Settings…")]) }
            // The other commands of the Edit menu are for the text field of the palette itself.
            else if menu.items.contains(where: { $0.action == #selector(NSText.paste(_:)) }) { add(menu, [item.title], only: [String(localized: "Copy Path"), String(localized: "Search…")]) }
            else { add(menu, [item.title]) }
        }
        return result
    }

    // SwiftUI can have made new items in the meantime, so this looks the command up again.
    static func perform(_ place: [String], in main: NSMenu) {
        var menu = main
        for (index, title) in place.enumerated() {
            if index > 0 { menu.delegate?.menuNeedsUpdate?(menu); menu.update() }
            guard let position = menu.items.firstIndex(where: { $0.title == title && !$0.isHidden }) else { return }
            if index == place.count - 1 {
                if menu.items[position].isEnabled { menu.performActionForItem(at: position) }
            } else if let child = menu.items[position].submenu { menu = child } else { return }
        }
    }

    static func keys(_ item: NSMenuItem) -> String {
        guard let key = item.keyEquivalent.unicodeScalars.first else { return "" }
        let flags = item.keyEquivalentModifierMask, text = item.keyEquivalent
        let names: [UInt32: String] = [0xF700: "↑", 0xF701: "↓", 0xF702: "←", 0xF703: "→", 8: "⌫", 127: "⌫", 0xF728: "⌦", 13: "↩", 27: "⎋", 9: "⇥", 32: "␣"]
        let shift = flags.contains(.shift) || text != text.lowercased()
        return (flags.contains(.function) ? "fn " : "") + (flags.contains(.control) ? "⌃" : "") + (flags.contains(.option) ? "⌥" : "") + (shift ? "⇧" : "") + (flags.contains(.command) ? "⌘" : "") + (names[key.value] ?? text.uppercased())
    }

    // MARK: Everything else

    static func pages(_ session: Session) -> [Item] {
        var result = [Item]()
        if session.phase == .ready, session.activity == nil { result.append(Item(id: "page:start", kind: .page, title: String(localized: "New Scan"), icon: "plus.circle") { if session.phase == .ready, session.activity == nil { session.close() } }) }
        result.append(Item(id: "page:history", kind: .page, title: String(localized: "History"), icon: "clock") { session.tool = .history })
        return result
    }

    static func searches(_ session: Session) -> [Item] {
        guard session.idle else { return [] }
        return SavedSearches.shared.items.map { search in
            Item(id: "search:" + search.id.uuidString, kind: .search, title: search.name, detail: String(localized: "Saved Searches"), icon: "text.magnifyingglass") { session.run(search) }
        }
    }

    static func recents(_ session: Session) -> [Item] {
        Recents.shared.scans.map { paths in
            Item(id: "recent:" + paths.joined(separator: "\n"), kind: .recent, title: paths.map { FileManager.default.displayName(atPath: $0) }.joined(separator: ", "), detail: paths.joined(separator: ", "), icon: "clock.arrow.circlepath") {
                // Another scan stays open, and the new one gets a tab.
                if session.isBlank, session.canReplace { session.reopen(paths) } else { Router.shared.openTab(paths) }
            }
        }
    }

    static func settings(_ text: String, open: @escaping () -> Void) -> [Item] {
        SettingsItem.find(text).map { setting in
            Item(id: "setting:" + setting.id, kind: .setting, title: Localization.text(setting.title), detail: String(localized: "Settings") + " › " + Localization.text(setting.tab.rawValue), icon: "gearshape") {
                SettingsNavigation.shared.show(setting)
                open()
            }
        }
    }

    // MARK: Files

    // A scan can have millions of names, so this looks at their bytes and only makes a string when it has to.
    struct Matcher {
        let words: [String]
        private let bytes: [[UInt8]]

        init(_ words: [String]) { (self.words, bytes) = (words, words.map { Array($0.utf8) }) }

        func matches(_ node: Node) -> Bool {
            let simple: Bool? = node.withName { name in
                guard name.allSatisfy({ $0 < 128 }) else { return nil }
                return bytes.allSatisfy { Self.contains(name, $0) }
            }
            return simple ?? (PaletteSearch.rank(node.name, words) != nil)
        }

        private static func contains(_ name: UnsafeBufferPointer<UInt8>, _ word: [UInt8]) -> Bool {
            guard let first = word.first, name.count >= word.count else { return word.isEmpty }
            func lower(_ byte: UInt8) -> UInt8 { byte >= 65 && byte <= 90 ? byte + 32 : byte }
            for start in 0...(name.count - word.count) where lower(name[start]) == first {
                var index = 1
                while index < word.count, lower(name[start + index]) == word[index] { index += 1 }
                if index == word.count { return true }
            }
            return false
        }
    }

    static let fileLimit = 40

    // Looks through the scan in short turns, because only the main thread may read a tree that can change. Starts again when it did.
    static func files(_ text: String, in session: Session, slice: Duration = .milliseconds(6), found: ([(node: Node, rank: Int)]) -> Void) async {
        let words = words(text), matcher = Matcher(words), clock = ContinuousClock()
        guard !words.isEmpty else { return found([]) }
        search: while !Task.isCancelled {
            guard session.phase == .ready, let tree = session.tree else { return found([]) }
            let revision = session.revision, logical = session.logical
            var stack = Array(tree.roots.reversed()), best = [(node: Node, rank: Int)](), changed = false, shown = clock.now
            func trim() {
                best.sort { ($0.rank, $1.node.size(logical)) < ($1.rank, $0.node.size(logical)) }
                best.removeLast(max(0, best.count - fileLimit))
            }
            while !stack.isEmpty {
                let end = clock.now + slice
                var count = 0
                while let node = stack.popLast() {
                    if node.isReal, matcher.matches(node), let rank = rank(node.name, words) {
                        best.append((node, rank))
                        changed = true
                        if best.count > fileLimit * 8 { trim() }
                    }
                    if !node.isLeaf { stack.append(contentsOf: node.children) }
                    count += 1
                    if count & 255 == 0, clock.now > end { break }
                }
                if changed, clock.now - shown > .milliseconds(150) { trim(); found(best); (changed, shown) = (false, clock.now) }
                guard !stack.isEmpty else { break }
                try? await Task.sleep(for: .milliseconds(1))
                if Task.isCancelled { return }
                if session.tree !== tree || session.revision != revision || session.phase != .ready { continue search }
            }
            trim()
            return found(best)
        }
    }

    static func item(_ node: Node, rank: Int, _ session: Session) -> Item {
        let path = node.path
        return Item(id: "file:" + path, kind: .file, title: node.name, detail: (path as NSString).deletingLastPathComponent, image: Icons.image(node), size: node.size(session.logical), rank: rank) {
            guard node.isAlive, session.tree != nil else { return }
            session.pane = .files
            session.select(node)
        }
    }

    // The items that fit the text, the best ones first. Without a text these are the scans, the searches and the commands.
    static func find(_ text: String, commands: [Item], files: [(node: Node, rank: Int)], in session: Session, openSettings: @escaping () -> Void) -> [Item] {
        let words = words(text), fixed = pages(session) + commands + searches(session) + recents(session)
        guard !words.isEmpty else {
            return (session.isBlank ? recents(session) : []) + searches(session) + pages(session) + commands + (session.isBlank ? [] : recents(session))
        }
        var result = fixed.compactMap { item -> Item? in
            // "graph sunburst" also finds a command by the name of its menu.
            guard let rank = rank(item.title, words) ?? rank(item.detail + " " + item.title, words).map({ _ in 3 }) else { return nil }
            var item = item
            item.rank = rank
            return item
        }
        result += settings(text, open: openSettings).map { item in
            var item = item
            item.rank = rank(item.title, words) ?? 4
            return item
        }
        result += files.filter(\.node.isAlive).map { item($0.node, rank: $0.rank, session) }
        return result.enumerated().sorted { ($0.element.rank, $0.element.kind.rawValue, $0.offset) < ($1.element.rank, $1.element.kind.rawValue, $1.offset) }.map(\.element)
    }
}

// Where the palette is in its window, and how large. A height of zero fits the results.
struct PalettePlace: Equatable {
    static let minimum = CGSize(width: 420, height: 240), maximum = CGSize(width: 1000, height: 900), margin: CGFloat = 12
    static let standard = PalettePlace()
    var width: CGFloat = 620
    var height: CGFloat = 0
    // From the middle of the window, so it stays there when the window gets another size.
    var x: CGFloat = 0
    var top: CGFloat = 70

    private static func clamp(_ value: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat { min(max(value, low), max(low, high)) }

    // A small window can have less room than the smallest palette.
    func frame(in window: CGSize) -> CGRect {
        let room = CGSize(width: max(0, window.width - Self.margin * 2), height: max(0, window.height - Self.margin * 2))
        let width = min(Self.clamp(width, Self.minimum.width, Self.maximum.width), room.width)
        let height = min(Self.clamp(height, Self.minimum.height, Self.maximum.height), room.height)
        return Self.inside(CGRect(x: window.width / 2 + x - width / 2, y: top, width: width, height: height), window)
    }

    static func inside(_ frame: CGRect, _ window: CGSize) -> CGRect {
        CGRect(x: clamp(frame.minX, margin, window.width - margin - frame.width), y: clamp(frame.minY, margin, window.height - margin - frame.height), width: frame.width, height: frame.height)
    }

    // The other edges stay where they are, like those of a window.
    static func resize(_ frame: CGRect, _ edge: PaletteEdge, by distance: CGSize, in window: CGSize) -> CGRect {
        var left = frame.minX, right = frame.maxX, bottom = frame.maxY
        if edge.across > 0 { right = min(clamp(right + distance.width, left + minimum.width, left + maximum.width), max(right, window.width - margin)) }
        if edge.across < 0 { left = max(clamp(left + distance.width, right - maximum.width, right - minimum.width), min(left, margin)) }
        if edge.down { bottom = min(clamp(bottom + distance.height, frame.minY + minimum.height, frame.minY + maximum.height), max(bottom, window.height - margin)) }
        return CGRect(x: left, y: frame.minY, width: right - left, height: bottom - frame.minY)
    }
}

enum PaletteEdge: CaseIterable {
    case left, right, bottom, bottomLeft, bottomRight

    var across: CGFloat { self == .left || self == .bottomLeft ? -1 : self == .bottom ? 0 : 1 }
    var down: Bool { self != .left && self != .right }
    var position: FrameResizePosition {
        switch self { case .left: .leading; case .right: .trailing; case .bottom: .bottom; case .bottomLeft: .bottomLeading; case .bottomRight: .bottomTrailing }
    }
    var alignment: Alignment {
        switch self { case .left: .leading; case .right: .trailing; case .bottom: .bottom; case .bottomLeft: .bottomLeading; case .bottomRight: .bottomTrailing }
    }
}

struct CommandPalette: View {
    let session: Session
    @Environment(\.openWindow) private var openWindow
    @State private var text = ""
    @State private var commands = [PaletteSearch.Item]()
    @State private var files = [(node: Node, rank: Int)]()
    // Nil is the first item, also when better ones arrive.
    @State private var chosen: String?
    @State private var before: NSResponder?
    @FocusState private var focused: Bool
    @Environment(\.layoutDirection) private var direction
    @AppStorage("paletteWidth") private var width = Double(PalettePlace.standard.width)
    @AppStorage("paletteHeight") private var height = Double(PalettePlace.standard.height)
    @AppStorage("paletteX") private var x = Double(PalettePlace.standard.x)
    @AppStorage("paletteTop") private var top = Double(PalettePlace.standard.top)
    @State private var shown = CGFloat.zero
    @State private var start: CGRect?
    @State private var dragged: CGRect?
    @State private var changesHeight = false

    var body: some View { GeometryReader { palette(in: $0.size) } }

    private func palette(in window: CGSize) -> some View {
        let place = dragged ?? PalettePlace(width: width, height: height, x: x, top: top).frame(in: window), fixed = height > 0 || changesHeight
        let items = PaletteSearch.find(text, commands: commands, files: files, in: session) { openWindow(id: "settings") }
        let current = items.contains { $0.id == chosen } ? chosen : items.first?.id
        return ZStack(alignment: .topLeading) {
            Color.black.opacity(0.001).ignoresSafeArea().onTapGesture { close() }.accessibilityHidden(true)
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                        .allowsHitTesting(false)
                    TextField("Search commands, settings and files", text: $text).textFieldStyle(.plain).focused($focused)
                        .onSubmit { runCurrent(items, current) }
                        .onKeyPress(.return) {
                            // Return also accepts the letters of an input method, such as the one for Japanese.
                            if (session.window?.firstResponder as? NSTextView)?.hasMarkedText() == true { return .ignored }
                            runCurrent(items, current)
                            return .handled
                        }
                        .onKeyPress(keys: [.upArrow, .downArrow], phases: [.down, .repeat]) { press in
                            move(press.key == .downArrow ? 1 : -1, items, current)
                            return .handled
                        }
                        .overlay { grip(place, in: window, over: text) }
                }.font(.title3).padding(.horizontal, 18).frame(height: 52).background { grip(place, in: window) }
                Divider()
                if items.isEmpty {
                    Text("No results").foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.vertical, 28).frame(maxHeight: fixed ? .infinity : nil, alignment: .top)
                } else {
                    ScrollViewReader { scroll in
                        ScrollView {
                            LazyVStack(spacing: 2) { ForEach(items) { item in PaletteRow(item: item, chosen: item.id == current) { run(item) } } }.padding(8)
                        }
                        // Keeps the scroll bar out of the round corner.
                        .contentMargins(.bottom, 18, for: .scrollIndicators)
                        .frame(maxHeight: fixed ? .infinity : min(420, CGFloat(items.count) * 42 + 16))
                        .onChange(of: current) { if let current { scroll.scrollTo(current) } }
                    }
                }
            }
            .environment(\.layoutDirection, direction).frame(width: place.width).frame(height: fixed ? place.height : nil).clipShape(.rect(cornerRadius: 26)).background(.background.opacity(0.6), in: .rect(cornerRadius: 26)).glassEffect(.regular, in: .rect(cornerRadius: 26)).shadow(color: .black.opacity(0.18), radius: 30, y: 12)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { shown = $0 }
            .overlay { ForEach(PaletteEdge.allCases, id: \.self) { handle($0, place, in: window) } }
            .padding(.leading, place.minX).padding(.top, place.minY).padding(.bottom, PalettePlace.margin)
            .accessibilityElement(children: .contain).accessibilityLabel("Command Palette").accessibilityAddTraits(.isModal)
        }
        .frame(width: window.width, height: window.height, alignment: .topLeading)
        // The place counts from the left in every language.
        .environment(\.layoutDirection, .leftToRight)
        .onExitCommand { close() }
        .onAppear {
            // The text of a field is edited by a view that all fields share.
            let responder = session.window?.firstResponder
            before = (responder as? NSText)?.delegate as? NSResponder ?? responder
            commands = PaletteSearch.commands()
            focused = true
        }
        .task(id: "\(session.revision) " + text) {
            chosen = nil
            guard !PaletteSearch.words(text).isEmpty else { files = []; return }
            // Wait for the next letter.
            try? await Task.sleep(for: .milliseconds(60))
            guard !Task.isCancelled else { return }
            await PaletteSearch.files(text, in: session) { files = $0 }
        }
    }

    // The handles are mostly outside the palette, so they don't cover the scroll bar. A double-click brings back the first size and place.
    private func handle(_ edge: PaletteEdge, _ place: CGRect, in window: CGSize) -> some View {
        let corner = edge.down && edge.across != 0
        return Color.black.opacity(0.001)
            .frame(width: corner ? 20 : edge.across == 0 ? nil : 10, height: corner ? 20 : edge.across == 0 ? 10 : nil)
            .contentShape(.rect).pointerStyle(.frameResize(position: edge.position))
            .onTapGesture(count: 2) { let first = PalettePlace.standard; (width, height, x, top) = (first.width, first.height, first.x, first.top) }
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { value in
                    let from = start ?? CGRect(x: place.minX, y: place.minY, width: place.width, height: shown)
                    start = from
                    if edge.down { changesHeight = true }
                    dragged = PalettePlace.resize(from, edge, by: value.translation, in: window)
                }
                .onEnded { _ in
                    if let dragged {
                        width = dragged.width
                        if edge.down { height = dragged.height }
                    }
                    keepPlace(in: window)
                })
            .padding(edge.across == 0 ? .horizontal : .bottom, corner ? 0 : 20)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: edge.alignment).padding(-8).accessibilityHidden(true)
    }

    // The top row moves the palette, except where there is text to select.
    private func grip(_ place: CGRect, in window: CGSize, over text: String = "") -> some View {
        PaletteGrip(text: text, fromRight: direction == .rightToLeft) { distance in
            let from = start ?? CGRect(x: place.minX, y: place.minY, width: place.width, height: height > 0 ? place.height : max(shown, PalettePlace.minimum.height))
            start = from
            dragged = PalettePlace.inside(from.offsetBy(dx: distance.width, dy: distance.height), window)
        } ended: { keepPlace(in: window) } clicked: {
            focused = true
            DispatchQueue.main.async { (session.window?.firstResponder as? NSTextView)?.moveToEndOfDocument(nil) }
        }.accessibilityHidden(true)
    }

    private func keepPlace(in window: CGSize) {
        if let dragged { (x, top) = (dragged.midX - window.width / 2, dragged.minY) }
        (start, dragged, changesHeight) = (nil, nil, false)
    }

    private func move(_ step: Int, _ items: [PaletteSearch.Item], _ current: String?) {
        guard let index = items.firstIndex(where: { $0.id == current }) else { return }
        chosen = items[min(max(index + step, 0), items.count - 1)].id
    }

    private func close() {
        session.showsPalette = false
        if let window = session.window, let view = before as? NSView, view.window === window { DispatchQueue.main.async { window.makeFirstResponder(view) } }
    }

    private func runCurrent(_ items: [PaletteSearch.Item], _ current: String?) {
        if let item = items.first(where: { $0.id == current }) { run(item) }
    }

    private func run(_ item: PaletteSearch.Item) {
        close()
        // The menus first get back to the window behind the palette.
        DispatchQueue.main.async { item.run() }
    }
}

// Tells a drag from a click. A text field takes both for itself, so this lies on top of its empty part.
struct PaletteGrip: NSViewRepresentable {
    var text = ""
    var fromRight = false
    let moved: (CGSize) -> Void
    let ended: () -> Void
    let clicked: () -> Void

    func makeNSView(context: Context) -> Grip { Grip() }
    func updateNSView(_ view: Grip, context: Context) { view.grip = self }

    final class Grip: NSView {
        var grip: PaletteGrip?
        private var start: NSPoint?
        private var moving = false

        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        // The point is in the view around this one.
        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let grip, super.hitTest(point) != nil else { return nil }
            guard !grip.text.isEmpty else { return self }
            let x = convert(point, from: superview).x, width = (grip.text as NSString).size(withAttributes: [.font: NSFont.preferredFont(forTextStyle: .title3)]).width + 8
            return (grip.fromRight ? bounds.width - x : x) <= width ? nil : self
        }

        override func mouseDown(with event: NSEvent) { (start, moving) = (event.locationInWindow, false) }

        override func mouseDragged(with event: NSEvent) {
            guard let start else { return }
            let distance = CGSize(width: event.locationInWindow.x - start.x, height: start.y - event.locationInWindow.y)
            if !moving, hypot(distance.width, distance.height) < 3 { return }
            moving = true
            grip?.moved(distance)
        }

        override func mouseUp(with event: NSEvent) {
            guard start != nil else { return }
            if moving { grip?.ended() } else { grip?.clicked() }
            (start, moving) = (nil, false)
        }
    }
}

private struct PaletteRow: View {
    let item: PaletteSearch.Item
    let chosen: Bool
    let run: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: run) {
            HStack(spacing: 10) {
                Group {
                    if let image = item.image { Image(nsImage: image).resizable().scaledToFit() } else { Image(systemName: item.icon).foregroundStyle(chosen ? .white : .secondary) }
                }.frame(width: 20, height: 20)
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.title).lineLimit(1).truncationMode(.middle)
                    if !item.detail.isEmpty { Text(item.detail).font(.caption).foregroundStyle(chosen ? .white.opacity(0.8) : .secondary).lineLimit(1).truncationMode(.middle) }
                }
                Spacer(minLength: 12)
                Text(item.kind == .file ? Format.size(item.size) : item.keys).monospacedDigit().foregroundStyle(chosen ? .white.opacity(0.8) : .secondary)
            }
            .foregroundStyle(chosen ? .white : .primary).padding(.horizontal, 10).frame(height: 40)
            .background(chosen ? AnyShapeStyle(.tint) : hovering ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 12)).contentShape(.rect)
        }
        .buttonStyle(.plain).onHover { hovering = $0 }.accessibilityAddTraits(chosen ? .isSelected : [])
    }
}
