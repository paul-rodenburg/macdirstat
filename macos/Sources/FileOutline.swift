import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
enum Icons {
    private static var cache = [String: NSImage]()
    static func image(path: String, folder: Bool) -> NSImage {
        let node = Node.make(path, folder ? .folder : .file)
        return image(node)
    }

    static func image(_ node: Node) -> NSImage {
        if node.kind == .volume, node.name.contains("://") {
            return NSImage(systemSymbolName: node.name.hasPrefix("mtp://") ? "cable.connector" : node.name.hasPrefix("sftp://") ? "server.rack" : "cloud", accessibilityDescription: nil)!
        }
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
        case .folder where suffix == "app" && node.path.hasPrefix("/"): image = NSWorkspace.shared.icon(forFile: node.path)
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
    case folders = "Folders", modified = "Last Change", owner = "Owner", permissions = "Permissions", finding = "Finding", path = "Location", opened = "Last Used"

    var width: CGFloat {
        switch self {
        case .name: 250
        case .share: 90
        case .percent: 58
        case .physical, .logical: 86
        case .items, .files, .folders: 66
        case .modified, .opened: 160
        case .owner: 90
        case .permissions: 96
        case .finding: 190
        case .path: 340
        }
    }
    // Appears when the pointer rests on the title of the column.
    var help: String {
        switch self {
        case .name: String(localized: "The name of the file or folder.")
        case .share, .percent: String(localized: "How much of the folder above it this item takes up.")
        case .physical: String(localized: "The space this really takes up on the disk. It differs from the file size because disks store files in fixed blocks, and because compressed files, shared copies and files that are only in the cloud use less space.")
        case .logical: String(localized: "How much data the file contains. This is about what you send or copy to another disk, not what you get back when you delete it.")
        case .items: String(localized: "The number of files and folders inside this folder, including everything in its subfolders.")
        case .files: String(localized: "The number of files inside this folder, including those in its subfolders.")
        case .folders: String(localized: "The number of folders inside this folder, including those in its subfolders.")
        case .modified: String(localized: "When the contents of the file last changed. For a folder, this is when something directly inside it was added, removed or renamed.")
        case .owner: String(localized: "The user account that this item belongs to.")
        case .permissions: String(localized: "Who may read (r), change (w) or open (x) this item: first the owner, then the group, then everyone else.")
        case .finding: String(localized: "Why the permissions of this item need attention.")
        case .path: String(localized: "The folder that contains this item.")
        case .opened: String(localized: "When someone last opened or changed this file, as far as macOS knows.")
        }
    }
    var trailing: Bool { [.percent, .physical, .logical, .items, .files, .folders].contains(self) }
}

// SwiftUI tables can’t explain their columns, so this gives the texts to the table that it lies behind.
struct ColumnHelp: NSViewRepresentable {
    let texts: [String]

    func makeNSView(context: Context) -> Finder { Finder() }
    func updateNSView(_ view: Finder, context: Context) {
        view.texts = texts
        view.apply()
    }

    final class Finder: NSView {
        var texts = [String]()

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
        }

        // The table can be added a moment after this view.
        func apply(tries: Int = 10) {
            guard window != nil, tries > 0 else { return }
            var parent = superview
            while let current = parent {
                if let table = table(current) {
                    for (column, text) in zip(table.tableColumns, texts) { column.headerToolTip = text }
                    return
                }
                parent = current.superview
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.apply(tries: tries - 1) }
        }

        // Tables have as many columns as there are texts. The sidebar is a table too.
        private func table(_ view: NSView) -> NSTableView? {
            if let table = view as? NSTableView { return table.numberOfColumns == texts.count ? table : nil }
            for child in view.subviews { if let found = table(child) { return found } }
            return nil
        }
    }
}

struct FileOutline: View {
    let session: Session
    let content: OutlineView.Content
    let pane: Pane
    var thumbnails = false

    // An existing list doesn’t rearrange its columns when the reading direction changes.
    var body: some View { OutlineView(session: session, content: content, pane: pane, thumbnails: thumbnails).id(Localization.shared.state.rightToLeft) }
}

struct OutlineView: NSViewRepresentable {
    enum Content {
        case tree(Node), list([Node]), groups([DuplicateGroup])
    }
    let session: Session
    let content: Content
    let pane: Pane
    // These trigger updates.
    let revision: Int
    let selection: [Node]
    let marks: Int
    let language: String
    let thumbnails: Bool

    init(session: Session, content: Content, pane: Pane, thumbnails: Bool = false) {
        self.thumbnails = thumbnails
        self.session = session
        self.content = content
        self.pane = pane
        revision = session.revision
        selection = session.selection
        marks = DeletionQueue.shared.revision + TagCache.shared.revision
        language = Localization.shared.state.code
    }

    private var columns: (all: [Column], hidden: Set<Column>) {
        switch content {
        case .tree: ([.name, .share, .percent, .physical, .logical, .items, .files, .folders, .modified, .owner, .permissions], [.files, .folders, .owner, .permissions])
        case .list where pane == .unused: ([.name, .physical, .opened, .modified, .path], [.modified])
        case .list where pane == .permissions: ([.name, .finding, .permissions, .owner, .physical, .modified, .path], [.modified])
        case .list: ([.name, .physical, .logical, .modified, .owner, .permissions, .path], [.owner, .permissions])
        case .groups: ([.name, .physical, .logical, .modified, .owner, .path], [.owner])
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(session, thumbnails) }

    func makeNSView(context: Context) -> NSScrollView {
        let outline = Outline()
        let rightToLeft = Localization.shared.state.rightToLeft
        // The columns take their order from this when they are added.
        outline.userInterfaceLayoutDirection = rightToLeft ? .rightToLeft : .leftToRight
        outline.session = session
        let (all, hidden) = columns
        for column in all {
            if session.tree?.isRemote == true, [.physical, .owner, .permissions].contains(column) { continue }
            let item = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(column.rawValue))
            item.title = Localization.text(column.rawValue)
            item.headerToolTip = column.help
            // Titles are longer in some languages.
            item.width = max(column.width, item.headerCell.cellSize.width + 14)
            item.minWidth = column == .name ? 160 : 44
            item.isHidden = hidden.contains(column)
            item.headerCell.alignment = column.alignment
            item.sortDescriptorPrototype = NSSortDescriptor(key: column.rawValue, ascending: [.name, .path, .owner].contains(column))
            outline.addTableColumn(item)
        }
        outline.outlineTableColumn = outline.tableColumns[0]
        outline.autoresizesOutlineColumn = false
        outline.autosaveName = (session.tree?.isRemote == true ? "Remote Columns " : "Columns ") + pane.rawValue
        outline.autosaveTableColumns = true
        outline.style = .inset
        outline.rowSizeStyle = .custom
        outline.rowHeight = thumbnails ? 48 : 24
        outline.usesAlternatingRowBackgroundColors = false
        outline.allowsMultipleSelection = true
        outline.columnAutoresizingStyle = .noColumnAutoresizing
        outline.setDraggingSourceOperationMask([.copy, .link], forLocal: false)
        outline.setAccessibilityLabel(Localization.text(pane.rawValue))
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

        let scroll = LeadingScrollView(rightToLeft: rightToLeft)
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        outline.backgroundColor = .clear
        outline.headerView?.userInterfaceLayoutDirection = outline.userInterfaceLayoutDirection
        return scroll
    }

    func updateNSView(_ view: NSScrollView, context: Context) { context.coordinator.update(content, revision, selection, marks, language) }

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
        private var marks = 0
        private var language = Localization.shared.state.code
        private var shown: Node?
        private var sorted = [ObjectIdentifier: [AnyObject]]()
        private var expanded = Set<String>()
        private var scanning = false
        private var updating = false
        private var isTree = false
        // Folders whose contents can still change, because the scan is running.
        private var growing = Set<ObjectIdentifier>()
        private var chosen = Set<ObjectIdentifier>()

        private let thumbnails: Bool

        init(_ session: Session, _ thumbnails: Bool) { (self.session, self.thumbnails) = (session, thumbnails) }

        func clear() {
            roots = []
            sorted = [:]
            outline?.dataSource = nil
            outline?.delegate = nil
            outline?.reloadData()
        }

        func update(_ content: Content, _ revision: Int, _ selection: [Node], _ marks: Int, _ language: String) {
            guard let outline else { return }
            if self.language != language {
                self.language = language
                for column in outline.tableColumns {
                    column.title = Localization.text(column.identifier.rawValue)
                    column.headerToolTip = Column(rawValue: column.identifier.rawValue)?.help
                }
                self.revision = -1
            } else if self.marks != marks, self.revision == revision {
                let rows = outline.rows(in: outline.visibleRect)
                outline.reloadData(forRowIndexes: IndexSet(integersIn: rows.location..<rows.location + rows.length), columnIndexes: IndexSet(integersIn: 0..<outline.numberOfColumns))
            }
            self.marks = marks
            updating = true
            defer { updating = false }
            if self.revision != revision {
                self.revision = revision
                let same = if case .tree(let root) = content { shown === root } else { false }
                switch content {
                case .tree(let root):
                    isTree = true
                    if shown?.path != root.path { expanded = [root.path] }
                    shown = root
                    roots = [root]
                case .list(let nodes): roots = nodes
                case .groups(let groups): roots = groups
                }
                // The first time, folders that are read again still have their earlier rows.
                let live = session.phase == .scanning && scanning
                scanning = session.phase == .scanning
                if same, live { for id in growing { sorted[id] = nil } } else { sorted = [:] }
                sorted[ObjectIdentifier(self)] = nil
                growing = []
                outline.reloadData()
                // Rows stay open while the same folders fill up.
                if isTree, let root = roots[0] as? Node, !same || session.phase != .scanning || !session.rescanned.isEmpty || !outline.isItemExpanded(root) { restore(root) }
                // Show the files of each group, unless expanding them would take long.
                if case .groups(let groups) = content, groups.count <= 1000 { groups.forEach { outline.expandItem($0) } }
            }
            let current = Set(outline.selectedRowIndexes.compactMap { (outline.item(atRow: $0) as? Node).map(ObjectIdentifier.init) })
            let wanted = Set(selection.map(ObjectIdentifier.init))
            // A row that only moved because the list changed shouldn’t scroll into view.
            let scrolls = chosen != wanted
            chosen = wanted
            if current != wanted {
                if isTree, scrolls { for node in selection.prefix(50) { reveal(node) } }
                let rows = IndexSet(selection.prefix(5000).map { outline.row(forItem: $0) }.filter { $0 >= 0 })
                outline.selectRowIndexes(rows, byExtendingSelection: false)
                if scrolls, let row = rows.first { outline.scrollRowToVisible(row) }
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
            if let node = item as? Node, session.tree?.progress(node) != nil { growing.insert(id) }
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
            case .path: return order({ $0.parent?.path ?? "" }, { $0.files.first?.path ?? "" })
            case .share, .percent: return order({ $0.size(session.tree?.useLogical ?? false) }, { $0.reclaimable })
            case .physical: return order({ $0.physical }, { $0.physical })
            case .logical: return order({ $0.logical }, { $0.size * Int64($0.files.count) })
            case .items: return order({ $0.items }, { $0.files.count })
            case .files: return order({ Int($0.files) }, { $0.files.count })
            case .folders: return order({ Int($0.folders) }, { _ in 0 })
            case .modified: return order({ $0.modified }, { $0.files.first?.modified ?? 0 })
            case .opened: return order({ session.used[ObjectIdentifier($0)] ?? 0 }, { _ in 0 })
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
            guard let node = item as? Node, node.isReal, session.tree?.isLocal == true else { return nil }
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
                cell.muted = node.map { !$0.isReal || session.progress($0) != nil } ?? false
                return cell
            }
            let id = Localization.shared.state.rightToLeft ? NSUserInterfaceItemIdentifier(kind.rawValue + " right to left") : column.identifier
            let cell = view.makeView(withIdentifier: id, owner: nil) as? TextCell ?? TextCell(kind)
            cell.identifier = id
            cell.toolTip = nil
            var text = ""
            var secondary = kind != .name && kind != .physical
            if let node {
                let progress = session.progress(node)
                if kind == .physical, progress != nil { secondary = true }
                switch kind {
                case .name:
                    text = node.displayName
                    cell.show(node, thumbnail: thumbnails && node.isLeaf)
                    cell.showTags(node.isReal && session.tree?.isLocal == true ? node.path : nil)
                    secondary = !node.isReal || node.flags.contains(.hidden)
                    cell.badge(node)
                    cell.progress.value = progress
                case .percent: text = share(node).formatted(.share)
                case .physical: text = Format.size(node.physical)
                case .logical: text = Format.size(node.logical)
                case .items: text = node.isLeaf ? "" : node.items.formatted()
                case .files: text = node.isLeaf ? "" : node.files.formatted()
                case .folders: text = node.isLeaf ? "" : node.folders.formatted()
                case .modified: text = Format.date(node.modified)
                case .opened: text = Format.date(session.used[ObjectIdentifier(node)] ?? 0)
                case .owner: text = node.isReal && session.tree?.isRemote != true ? Owners.name(node.owner) : ""
                case .permissions: text = node.isReal && session.tree?.isRemote != true ? Permissions.text(node) : ""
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
                    cell.show(NSImage(systemSymbolName: thumbnails ? "photo.on.rectangle.angled" : "square.on.square", accessibilityDescription: String(localized: "Duplicates")))
                    cell.toolTip = group.hash.isEmpty ? nil : "\(group.algorithm.rawValue) \(group.hash)"
                    cell.showTags(nil)
                    cell.badge(nil)
                    cell.progress.value = nil
                case .physical: text = Format.size(group.physical)
                case .logical: text = Format.size(group.size * Int64(group.files.count))
                case .path: text = group.reclaimable > 0 ? String(localized: "\(Format.size(group.reclaimable)) can be freed") : String(localized: "Already share their storage")
                default: break
                }
            }
            cell.alphaValue = node.map { DeletionQueue.shared.isDeleting($0.path) } == true ? 0.4 : 1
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

private extension Column {
    // Numbers line up at the far side of the reading direction.
    @MainActor var alignment: NSTextAlignment { trailing == Localization.shared.state.rightToLeft ? .left : .right }
}

// Starts at the first column and stays there when the width changes, also when that column is on the right.
private final class LeadingScrollView: NSScrollView {
    private let rightToLeft: Bool
    private var placed = false

    // How much is hidden past the right edge.
    private var pastEdge: CGFloat {
        get { max(0, (documentView?.frame.maxX ?? 0) - contentView.bounds.maxX) }
        set {
            guard let documentView else { return }
            move(to: max(0, documentView.frame.maxX - contentView.bounds.width - newValue))
        }
    }

    // The column titles are in a clip view of their own, which doesn't follow while the views are being laid out.
    private func move(to x: CGFloat) {
        contentView.scroll(to: NSPoint(x: x, y: contentView.bounds.minY))
        reflectScrolledClipView(contentView)
        if let titles = (documentView as? NSTableView)?.headerView?.superview as? NSClipView {
            titles.scroll(to: NSPoint(x: x, y: titles.bounds.minY))
        }
    }

    init(rightToLeft: Bool) {
        self.rightToLeft = rightToLeft
        super.init(frame: .zero)
        userInterfaceLayoutDirection = rightToLeft ? .rightToLeft : .leftToRight
    }

    required init?(coder: NSCoder) { nil }

    override func setFrameSize(_ size: NSSize) {
        let before = pastEdge
        super.setFrameSize(size)
        if rightToLeft, placed { pastEdge = before }
    }

    override func layout() {
        super.layout()
        guard !placed, contentView.bounds.width > 0 else { return }
        placed = true
        // In a window that still has the other direction, macOS starts at the other side.
        if rightToLeft { pastEdge = 0 } else { move(to: 0) }
    }
}

private final class TextCell: NSTableCellView {
    private let status = NSImageView()
    let progress = ProgressBadge()
    private let dots = TagDots()
    private var side: NSLayoutConstraint?
    // The item that this cell shows now. Tags and small images can arrive after it moved on to another one.
    private var path: String?

    init(_ column: Column) {
        super.init(frame: .zero)
        let label = NSTextField(labelWithString: "")
        label.lineBreakMode = column == .path || column == .name ? .byTruncatingMiddle : .byTruncatingTail
        label.font = column == .permissions ? .monospacedSystemFont(ofSize: 11, weight: .regular) : column.trailing ? .monospacedDigitSystemFont(ofSize: 13, weight: .regular) : .systemFont(ofSize: 13)
        label.alignment = column.alignment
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
            progress.translatesAutoresizingMaskIntoConstraints = false
            addSubview(progress)
            dots.translatesAutoresizingMaskIntoConstraints = false
            dots.setContentCompressionResistancePriority(.required, for: .horizontal)
            addSubview(dots)
            image.imageScaling = .scaleProportionallyUpOrDown
            imageView = image
            let side = image.widthAnchor.constraint(equalToConstant: 16)
            self.side = side
            NSLayoutConstraint.activate([
                image.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2), image.centerYAnchor.constraint(equalTo: centerYAnchor),
                side, image.heightAnchor.constraint(equalTo: image.widthAnchor),
                dots.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 4), dots.centerYAnchor.constraint(equalTo: centerYAnchor),
                dots.trailingAnchor.constraint(lessThanOrEqualTo: status.leadingAnchor, constant: -4),
                progress.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2), progress.centerYAnchor.constraint(equalTo: centerYAnchor),
                status.trailingAnchor.constraint(equalTo: progress.leadingAnchor), status.centerYAnchor.constraint(equalTo: centerYAnchor)
            ])
            leading = label.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 6)
            trailing = label.trailingAnchor.constraint(lessThanOrEqualTo: status.leadingAnchor, constant: -4)
            // The dots stay right behind the name instead of moving to the other side.
            label.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        }
        let direction: NSUserInterfaceLayoutDirection = Localization.shared.state.rightToLeft ? .rightToLeft : .leftToRight
        for view in [self] + subviews { view.userInterfaceLayoutDirection = direction }
        NSLayoutConstraint.activate([leading, trailing, label.centerYAnchor.constraint(equalTo: centerYAnchor)])
    }

    required init?(coder: NSCoder) { nil }

    override var backgroundStyle: NSView.BackgroundStyle { didSet { progress.needsDisplay = true } }

    func show(_ image: NSImage?, side: CGFloat = 16) {
        imageView?.image = image
        if self.side?.constant != side { self.side?.constant = side }
    }

    func show(_ node: Node, thumbnail: Bool) {
        path = node.path
        guard thumbnail, let path else { return show(Icons.image(node)) }
        let image = Thumbnails.image(path, isNeeded: { [weak self] in self?.path == path }) { [weak self] in self?.show($0, side: 40) }
        show(image ?? Icons.image(node), side: 40)
    }

    func showTags(_ path: String?) {
        self.path = path ?? self.path
        dots.tags = path.flatMap { path in TagCache.shared.tags(path) { [weak self] tags in if self?.path == path { self?.dots.tags = tags } } } ?? []
    }

    func badge(_ node: Node?) {
        let protected = ProtectedFolders.list()
        let info: (String, String)? = if let node {
            if DeletionQueue.shared.isInReview(node.path) { ("text.badge.minus", String(localized: "In the deletion queue")) }
            else if node.flags.contains(.unreadable) { ("lock.fill", String(localized: "MacDirStat can’t read this item")) }
            else if !protected.isEmpty, !node.isLeaf, protected.contains(node.path) { ("lock.shield", String(localized: "Protected folder")) }
            else if node.flags.contains(.cloudOnly) { ("icloud.and.arrow.down", String(localized: "Only in the cloud")) }
            else if node.flags.contains(.skippedMount) { ("externaldrive", String(localized: "Another volume. Scan it separately.")) }
            else if node.flags.contains(.sharedLink) { ("link", String(localized: "Hard link. Its size is counted at another path.")) }
            else if node.flags.contains(.hardlink) { ("link", String(localized: "Hard link")) }
            else if node.flags.contains(.sharedBlocks) { ("square.on.square", String(localized: "Shares storage with another file. Shared parts count once.")) }
            else if node.flags.contains(.symlink) { ("arrow.turn.up.right", String(localized: "Symbolic link")) }
            else { nil }
        } else { nil }
        status.image = info.flatMap { NSImage(systemSymbolName: $0.0, accessibilityDescription: $0.1) }
        status.toolTip = info?.1
    }
}

// A ring and a percentage for a folder that is still being scanned.
private final class ProgressBadge: NSView {
    var value: Double? {
        didSet {
            guard value != oldValue else { return }
            if (value == nil) != (oldValue == nil) { invalidateIntrinsicContentSize() }
            needsDisplay = true
            setAccessibilityElement(value != nil)
            setAccessibilityRole(.progressIndicator)
            setAccessibilityLabel(String(localized: "Scanning"))
            setAccessibilityValue(value?.formatted(.percent.precision(.fractionLength(0))))
            toolTip = value == nil ? nil : String(localized: "This folder is still being scanned, so its size can grow.")
        }
    }
    override var intrinsicContentSize: NSSize { NSSize(width: value == nil ? 0 : 50, height: 16) }

    override func draw(_ dirty: NSRect) {
        guard let value else { return }
        let selected = (superview as? NSTableCellView)?.backgroundStyle == .emphasized
        let ring = NSRect(x: bounds.maxX - 14, y: bounds.midY - 6, width: 12, height: 12)
        let track = NSBezierPath(ovalIn: ring), arc = NSBezierPath()
        track.lineWidth = 2.5
        (selected ? NSColor.white.withAlphaComponent(0.3) : .quaternaryLabelColor).setStroke()
        track.stroke()
        arc.appendArc(withCenter: NSPoint(x: ring.midX, y: ring.midY), radius: 6, startAngle: 90, endAngle: 90 - 360 * max(0.02, value), clockwise: true)
        arc.lineWidth = 2.5
        arc.lineCapStyle = .round
        (selected ? NSColor.white : .controlAccentColor).setStroke()
        arc.stroke()
        let text = NSAttributedString(string: value.formatted(.percent.precision(.fractionLength(0))), attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .medium), .foregroundColor: selected ? NSColor.white : .secondaryLabelColor])
        let size = text.size()
        text.draw(at: NSPoint(x: ring.minX - 5 - size.width, y: bounds.midY - size.height / 2))
    }
}

// The share of the parent folder.
private final class BarCell: NSTableCellView {
    var fraction = 0.0 { didSet { needsDisplay = true; setAccessibilityLabel(fraction.formatted(.share)) } }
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
        if Localization.shared.state.rightToLeft { bar.origin.x = track.maxX - bar.width }
        (selected ? NSColor.white : muted ? NSColor.tertiaryLabelColor : NSColor.controlAccentColor).setFill()
        NSBezierPath(roundedRect: bar, xRadius: 3.5, yRadius: 3.5).fill()
    }
}

enum UTTypeName {
    static func text(_ name: String) -> String {
        UTType(filenameExtension: Node.fileExtension(name))?.localizedDescription ?? String(localized: "File")
    }
}
