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
        let live = session.tree?.imported == false && !real.isEmpty
        add("Open", enabled: live) { session.open() }
        add("Quick Look", enabled: live) { session.preview() }
        add("Show in Finder", enabled: live) { session.reveal() }
        add("Open in Terminal", enabled: live) { session.openTerminal() }
        add("Copy Path", enabled: !real.isEmpty) { session.copyPaths() }
        menu.addItem(.separator())
        if graph || session.pane == .files {
            add("Zoom In", enabled: !session.selection.isEmpty) { session.zoomIn() }
            add("Zoom Out", enabled: session.zoom != nil) { session.zoomOut() }
            add("Select Parent", enabled: session.selection.first?.parent != nil) { session.selectParent() }
        }
        if session.pane != .files, let node = session.selection.first {
            add("Show in All Files") { session.select(node); session.pane = .files }
        }
        menu.addItem(.separator())
        if live, real.count == 1, let node = real.first, !node.isLeaf {
            add("Scan in New Window") { Router.shared.scan([node.path], newWindow: true) }
        }
        add("Refresh", enabled: session.canChange && live) { session.refresh(real) }
        add("Exclude from Scans", enabled: session.canChange && live) { session.exclude() }
        menu.addItem(.separator())
        if session.pane == .duplicates {
            add("Share Storage with Clones…", enabled: session.canChange) { session.shareDuplicates() }
        }
        add("Move to Trash…", enabled: !removable.isEmpty) { session.trash() }
        add("Delete Immediately…", enabled: !removable.isEmpty) { session.delete() }
        let more = submenu("More Cleanups")
        add("Move To…", to: more, enabled: !removable.isEmpty) { session.move() }
        add("Empty Folder…", to: more, enabled: removable.contains { !$0.isLeaf }) { session.emptyFolder() }
        add("Remove Empty Folders…", to: more, enabled: session.canChange && real.contains { !$0.isLeaf }) { session.removeEmptyFolders() }
        add("Remove Download Warning…", to: more, enabled: !removable.isEmpty) { session.removeQuarantine() }
        add("Set Dates…", to: more, enabled: !removable.isEmpty) { session.sheet = .dates }
        let custom = CustomCleanup.load().filter { !$0.command.isEmpty }
        if !custom.isEmpty {
            more.addItem(.separator())
            for item in custom { add(item.title, to: more, enabled: removable.contains(where: item.accepts)) { session.run(item) } }
        }
    }
}
