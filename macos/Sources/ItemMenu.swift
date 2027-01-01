import AppKit

// The context menu for lists and graphs. macOS 27 menus only show images where they help, so these items have none.
@MainActor
enum ItemMenu {
    private final class Action: NSObject {
        let body: () -> Void
        init(_ body: @escaping () -> Void) { self.body = body }
        @objc func run() { body() }
    }

    static func fill(_ menu: NSMenu, _ session: Session, graph: Bool = false) {
        menu.removeAllItems()
        menu.autoenablesItems = false
        func add(_ title: String, to target: NSMenu? = nil, enabled: Bool = true, _ body: @escaping () -> Void) {
            let action = Action(body)
            let item = NSMenuItem(title: title, action: #selector(Action.run), keyEquivalent: "")
            item.target = action
            item.representedObject = action
            item.isEnabled = enabled
            (target ?? menu).addItem(item)
        }
        func submenu(_ title: String) -> NSMenu {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: ""), child = NSMenu(title: title)
            child.autoenablesItems = false
            item.submenu = child
            menu.addItem(item)
            return child
        }
        let real = session.real, removable = session.removable
        let live = session.tree?.isLocal == true && !real.isEmpty
        add(String(localized: "Open"), enabled: live) { session.open() }
        add(String(localized: "Quick Look"), enabled: live) { session.preview() }
        add(String(localized: "Show in Finder"), enabled: live) { session.reveal() }
        add(String(localized: "Open in Terminal"), enabled: live) { session.openTerminal() }
        add(String(localized: "Copy Path"), enabled: !real.isEmpty) { session.copyPaths() }
        add(String(localized: "What Is This?"), enabled: live && real.count == 1) { session.explain() }
        menu.addItem(.separator())
        if graph || session.pane == .files {
            add(String(localized: "Zoom In"), enabled: !session.selection.isEmpty) { session.zoomIn() }
            add(String(localized: "Zoom Out"), enabled: session.zoom != nil) { session.zoomOut() }
            add(String(localized: "Select Parent"), enabled: session.selection.first?.parent != nil) { session.selectParent() }
        }
        if session.pane != .files, let node = session.selection.first {
            add(String(localized: "Show in All Files")) { session.select(node); session.pane = .files }
        }
        menu.addItem(.separator())
        if live, real.count == 1, let node = real.first, !node.isLeaf {
            add(String(localized: "Open in New Tab"), enabled: session.openable === node) { session.openSeparately(node, tab: true) }
            add(String(localized: "Open in New Window"), enabled: session.openable === node) { session.openSeparately(node, tab: false) }
        }
        add(String(localized: "Scan Again"), enabled: session.canChange && live) { session.refresh(real) }
        let taggable = session.tree?.isLocal == true ? session.editable : []
        if !taggable.isEmpty {
            let child = submenu(String(localized: "Finder Tags")), read = taggable.prefix(200).map { FinderTags.read($0.path) }
            let used = Set(read.joined()).subtracting(FinderTags.favorites).sorted { $0.name < $1.name }
            for tag in FinderTags.favorites + used {
                let count = read.count { $0.contains { $0.name == tag.name } }
                add(tag.name, to: child) { session.setTag(tag.name, count < read.count) }
                child.items.last?.image = FinderTags.image(tag)
                child.items.last?.state = count == 0 ? .off : count == read.count ? .on : .mixed
            }
            child.addItem(.separator())
            add(String(localized: "New Tag…"), to: child) { if let name = SavedSearches.askName("", title: String(localized: "Name of the tag")) { session.setTag(name, true) } }
        }
        add(String(localized: "Exclude from Scans"), enabled: session.canChange && live) { session.exclude() }
        let folders = session.protectable.map(\.path), known = ProtectedFolders.list()
        if !folders.isEmpty {
            let isProtected = folders.allSatisfy(known.contains)
            add(isProtected ? String(localized: "Stop Protecting") : String(localized: "Protect Folder")) { session.setProtected(!isProtected) }
        }
        menu.addItem(.separator())
        if session.pane == .duplicates, session.compared == .files {
            add(String(localized: "Share Storage with Clones…"), enabled: session.canChange) { session.shareDuplicates() }
        }
        add(String(localized: "Move to Trash…"), enabled: !removable.isEmpty) { session.trash() }
        add(String(localized: "Delete Immediately…"), enabled: !removable.isEmpty) { session.delete() }
        add(String(localized: "Add to Deletion Queue"), enabled: !removable.isEmpty) { session.addToQueue() }
        let more = submenu(String(localized: "More Cleanups"))
        add(String(localized: "Move To…"), to: more, enabled: !removable.isEmpty) { session.move() }
        add(String(localized: "Empty Folder…"), to: more, enabled: removable.contains { !$0.isLeaf }) { session.emptyFolder() }
        add(String(localized: "Remove Empty Folders…"), to: more, enabled: session.canChange && real.contains { !$0.isLeaf }) { session.removeEmptyFolders() }
        add(String(localized: "Remove Download Warning…"), to: more, enabled: !removable.isEmpty) { session.removeQuarantine() }
        add(String(localized: "Set Dates…"), to: more, enabled: !removable.isEmpty) { session.sheet = .dates }
        let custom = CustomCleanup.load().filter { !$0.command.isEmpty }
        if !custom.isEmpty {
            more.addItem(.separator())
            for item in custom { add(item.title, to: more, enabled: removable.contains(where: item.accepts)) { session.run(item) } }
        }
    }
}
