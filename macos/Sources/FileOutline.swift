import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
enum Icons {
    private static var cache = [String: NSImage]()
    static func image(_ node: Node) -> NSImage {
        let suffix = Node.fileExtension(node.name)
        let key: String
        switch node.kind {
        case .volume, .computer: key = "volume:" + node.name
        case .free: key = "free"
        case .unknown: key = "unknown"
        // Apps have their own icon. Other packages and folders share one for each extension.
        case .folder: key = suffix == "app" ? "app:" + node.path : "folder:" + (suffix.isEmpty ? "" : suffix)
        case .file: key = "file:" + suffix
        }
        if let image = cache[key] { return image }
        let image: NSImage
        switch node.kind {
        case .volume: image = NSWorkspace.shared.icon(forFile: node.name)
        case .computer: image = NSImage(systemSymbolName: "macbook", accessibilityDescription: nil)!
        case .free: image = NSImage(systemSymbolName: "circle.dashed", accessibilityDescription: nil)!
        case .unknown: image = NSImage(systemSymbolName: "questionmark.circle", accessibilityDescription: nil)!
        case .folder where suffix == "app": image = NSWorkspace.shared.icon(forFile: node.path)
        case .folder:
            let type = suffix.isEmpty ? nil : UTType(filenameExtension: suffix, conformingTo: .package)
            image = NSWorkspace.shared.icon(for: type.flatMap { $0.isDynamic ? nil : $0 } ?? .folder)
        case .file: image = NSWorkspace.shared.icon(for: UTType(filenameExtension: suffix) ?? .data)
        }
        if cache.count > 4000 { cache.removeAll() }
        cache[key] = image
        return image
    }
}

enum Column: String, CaseIterable {
    case name = "Name", share = "Share", percent = "%", physical = "Size on Disk", logical = "File Size", items = "Items", files = "Files"
    case folders = "Folders", modified = "Last Change", owner = "Owner", permissions = "Permissions", finding = "Finding", path = "Location"

    var width: CGFloat {
        switch self {
        case .name: 250
        case .share: 90
        case .percent: 58
        case .physical, .logical: 86
        case .items, .files, .folders: 66
        case .modified: 160
        case .owner: 90
        case .permissions: 96
        case .finding: 190
        case .path: 340
        }
    }
    var trailing: Bool { [.percent, .physical, .logical, .items, .files, .folders].contains(self) }
}

struct FileOutline: NSViewRepresentable {
    enum Content {
        case tree(Node), list([Node]), groups([DuplicateGroup])
    }
    let session: Session
    let content: Content
    let pane: Pane
    // These trigger updates.
    let revision: Int
    let selection: [Node]

    init(session: Session, content: Content, pane: Pane) {
        self.session = session
        self.content = content
        self.pane = pane
        revision = session.revision
        selection = session.selection
    }

    private var columns: (all: [Column], hidden: Set<Column>) {
        switch content {
        case .tree: ([.name, .share, .percent, .physical, .logical, .items, .files, .folders, .modified, .owner, .permissions], [.files, .folders, .owner, .permissions])
        case .list where pane == .permissions: ([.name, .finding, .permissions, .owner, .physical, .modified, .path], [.modified])
        case .list: ([.name, .physical, .logical, .modified, .owner, .permissions, .path], [.owner, .permissions])
        case .groups: ([.name, .physical, .logical, .modified, .owner, .path], [.owner])
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(session) }

    func makeNSView(context: Context) -> NSScrollView {
        let outline = Outline()
        outline.session = session
        let (all, hidden) = columns
        for column in all {
            let item = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(column.rawValue))
            item.title = column.rawValue
            item.width = column.width
            item.minWidth = column == .name ? 160 : 44
            item.isHidden = hidden.contains(column)
            item.headerCell.alignment = column.trailing ? .right : .left
            item.sortDescriptorPrototype = NSSortDescriptor(key: column.rawValue, ascending: [.name, .path, .owner].contains(column))
            outline.addTableColumn(item)
        }
        outline.outlineTableColumn = outline.tableColumns[0]
        outline.autoresizesOutlineColumn = false
        outline.autosaveName = "Columns " + pane.rawValue
        outline.autosaveTableColumns = true
        outline.style = .inset
        outline.rowSizeStyle = .custom
        outline.rowHeight = 24
        outline.usesAlternatingRowBackgroundColors = false
        outline.allowsMultipleSelection = true
        outline.columnAutoresizingStyle = .noColumnAutoresizing
        outline.setDraggingSourceOperationMask([.copy, .link], forLocal: false)
        outline.setAccessibilityLabel(pane.rawValue)
        context.coordinator.outline = outline
        outline.dataSource = context.coordinator
        outline.delegate = context.coordinator
        outline.target = context.coordinator
        outline.doubleAction = #selector(Coordinator.doubleClick)
        let menu = NSMenu()
        menu.delegate = context.coordinator
        outline.menu = menu
        let header = NSMenu()
        header.delegate = context.coordinator
        outline.headerView?.menu = header
        context.coordinator.headerMenu = header

        let scroll = NSScrollView()
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        outline.backgroundColor = .clear
        return scroll
    }

    func updateNSView(_ view: NSScrollView, context: Context) { context.coordinator.update(content, revision, selection) }

    static func dismantleNSView(_ view: NSScrollView, coordinator: Coordinator) { coordinator.clear() }

    final class Outline: NSOutlineView {
        weak var session: Session?
        override func keyDown(with event: NSEvent) {
            if event.charactersIgnoringModifiers == " " { session?.preview() } else { super.keyDown(with: event) }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
        let session: Session
        weak var outline: Outline?
        var headerMenu: NSMenu?
        private var roots = [AnyObject]()
        private var revision = -1
        private var shown: Node?
        private var sorted = [ObjectIdentifier: [AnyObject]]()
        private var expanded = Set<String>()
        private var updating = false
        private var isTree = false

        init(_ session: Session) { self.session = session }

        func clear() {
            roots = []
            sorted = [:]
            outline?.dataSource = nil
            outline?.delegate = nil
            outline?.reloadData()
        }

        func update(_ content: Content, _ revision: Int, _ selection: [Node]) {
            guard let outline else { return }
            updating = true
            defer { updating = false }
            if self.revision != revision {
                self.revision = revision
                switch content {
                case .tree(let root):
                    isTree = true
                    if shown?.path != root.path { expanded = [root.path] }
                    shown = root
                    roots = [root]
                case .list(let nodes): roots = nodes
                case .groups(let groups): roots = groups
                }
                sorted = [:]
                outline.reloadData()
                if isTree { restore(roots[0] as! Node) }
                // Show the files of each group, unless expanding them would take long.
                if case .groups(let groups) = content, groups.count <= 1000 { groups.forEach { outline.expandItem($0) } }
            }
            let current = Set(outline.selectedRowIndexes.compactMap { (outline.item(atRow: $0) as? Node).map(ObjectIdentifier.init) })
            if current != Set(selection.map(ObjectIdentifier.init)) {
                if isTree { for node in selection.prefix(50) { reveal(node) } }
                let rows = IndexSet(selection.prefix(5000).map { outline.row(forItem: $0) }.filter { $0 >= 0 })
                outline.selectRowIndexes(rows, byExtendingSelection: false)
                if let row = rows.first { outline.scrollRowToVisible(row) }
            }
        }

        private func restore(_ node: Node) {
            guard expanded.contains(node.path) else { return }
            outline?.expandItem(node)
            for child in node.children where !child.isLeaf && expanded.count > 1 { restore(child) }
        }

        private func reveal(_ node: Node) {
            var parents = [Node]()
            var parent = node.parent
            while let current = parent { parents.append(current); parent = current.parent }
            for item in parents.reversed() where outline?.isItemExpanded(item) == false {
                outline?.expandItem(item)
                expanded.insert(item.path)
            }
        }

        // MARK: Data

        private func children(_ item: Any?) -> [AnyObject] {
            let id = item.map { ObjectIdentifier($0 as AnyObject) } ?? ObjectIdentifier(self)
            if let list = sorted[id] { return list }
            let source: [AnyObject] = switch item {
            case nil: roots
            case let node as Node: node.children
            case let group as DuplicateGroup: group.files
            default: []
            }
            let list = sort(source)
            sorted[id] = list
            return list
        }

        private func sort(_ items: [AnyObject]) -> [AnyObject] {
            guard let descriptor = outline?.sortDescriptors.first, let key = descriptor.key.flatMap(Column.init), items.count > 1 else { return items }
            let up = descriptor.ascending
            func order<T: Comparable>(_ value: (Node) -> T, _ group: (DuplicateGroup) -> T) -> [AnyObject] {
                items.map { item in (item, (item as? Node).map(value) ?? group(item as! DuplicateGroup)) }
                    .sorted { up ? $0.1 < $1.1 : $0.1 > $1.1 }.map(\.0)
            }
            switch key {
            case .name:
                return items.sorted {
                    let result = name($0).localizedStandardCompare(name($1))
                    return up ? result == .orderedAscending : result == .orderedDescending
                }
            case .path: return order({ $0.parent?.path ?? "" }, { $0.files[0].path })
            case .share, .percent: return order({ $0.size(session.tree?.useLogical ?? false) }, { $0.reclaimable })
            case .physical: return order({ $0.physical }, { $0.physical })
            case .logical: return order({ $0.logical }, { $0.size * Int64($0.files.count) })
            case .items: return order({ $0.items }, { $0.files.count })
            case .files: return order({ Int($0.files) }, { $0.files.count })
            case .folders: return order({ Int($0.folders) }, { _ in 0 })
            case .modified: return order({ $0.modified }, { $0.files[0].modified })
            case .owner: return order({ Owners.name($0.owner) }, { _ in "" })
            case .permissions: return order({ $0.mode }, { _ in 0 })
            case .finding: return order({ Permissions.reason($0) ?? "" }, { _ in "" })
            }
        }

        private func name(_ item: AnyObject) -> String { (item as? Node)?.displayName ?? (item as? DuplicateGroup)?.files.first?.name ?? "" }

        func outlineView(_ view: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { children(item).count }
        func outlineView(_ view: NSOutlineView, child index: Int, ofItem item: Any?) -> Any { children(item)[index] }
        func outlineView(_ view: NSOutlineView, isItemExpandable item: Any) -> Bool { item is DuplicateGroup || isTree && (item as? Node)?.children.isEmpty == false }

        func outlineView(_ view: NSOutlineView, sortDescriptorsDidChange old: [NSSortDescriptor]) {
            updating = true
            sorted = [:]
            view.reloadData()
            updating = false
            // Reloading keeps rows expanded but can lose the selection.
            let rows = IndexSet(session.selection.prefix(5000).map { view.row(forItem: $0) }.filter { $0 >= 0 })
            view.selectRowIndexes(rows, byExtendingSelection: false)
        }

        func outlineView(_ view: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
            guard let node = item as? Node, node.isReal, session.tree?.imported == false else { return nil }
            return node.url as NSURL
        }

        // MARK: Rows

        func outlineView(_ view: NSOutlineView, viewFor column: NSTableColumn?, item: Any) -> NSView? {
            guard let column, let kind = Column(rawValue: column.identifier.rawValue) else { return nil }
            let node = item as? Node, group = item as? DuplicateGroup
            if kind == .share {
                let cell = view.makeView(withIdentifier: column.identifier, owner: nil) as? BarCell ?? BarCell()
                cell.identifier = column.identifier
                cell.fraction = node.map(share) ?? 0
                cell.muted = node?.isReal == false
                return cell
            }
            let cell = view.makeView(withIdentifier: column.identifier, owner: nil) as? TextCell ?? TextCell(kind)
            cell.identifier = column.identifier
            cell.toolTip = nil
            var text = ""
            var secondary = kind != .name && kind != .physical
            if let node {
                switch kind {
                case .name:
                    text = node.displayName
                    cell.imageView?.image = Icons.image(node)
                    secondary = !node.isReal || node.flags.contains(.hidden)
                    cell.badge(node)
                case .percent: text = share(node).formatted(.percent.precision(.fractionLength(1)))
                case .physical: text = Format.size(node.physical)
                case .logical: text = Format.size(node.logical)
                case .items: text = node.isLeaf ? "" : node.items.formatted()
                case .files: text = node.isLeaf ? "" : node.files.formatted()
                case .folders: text = node.isLeaf ? "" : node.folders.formatted()
                case .modified: text = Format.date(node.modified)
                case .owner: text = node.isReal ? Owners.name(node.owner) : ""
                case .permissions: text = node.isReal ? Permissions.text(node) : ""
                case .finding: text = Permissions.reason(node) ?? ""
                case .path:
                    text = node.parent?.path ?? ""
                    cell.toolTip = text
                case .share: break
                }
            } else if let group {
                switch kind {
                case .name:
                    text = "\(group.files.count) × \(group.files.first?.name ?? "")"
                    cell.imageView?.image = NSImage(systemSymbolName: "square.on.square", accessibilityDescription: "Duplicates")
                    cell.toolTip = "SHA-256 \(group.hash)"
                    cell.badge(nil)
                case .physical: text = Format.size(group.physical)
                case .logical: text = Format.size(group.size * Int64(group.files.count))
                case .path: text = group.reclaimable > 0 ? "\(Format.size(group.reclaimable)) can be freed" : "Already share their storage"
                default: break
                }
            }
            cell.textField?.stringValue = text
            cell.textField?.textColor = secondary ? .secondaryLabelColor : .labelColor
            return cell
        }

        private func share(_ node: Node) -> Double {
            let logical = session.tree?.useLogical ?? false
            guard let parent = node.parent, parent.size(logical) > 0 else { return node.parent == nil ? 1 : 0 }
            return Double(node.size(logical)) / Double(parent.size(logical))
        }

        func outlineViewSelectionDidChange(_ notification: Notification) {
            guard !updating, let outline else { return }
            let nodes = outline.selectedRowIndexes.flatMap { row -> [Node] in
                let item = outline.item(atRow: row)
                return (item as? Node).map { [$0] } ?? []
            }
            if nodes.map(ObjectIdentifier.init) != session.selection.map(ObjectIdentifier.init) { session.selection = nodes }
        }

        func outlineViewItemDidExpand(_ notification: Notification) {
            if !updating, let node = notification.userInfo?["NSObject"] as? Node { expanded.insert(node.path) }
        }

        func outlineViewItemDidCollapse(_ notification: Notification) {
            if !updating, let node = notification.userInfo?["NSObject"] as? Node { expanded.remove(node.path) }
        }

        @objc func doubleClick() {
            guard let outline, outline.clickedRow >= 0, let item = outline.item(atRow: outline.clickedRow) else { return }
            if outline.isExpandable(item) {
                if outline.isItemExpanded(item) { outline.animator().collapseItem(item) } else { outline.animator().expandItem(item) }
            } else { session.preview() }
        }

        // MARK: Menus

        func menuNeedsUpdate(_ menu: NSMenu) {
            guard let outline else { return }
            if menu === headerMenu {
                menu.removeAllItems()
                for column in outline.tableColumns.dropFirst() {
                    let item = NSMenuItem(title: column.title, action: #selector(toggle), keyEquivalent: "")
                    item.target = self
                    item.representedObject = column
                    item.state = column.isHidden ? .off : .on
                    menu.addItem(item)
                }
                return
            }
            // Right-clicking outside the selection selects that row, like Finder.
            if outline.clickedRow >= 0, !outline.selectedRowIndexes.contains(outline.clickedRow) {
                outline.selectRowIndexes([outline.clickedRow], byExtendingSelection: false)
            }
            ItemMenu.fill(menu, session)
        }

        @objc private func toggle(_ item: NSMenuItem) {
            (item.representedObject as? NSTableColumn)?.isHidden.toggle()
        }
    }
}

private final class TextCell: NSTableCellView {
    private let status = NSImageView()

    init(_ column: Column) {
        super.init(frame: .zero)
        let label = NSTextField(labelWithString: "")
        label.lineBreakMode = column == .path || column == .name ? .byTruncatingMiddle : .byTruncatingTail
        label.font = column == .permissions ? .monospacedSystemFont(ofSize: 11, weight: .regular) : column.trailing ? .monospacedDigitSystemFont(ofSize: 13, weight: .regular) : .systemFont(ofSize: 13)
        label.alignment = column.trailing ? .right : .left
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addSubview(label)
        textField = label
        var leading = leadingAnchor.constraint(equalTo: label.leadingAnchor, constant: -2)
        var trailing = label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2)
        if column == .name {
            let image = NSImageView()
            image.translatesAutoresizingMaskIntoConstraints = false
            status.translatesAutoresizingMaskIntoConstraints = false
            status.contentTintColor = .tertiaryLabelColor
            status.symbolConfiguration = .init(pointSize: 11, weight: .medium)
            addSubview(image)
            addSubview(status)
            imageView = image
            NSLayoutConstraint.activate([
                image.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2), image.centerYAnchor.constraint(equalTo: centerYAnchor),
                image.widthAnchor.constraint(equalToConstant: 16), image.heightAnchor.constraint(equalToConstant: 16),
                status.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2), status.centerYAnchor.constraint(equalTo: centerYAnchor)
            ])
            leading = label.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 6)
            trailing = label.trailingAnchor.constraint(lessThanOrEqualTo: status.leadingAnchor, constant: -4)
        }
        NSLayoutConstraint.activate([leading, trailing, label.centerYAnchor.constraint(equalTo: centerYAnchor)])
    }

    required init?(coder: NSCoder) { nil }

    func badge(_ node: Node?) {
        let info: (String, String)? = if let node {
            if node.flags.contains(.unreadable) { ("lock.fill", "MacDirStat can’t read this item") }
            else if node.flags.contains(.cloudOnly) { ("icloud.and.arrow.down", "Only in the cloud") }
            else if node.flags.contains(.skippedMount) { ("externaldrive", "Another volume. Scan it separately.") }
            else if node.flags.contains(.sharedLink) { ("link", "Hard link. Its size is counted at another path.") }
            else if node.flags.contains(.hardlink) { ("link", "Hard link") }
            else if node.flags.contains(.symlink) { ("arrow.turn.up.right", "Symbolic link") }
            else { nil }
        } else { nil }
        status.image = info.flatMap { NSImage(systemSymbolName: $0.0, accessibilityDescription: $0.1) }
        status.toolTip = info?.1
    }
}

// The share of the parent folder.
private final class BarCell: NSTableCellView {
    var fraction = 0.0 { didSet { needsDisplay = true; setAccessibilityLabel(fraction.formatted(.percent.precision(.fractionLength(1)))) } }
    var muted = false { didSet { needsDisplay = true } }

    override var backgroundStyle: NSView.BackgroundStyle { didSet { needsDisplay = true } }

    override func draw(_ dirty: NSRect) {
        let track = NSRect(x: 2, y: bounds.midY - 3.5, width: bounds.width - 8, height: 7)
        guard track.width > 8 else { return }
        let selected = backgroundStyle == .emphasized
        (selected ? NSColor.white.withAlphaComponent(0.25) : NSColor.quaternaryLabelColor).setFill()
        NSBezierPath(roundedRect: track, xRadius: 3.5, yRadius: 3.5).fill()
        guard fraction > 0 else { return }
        var bar = track
        bar.size.width = max(7, track.width * min(1, fraction))
        (selected ? NSColor.white : muted ? NSColor.tertiaryLabelColor : NSColor.controlAccentColor).setFill()
        NSBezierPath(roundedRect: bar, xRadius: 3.5, yRadius: 3.5).fill()
    }
}

enum UTTypeName {
    static func text(_ name: String) -> String {
        UTType(filenameExtension: Node.fileExtension(name))?.localizedDescription ?? "File"
    }
}
