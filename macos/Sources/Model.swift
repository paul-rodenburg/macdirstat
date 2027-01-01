import Darwin
import Foundation

enum Kind: UInt8 {
    case file, folder, volume, computer, free, unknown
    var isLeaf: Bool { self == .file || self == .free || self == .unknown }
}

struct Flags: OptionSet {
    let rawValue: UInt16
    static let symlink = Flags(rawValue: 1)
    static let hardlink = Flags(rawValue: 2)
    // Another path to the same file already counts its disk space.
    static let sharedLink = Flags(rawValue: 4)
    static let cloudOnly = Flags(rawValue: 8)
    static let unreadable = Flags(rawValue: 16)
    static let hidden = Flags(rawValue: 32)
    static let root = Flags(rawValue: 64)
    static let skippedMount = Flags(rawValue: 128)
    static let removed = Flags(rawValue: 256)
    // Another file already counts some of its disk space, such as the original of an APFS clone.
    static let sharedBlocks = Flags(rawValue: 512)
    // A protected folder that counts as one item. FileTree.sealed has its contents.
    static let sealed = Flags(rawValue: 1024)
}

extension Int64 {
    // Reports, servers and sparse files can have sizes that don’t fit in a total. The app must not stop because of that.
    func adding(_ other: Int64) -> Int64 {
        let (sum, overflow) = addingReportingOverflow(other)
        return overflow ? .max : sum
    }
}

extension Sequence {
    func total(_ size: (Element) -> Int64) -> Int64 { reduce(0) { $0.adding(size($1)) } }
}

extension String {
    // Swift joins a slash with an accent that follows it, so names that start with one need a comparison of bytes.
    func startsExactly(with prefix: String) -> Bool { utf8.starts(with: prefix.utf8) }
    func dropping(_ prefix: String) -> String { String(decoding: utf8.dropFirst(prefix.utf8.count), as: UTF8.self) }
    var pathParts: [String] { utf8.split(separator: UInt8(ascii: "/")).map { String(decoding: $0, as: UTF8.self) } }
}

// One file or folder. A scan can hold millions of these, so every byte counts. Paths are derived from the parents. After the fields of the
// object come the bytes of the name, because a separate string would take another piece of memory for each long name.
// Folders also have their contents there. Most items are files, which don’t reserve anything for that.
final class Node: ManagedBuffer<Node.Fields, UInt8> {
    struct Fields {
        // Safe because FileTree keeps removed branches until the whole scan is closed.
        unowned(unsafe) var parent: Node?
        var physical: Int64 = 0
        var logical: Int64 = 0
        // The date takes five bytes, which is enough for 17,000 years.
        var seconds: UInt32 = 0
        var type: Int32 = 0
        var owner: UInt32 = 0
        let length: UInt32
        var mode: UInt16 = 0
        var flags: Flags = []
        var ages: Int8 = 0
        let kind: Kind
    }

    private struct Contents {
        var children: [Node] = []
        var files: Int32 = 0
        var folders: Int32 = 0
    }

    static func make(_ name: String, _ kind: Kind) -> Node {
        var name = name
        return name.withUTF8 { bytes in
            // The contents start at a multiple of eight bytes.
            let room = kind.isLeaf ? 0 : MemoryLayout<Contents>.size + MemoryLayout<Contents>.alignment - 1
            let node = unsafeDowncast(Node.create(minimumCapacity: room + bytes.count) { _ in Fields(length: UInt32(bytes.count), kind: kind) }, to: Node.self)
            if !kind.isLeaf { node.contents.initialize(to: Contents()) }
            if let start = bytes.baseAddress { node.letters.initialize(from: start, count: bytes.count) }
            return node
        }
    }

    deinit { if !isLeaf { contents.deinitialize(count: 1) } }

    // Only folders have this.
    private var contents: UnsafeMutablePointer<Contents> {
        withUnsafeMutablePointerToElements { UnsafeMutableRawPointer($0).alignedUp(for: Contents.self).assumingMemoryBound(to: Contents.self) }
    }
    private var letters: UnsafeMutablePointer<UInt8> {
        isLeaf ? withUnsafeMutablePointerToElements { $0 } : UnsafeMutableRawPointer(contents + 1).assumingMemoryBound(to: UInt8.self)
    }

    var name: String { withName { String(decoding: $0, as: UTF8.self) } }
    // The bytes of the name, without making a string of them.
    func withName<T>(_ body: (UnsafeBufferPointer<UInt8>) -> T) -> T {
        withExtendedLifetime(self) { body(UnsafeBufferPointer(start: letters, count: Int(header.length))) }
    }

    var parent: Node? { get { header.parent } set { header.parent = newValue } }
    // Files have no contents, so they ignore changes of these three.
    var children: [Node] {
        get { isLeaf ? [] : contents.pointee.children }
        _modify {
            if isLeaf { var none = [Node](); yield &none } else { yield &contents.pointee.children }
        }
    }
    var files: Int32 { get { isLeaf ? 0 : contents.pointee.files } set { if !isLeaf { contents.pointee.files = newValue } } }
    var folders: Int32 { get { isLeaf ? 0 : contents.pointee.folders } set { if !isLeaf { contents.pointee.folders = newValue } } }
    var physical: Int64 { get { header.physical } set { header.physical = newValue } }
    var logical: Int64 { get { header.logical } set { header.logical = newValue } }
    // Only damaged files have dates that don’t fit.
    var modified: Int64 {
        get { Int64(header.ages) << 32 | Int64(header.seconds) }
        set {
            let value = min(max(newValue, -1 << 39), 1 << 39 - 1)
            (header.seconds, header.ages) = (UInt32(truncatingIfNeeded: value), Int8(value >> 32))
        }
    }
    // The file type. For a folder this identifies the folder itself, to notice when another one takes its place.
    var type: Int32 { get { header.type } set { header.type = newValue } }
    var owner: UInt32 { get { header.owner } set { header.owner = newValue } }
    var mode: UInt16 { get { header.mode } set { header.mode = newValue } }
    var flags: Flags { get { header.flags } _modify { yield &header.flags } }
    var kind: Kind { header.kind }

    var isLeaf: Bool { kind.isLeaf }
    var isReal: Bool { kind == .file || kind == .folder || kind == .volume }
    var items: Int { Int(files) + Int(folders) }
    func size(_ logical: Bool) -> Int64 { logical ? self.logical : physical }
    // Without the free and unknown blocks.
    func used(_ logical: Bool) -> Int64 {
        guard kind == .volume else { return size(logical) }
        return max(0, size(logical) - children.total { $0.kind == .free || $0.kind == .unknown ? $0.physical : 0 })
    }

    var path: String {
        if flags.contains(.root) || parent == nil { return name }
        var parts = [Substring]()
        var node: Node? = self
        while let current = node {
            parts.append(current.name[...])
            if current.flags.contains(.root) { break }
            node = current.parent
        }
        let joined = parts.reversed().joined(separator: "/")
        return joined.hasPrefix("//") ? String(joined.dropFirst()) : joined
    }

    var url: URL { URL(fileURLWithPath: path, isDirectory: !isLeaf) }

    var displayName: String {
        switch kind {
        case .free: String(localized: "Free Space")
        case .unknown: String(localized: "Unknown")
        case .computer: String(localized: "All Locations")
        case .volume where name == "/": FileManager.default.displayName(atPath: "/")
        case .volume: (name as NSString).lastPathComponent
        // The name of a scanned folder is its whole path.
        case .folder where name.hasPrefix("/"), .file where name.hasPrefix("/"): (name as NSString).lastPathComponent
        default: name
        }
    }

    func isInside(_ ancestor: Node) -> Bool {
        var node: Node? = self
        while let current = node {
            if current === ancestor { return true }
            node = current.parent
        }
        return false
    }

    var isAlive: Bool {
        var node: Node? = self
        while let current = node {
            if current.flags.contains(.removed) { return false }
            node = current.parent
        }
        return true
    }

    // The part after the last dot, unless the name only starts with a dot.
    static func fileExtension(_ name: String) -> String {
        guard let dot = name.utf8.lastIndex(of: UInt8(ascii: ".")), dot != name.startIndex else { return "" }
        let suffix = name[name.index(after: dot)...]
        guard !suffix.isEmpty, suffix.utf8.count <= 24, !suffix.utf8.contains(UInt8(ascii: " ")) else { return "" }
        return suffix.lowercased()
    }
}

struct TypeStat: Identifiable {
    let id: Int32
    let name: String
    var files = 0
    var physical: Int64 = 0
    var logical: Int64 = 0
    var color: UInt32 = Palette.other
    var title: String { name.isEmpty ? String(localized: "No extension") : "." + name }
    func size(_ logical: Bool) -> Int64 { logical ? self.logical : physical }
    mutating func count(_ node: Node) {
        files += 1
        physical = physical.adding(node.physical)
        logical = logical.adding(node.logical)
    }
}

struct HardLink {
    let device: Int32
    let inode: UInt64
    let physical: Int64
}

// Where an APFS file that may share blocks is stored. Copies made with Finder start out as clones, which use no extra space.
struct BlockMap {
    let device: Int32
    let physical: Int64
    let extents: [Range<Int64>]

    init(device: Int32, physical: Int64, extents: [Range<Int64>]) { (self.device, self.physical, self.extents) = (device, physical, extents) }

    init?(_ descriptor: Int32, device: Int32, physical: Int64, length: Int64) {
        var extents = [Range<Int64>](), offset: Int64 = 0
        while offset < length {
            var position = log2phys()
            position.l2p_contigbytes = length - offset
            position.l2p_devoffset = offset
            guard fcntl(descriptor, F_LOG2PHYS_EXT, &position) == 0, position.l2p_contigbytes > 0 else { break }
            let start = position.l2p_devoffset, size = position.l2p_contigbytes
            // Holes in sparse files have no position.
            if start >= 0 {
                if let last = extents.last, last.upperBound == start { extents[extents.count - 1] = last.lowerBound..<start + size }
                else { extents.append(start..<start + size) }
            }
            offset += size
        }
        guard !extents.isEmpty else { return nil }
        self.device = device
        self.physical = physical
        self.extents = extents
    }
}

// Counts every block once, however many files use it. The disk is cut at each start and end of an extent, so files map to whole pieces.
private struct BlockCounter {
    private var cuts = [Int32: [Int64]]()
    private var seen = [Int32: [Bool]]()

    init(_ maps: some Collection<BlockMap>) {
        for map in maps { for extent in map.extents { cuts[map.device, default: []] += [extent.lowerBound, extent.upperBound] } }
        for device in Array(cuts.keys) {
            var list = cuts[device]!, count = 0
            list.sort()
            for value in list where count == 0 || list[count - 1] != value { list[count] = value; count += 1 }
            list.removeLast(list.count - count)
            cuts[device] = list
            seen[device] = [Bool](repeating: false, count: count)
        }
    }

    // Returns the bytes that earlier files already counted.
    mutating func add(_ map: BlockMap) -> Int64 {
        guard let list = cuts[map.device] else { return 0 }
        var shared: Int64 = 0
        for extent in map.extents {
            var low = 0, high = list.count
            while low < high { let middle = (low + high) / 2; if list[middle] < extent.lowerBound { low = middle + 1 } else { high = middle } }
            while low + 1 < list.count, list[low] < extent.upperBound {
                if seen[map.device]![low] { shared += list[low + 1] - list[low] } else { seen[map.device]![low] = true }
                low += 1
            }
        }
        return shared
    }
}

// What a scan found in one folder.
struct FolderContents {
    let node: Node
    let children: [Node]
    // The folders inside it that are read next.
    let reading: [Node]
    // Part of a protected folder whose contents aren’t shown.
    let sealed: Bool
    // Folders that are the same as before, so nothing reads them again.
    let kept: Set<ObjectIdentifier>
    let flags: Flags
    let files: Int
    let physical: Int64
    let logical: Int64
}

struct VolumeSpace {
    var total: Int64
    var free: Int64
}

// The result of a scan, also while it is running. After it is handed over, only the main thread changes it, and never while a background task reads it.
final class FileTree {
    // Paths on a Mac or a server have at most 1024 bytes. Deeper folders only exist in damaged files, and there isn’t memory to walk through them.
    static let deepest = 1024

    let root: Node
    var extensions: [String]
    var links: [ObjectIdentifier: HardLink]
    var blocks: [ObjectIdentifier: BlockMap]
    var spaces: [ObjectIdentifier: VolumeSpace]
    // The contents of protected folders. They count for the sizes, but nothing else looks at them.
    var sealed: [ObjectIdentifier: [Node]] = [:]
    var types: [TypeStat] = []
    var categories: [CategoryStat] = []
    var colors: [UInt32] = []
    // What is needed to only read the changes next time.
    var origin: ScanOrigin?
    var scanned = Date()
    var incomplete = false
    var imported = false
    // Smaller items were left out of this scan.
    var minimum: Int64 = 0
    var isDevice: Bool { root.name.hasPrefix("mtp://") }
    // Files on a USB device or a server, which only have a name, a size and a date.
    var isRemote: Bool { root.kind == .volume && root.name.contains("://") }
    var isLocal: Bool { !imported && !isRemote }
    private(set) var unreadable = 0
    private(set) var useLogical = false
    private var showFree = false
    private var showUnknown = false
    private var removed: [Node] = []

    // A folder that isn't completely read.
    private struct Reading {
        // Unread folders in it, including itself.
        var pending = 1
        // Every folder inside counts for the same part of the progress, just like the folder itself.
        var part = 0.0
        var done = 0.0
        var changed = false
    }
    private var reading: [ObjectIdentifier: Reading] = [:]
    private var stats: [TypeStat] = []
    private var kinds: [Category] = []
    private var groups = [CategoryStat]()
    // What was in the folders that are read again.
    private struct Earlier { let node: Node, contents: [Node], flags: Flags, type: Int32, modified: Int64, owner: UInt32, mode: UInt16 }
    private var earlier: [Earlier] = []
    private var earlierSealed: [ObjectIdentifier: [Node]] = [:]

    init(root: Node, extensions: [String] = [""], links: [ObjectIdentifier: HardLink] = [:], blocks: [ObjectIdentifier: BlockMap] = [:], spaces: [ObjectIdentifier: VolumeSpace] = [:]) {
        self.root = root
        self.extensions = extensions
        self.links = links
        self.blocks = blocks
        self.spaces = spaces
    }

    var roots: [Node] { root.kind == .computer ? root.children : [root] }

    // Bytes that belong to files, without the free and unknown blocks.
    func used(_ logical: Bool) -> Int64 {
        roots.total { $0.used(logical) }
    }

    // Rebuilds totals, order, file types and shared hard links.
    func recompute(logical: Bool, free: Bool, unknown: Bool) {
        useLogical = logical
        showFree = free
        showUnknown = unknown
        unreadable = 0
        var stats = extensions.enumerated().map { TypeStat(id: Int32($0), name: $1) }
        var seen = [Int32: Set<UInt64>]()
        var counter = BlockCounter(blocks.values)
        learn(extensions)
        groups = Category.allCases.map { CategoryStat(id: $0) }
        stats.withUnsafeMutableBufferPointer { total(root, $0, &seen, &counter, Category.Place(root), counts: true) }
        rank(stats)
    }

    private func learn(_ names: [String]) { if kinds.count < names.count { kinds += names[kinds.count...].map(Category.of) } }

    private func count(_ leaf: Node, _ place: Category.Place) {
        let kind = place.category ?? kinds[Int(leaf.type)]
        groups[kind.rawValue].files += 1
        groups[kind.rawValue].physical = groups[kind.rawValue].physical.adding(leaf.physical)
        groups[kind.rawValue].logical = groups[kind.rawValue].logical.adding(leaf.logical)
    }

    func category(_ node: Node) -> Category { Category.Place(node.parent ?? node).category ?? kinds[Int(node.type)] }

    // What is directly in a folder, also when that isn’t shown.
    func contents(_ node: Node) -> [Node] { node.flags.contains(.sealed) ? sealed[ObjectIdentifier(node)] ?? [] : node.children }
    func setContents(_ node: Node, _ items: [Node]) {
        if node.flags.contains(.sealed) { sealed[ObjectIdentifier(node)] = items; node.children = [] } else { node.children = items }
    }

    private func rank(_ stats: [TypeStat]) {
        categories = groups.filter { $0.files > 0 }.sorted { ($0.size(useLogical), $1.id.rawValue) > ($1.size(useLogical), $0.id.rawValue) }
        types = stats.filter { $0.files > 0 }.sorted { ($0.size(useLogical), $1.name) > ($1.size(useLogical), $0.name) }
        colors = [UInt32](repeating: Palette.other, count: extensions.count)
        for (index, color) in zip(types.indices, Palette.cushion) {
            types[index].color = color
            colors[Int(types[index].id)] = color
        }
    }

    @inline(never)
    private func removeSpace(_ node: Node) { node.children.removeAll { $0.kind == .free || $0.kind == .unknown } }

    @inline(never)
    private func addSpace(_ node: Node, _ physical: inout Int64, _ size: inout Int64) {
        if let space = spaces[ObjectIdentifier(node)] {
            func add(_ kind: Kind, _ bytes: Int64) {
                let item = Node.make(kind == .free ? "<Free Space>" : "<Unknown>", kind)
                item.parent = node
                item.physical = bytes
                item.logical = bytes
                node.children.append(item)
                physical = physical.adding(bytes)
                size = size.adding(bytes)
            }
            let hidden = space.total - space.free - physical
            if showUnknown, hidden > 0 { add(.unknown, hidden) }
            if showFree, space.free > 0 { add(.free, space.free) }
        }
    }

    // Apart from the function that calls itself for every folder. That one needs little room, so it can also go deep on a thread with a small stack.
    @inline(never)
    private func leaf(_ child: Node, _ stats: UnsafeMutableBufferPointer<TypeStat>, _ seen: inout [Int32: Set<UInt64>], _ counter: inout BlockCounter, _ place: Category.Place, counts: Bool) {
        if child.flags.contains(.hardlink), let link = links[ObjectIdentifier(child)] {
            let first = seen[link.device, default: []].insert(link.inode).inserted
            child.physical = first ? link.physical : 0
            if first { child.flags.remove(.sharedLink) } else { child.flags.insert(.sharedLink) }
        }
        if !blocks.isEmpty, !child.flags.contains(.sharedLink), let map = blocks[ObjectIdentifier(child)] {
            let shared = min(map.physical, counter.add(map))
            child.physical = map.physical - shared
            if shared > 0 { child.flags.insert(.sharedBlocks) } else { child.flags.remove(.sharedBlocks) }
        }
        if counts {
            stats[Int(child.type)].count(child)
            count(child, place)
        }
    }

    private func total(_ node: Node, _ stats: UnsafeMutableBufferPointer<TypeStat>, _ seen: inout [Int32: Set<UInt64>], _ counter: inout BlockCounter, _ place: Category.Place, counts: Bool) {
        let counts = counts && !node.flags.contains(.sealed)
        if node.kind == .volume { removeSpace(node) }
        var physical: Int64 = 0, size: Int64 = 0
        var files: Int32 = 0, folders: Int32 = 0
        for child in contents(node) {
            if child.isLeaf {
                leaf(child, stats, &seen, &counter, place, counts: counts)
                files += 1
            } else {
                total(child, stats, &seen, &counter, place.inside(child), counts: counts)
                files += child.files
                folders += child.folders + 1
            }
            if child.flags.contains(.unreadable) { unreadable += 1 }
            physical = physical.adding(child.physical)
            size = size.adding(child.logical)
        }
        if spaces[ObjectIdentifier(node)] != nil { addSpace(node, &physical, &size) }
        node.physical = physical
        node.logical = size
        node.files = files
        node.folders = folders
        // A folder can seem empty when all of its files are clones of files elsewhere.
        if physical == 0, size > 0, node.children.contains(where: { $0.flags.contains(.sharedBlocks) }) { node.flags.insert(.sharedBlocks) } else { node.flags.remove(.sharedBlocks) }
        node.sortChildren(useLogical)
    }

    // MARK: Running scan

    var isReading: Bool { !reading.isEmpty }

    // How much of a folder is read, or nil if it is complete. The number of folders isn't known in advance, so this is an estimate that only goes up.
    func progress(_ node: Node) -> Double? { reading.isEmpty ? nil : reading[ObjectIdentifier(node)]?.done }

    func beginReading() {
        for node in roots { reading[ObjectIdentifier(node)] = Reading() }
        if root.kind == .computer {
            root.folders = Int32(roots.count)
            reading[ObjectIdentifier(root)] = Reading(pending: roots.count, part: 1 / Double(max(1, roots.count)))
        }
    }

    // Empties folders to read them again, so they fill up like in a new scan. The folders themselves stay the same items.
    func beginReading(again folders: [(node: Node, info: stat)], sealed paths: Set<String>, logical: Bool) {
        earlierSealed = sealed
        earlier = folders.map { Earlier(node: $0.node, contents: contents($0.node), flags: $0.node.flags, type: $0.node.type, modified: $0.node.modified, owner: $0.node.owner, mode: $0.node.mode) }
        for (node, info) in folders {
            sealed[ObjectIdentifier(node)] = nil
            node.children = []
            // Only the folder around it tells that a folder is hidden. A chosen folder always shows its contents.
            node.flags = node.flags.intersection([.root, .hidden])
            if !node.flags.contains(.root), paths.contains(node.path) { node.flags.insert(.sealed) }
            (node.type, node.modified, node.owner, node.mode) = (Scanner.identity(info.st_ino), Int64(info.st_mtimespec.tv_sec), info.st_uid, info.st_mode)
        }
        withLargeStack { self.recompute(logical: logical, free: false, unknown: false) }
        // What is left counts along with what is found.
        stats = extensions.enumerated().map { TypeStat(id: Int32($0), name: $1) }
        for type in types { stats[Int(type.id)] = type }
        // The folders around them have a progress too. Each part of such a folder that is read counts the same.
        var around = [ObjectIdentifier: (pending: Int, parts: Set<ObjectIdentifier>)]()
        for (node, _) in folders {
            reading[ObjectIdentifier(node)] = Reading()
            var child = node
            while let parent = child.parent {
                around[ObjectIdentifier(parent), default: (0, [])].pending += 1
                around[ObjectIdentifier(parent)]!.parts.insert(ObjectIdentifier(child))
                child = parent
            }
        }
        for (id, value) in around { reading[id] = Reading(pending: value.pending, part: 1 / Double(value.parts.count)) }
    }

    // Keeps what was read again, or goes back to what was there before. The sizes are only right after recompute().
    func endReading(keeping: Bool, links newLinks: [ObjectIdentifier: HardLink], blocks newBlocks: [ObjectIdentifier: BlockMap]) {
        endReading()
        for old in earlier {
            let gone = keeping ? old.contents : contents(old.node)
            for node in gone {
                node.flags.insert(.removed)
                forget(node)
            }
            removed += gone
            guard !keeping else { continue }
            old.node.children = []
            (old.node.flags, old.node.type, old.node.modified, old.node.owner, old.node.mode) = (old.flags, old.type, old.modified, old.owner, old.mode)
            if !old.flags.contains(.sealed) { old.node.children = old.contents }
        }
        if keeping {
            links.merge(newLinks) { $1 }
            blocks.merge(newBlocks) { $1 }
        } else { sealed = earlierSealed }
        (earlier, earlierSealed) = ([], [:])
    }

    // Lets go of removed items after everything was read again. Nothing else may use them.
    func takeRemoved() -> [Node] {
        var known = Set<ObjectIdentifier>()
        func add(_ node: Node) { known.insert(ObjectIdentifier(node)); contents(node).forEach(add) }
        withLargeStack { add(self.root) }
        links = links.filter { known.contains($0.key) }
        blocks = blocks.filter { known.contains($0.key) }
        sealed = sealed.filter { known.contains($0.key) }
        defer { removed = [] }
        return removed
    }

    // A stopped scan can leave folders that were never read.
    func endReading() { (reading, stats) = ([:], []) }

    // Adds folders and updates the totals of all folders around them. Hard links and clones count in full until the scan is done.
    func add(_ folders: [FolderContents], extensions names: [String], logical: Bool) {
        guard !folders.isEmpty else { return }
        useLogical = logical
        extensions = names
        learn(names)
        if groups.isEmpty { groups = Category.allCases.map { CategoryStat(id: $0) } }
        for index in stats.count..<max(stats.count, names.count) { stats.append(TypeStat(id: Int32(index), name: names[index])) }
        var changed = [Node]()
        for folder in folders {
            setContents(folder.node, folder.children)
            folder.node.flags.formUnion(folder.flags)
            if !folder.sealed {
                let place = Category.Place(folder.node)
                for child in folder.children where child.isLeaf {
                    stats[Int(child.type)].count(child)
                    count(child, place)
                }
            }
            for child in folder.reading { reading[ObjectIdentifier(child)] = Reading() }
            let part = 1 / Double(folder.reading.count + 1)
            reading[ObjectIdentifier(folder.node)]?.part = part
            var gain = part
            let inside = folder.children.count - folder.files
            var node: Node? = folder.node
            while let current = node {
                current.physical = current.physical.adding(folder.physical)
                current.logical = current.logical.adding(folder.logical)
                current.files += Int32(folder.files)
                current.folders += Int32(inside)
                let id = ObjectIdentifier(current)
                if var state = reading[id] {
                    if current !== folder.node { gain *= state.part }
                    state.pending += folder.reading.count - 1
                    state.done = min(1, state.done + gain)
                    if !state.changed { state.changed = true; changed.append(current) }
                    reading[id] = state.pending > 0 ? state : nil
                }
                node = current.parent
            }
        }
        for node in changed {
            node.sortChildren(logical)
            reading[ObjectIdentifier(node)]?.changed = false
        }
        rank(stats)
    }

    func remove(_ nodes: [Node]) {
        for (_, group) in Dictionary(grouping: nodes.filter { $0.parent != nil && $0.isAlive }, by: { ObjectIdentifier($0.parent!) }) {
            let parent = group[0].parent!
            let ids = Set(group.map(ObjectIdentifier.init))
            parent.children.removeAll { ids.contains(ObjectIdentifier($0)) }
            for node in group {
                node.flags.insert(.removed)
                forget(node)
            }
            removed += group
        }
    }

    // Removed files no longer take part in counting shared blocks.
    private func forget(_ node: Node) {
        guard !blocks.isEmpty || !sealed.isEmpty else { return }
        node.visit { item in
            if item.isLeaf { blocks[ObjectIdentifier(item)] = nil } else if item.flags.contains(.sealed) { contents(item).forEach(forget) }
        }
    }

    // Takes in folders that were read again. Folders inside them that are still the same keep their contents.
    func apply(_ folders: [FolderContents], extensions names: [String], links newLinks: [ObjectIdentifier: HardLink], blocks newBlocks: [ObjectIdentifier: BlockMap]) {
        extensions = names
        links.merge(newLinks) { $1 }
        blocks.merge(newBlocks) { $1 }
        for folder in folders where folder.node.isAlive {
            var old = [String: Node]()
            for node in contents(folder.node) where node.isReal { old[node.name] = node }
            let items = folder.children.map { fresh -> Node in
                guard let known = old[fresh.name], known.kind == fresh.kind, known.isLeaf || folder.kept.contains(ObjectIdentifier(fresh)),
                      known.flags.contains(.sealed) == fresh.flags.contains(.sealed) else { return fresh }
                // Lists and selections hold on to the known item, so that one gets the new values.
                old[fresh.name] = nil
                (known.physical, known.logical, known.modified, known.type, known.owner, known.mode) = (fresh.physical, fresh.logical, fresh.modified, fresh.type, fresh.owner, fresh.mode)
                if known.isLeaf {
                    known.flags = fresh.flags
                    links[ObjectIdentifier(known)] = links.removeValue(forKey: ObjectIdentifier(fresh))
                    blocks[ObjectIdentifier(known)] = blocks.removeValue(forKey: ObjectIdentifier(fresh))
                } else { known.flags = known.flags.intersection([.unreadable, .cloudOnly, .sealed]).union(fresh.flags) }
                return known
            }
            for node in old.values {
                node.flags.insert(.removed)
                forget(node)
                removed.append(node)
            }
            setContents(folder.node, items)
            folder.node.flags.subtract([.unreadable, .cloudOnly])
            folder.node.flags.formUnion(folder.flags)
        }
    }

    // Swaps a folder for a newer scan of the same path and returns the new folder.
    func replace(_ old: Node, with scan: FileTree) -> Node {
        var map = [Int32](repeating: 0, count: scan.extensions.count)
        var known = Dictionary(extensions.enumerated().map { ($1, Int32($0)) }, uniquingKeysWith: { first, _ in first })
        for (index, name) in scan.extensions.enumerated() {
            if let id = known[name] { map[index] = id } else {
                map[index] = Int32(extensions.count)
                known[name] = map[index]
                extensions.append(name)
            }
        }
        for contents in [scan.root.children] + scan.sealed.values { for node in contents { node.visit { if $0.isLeaf { $0.type = map[Int($0.type)] } } } }
        let fresh = old.flags.contains(.root) ? scan.root : Node.make(old.name, old.kind)
        if fresh !== scan.root {
            fresh.children = scan.root.children
            for child in fresh.children { child.parent = fresh }
            fresh.modified = scan.root.modified
            fresh.owner = scan.root.owner
            fresh.mode = scan.root.mode
            // Only the folder around it tells that a folder is hidden.
            fresh.flags = scan.root.flags.subtracting(.root).union(old.flags.intersection(.hidden))
            if !fresh.isLeaf { fresh.type = scan.root.type }
            if let contents = scan.sealed.removeValue(forKey: ObjectIdentifier(scan.root)) {
                for child in contents { child.parent = fresh }
                sealed[ObjectIdentifier(fresh)] = contents
            }
        }
        sealed.merge(scan.sealed) { $1 }
        scan.removed.append(scan.root)
        removed.append(old)
        old.flags.insert(.removed)
        forget(old)
        fresh.parent = old.parent
        if let parent = old.parent, let index = parent.children.firstIndex(where: { $0 === old }) { parent.children[index] = fresh }
        links.merge(scan.links) { $1 }
        blocks.merge(scan.blocks) { $1 }
        if old.kind == .volume, let space = scan.spaces[ObjectIdentifier(scan.root)] { spaces[ObjectIdentifier(fresh)] = space }
        return fresh
    }

    // A copy of one folder that is a scan of its own. Its totals are only right after recompute().
    func part(_ node: Node) -> FileTree {
        let top = Node.make(node.path, node.kind), result = FileTree(root: top, extensions: extensions)
        func copy(_ old: Node, _ new: Node) {
            (new.physical, new.logical, new.modified, new.type, new.owner, new.mode, new.flags) = (old.physical, old.logical, old.modified, old.type, old.owner, old.mode, old.flags)
            if old.flags.contains(.hardlink) { result.links[ObjectIdentifier(new)] = links[ObjectIdentifier(old)] }
            if let map = blocks[ObjectIdentifier(old)] { result.blocks[ObjectIdentifier(new)] = map }
            guard !old.isLeaf else { return }
            result.setContents(new, contents(old).filter(\.isReal).map { child in
                let fresh = Node.make(child.name, child.kind)
                fresh.parent = new
                copy(child, fresh)
                return fresh
            })
        }
        copy(node, top)
        // Only the folder around it tells that a folder is hidden.
        top.flags = top.flags.subtracting(.hidden).union(.root)
        if let space = spaces[ObjectIdentifier(node)] { result.spaces[ObjectIdentifier(top)] = space }
        result.origin = origin?.part(top.name)
        (result.scanned, result.incomplete, result.imported, result.minimum) = (scanned, incomplete, imported, minimum)
        return result
    }

    func find(_ path: String) -> Node? {
        let parts = path.pathParts
        for start in roots {
            if path == start.name { return start }
            let prefix = start.name.pathParts
            guard path.utf8.first == start.name.utf8.first, parts.starts(with: prefix) else { continue }
            var node = start
            var found = true
            for part in parts.dropFirst(prefix.count) {
                guard let next = node.child(part) else { found = false; break }
                node = next
            }
            if found { return node }
        }
        return nil
    }

    func largest(_ count: Int) -> [Node] {
        var result = [Node]()
        var limit: Int64 = 0
        root.visit { node in
            guard node.kind == .file, node.size(useLogical) > limit else { return }
            result.append(node)
            if result.count >= count * 4 {
                result.sort { $0.size(useLogical) > $1.size(useLogical) }
                result.removeLast(result.count - count)
                limit = result.last!.size(useLogical)
            }
        }
        result.sort { $0.size(useLogical) > $1.size(useLogical) }
        return Array(result.prefix(count))
    }
}

extension Node {
    // The same bytes nearly always, and otherwise the same characters.
    func child(_ name: String) -> Node? {
        children.first { $0.withName { $0.elementsEqual(name.utf8) } } ?? (name.utf8.allSatisfy { $0 < 128 } ? nil : children.first { $0.name == name })
    }

    // Parents come before their children.
    func visit(_ body: (Node) -> Void) {
        body(self)
        for child in children { child.visit(body) }
    }

    func search(_ body: (Node) -> Bool) -> Bool {
        guard body(self) else { return false }
        for child in children { guard child.search(body) else { return false } }
        return true
    }

    fileprivate func sortChildren(_ logical: Bool) { Node.sort(&children, logical) }

    static func sort(_ children: inout [Node], _ logical: Bool) {
        guard children.count > 1 else { return }
        for index in 1..<children.count where children[index - 1].size(logical) < children[index].size(logical) {
            children.sort { first, second in
                let left = first.size(logical), right = second.size(logical)
                return left == right ? first.name < second.name : left > right
            }
            return
        }
    }
}

// Groups files by what they are for, with all parts of an app and of macOS together.
enum Category: Int, CaseIterable, Codable, Identifiable {
    case photos, videos, music, documents, archives, code, apps, system, other
    var id: Self { self }

    var title: String {
        switch self {
        case .photos: String(localized: "Photos")
        case .videos: String(localized: "Videos")
        case .music: String(localized: "Music and Audio")
        case .documents: String(localized: "Documents")
        case .archives: String(localized: "Archives and Disk Images")
        case .code: String(localized: "Code")
        case .apps: String(localized: "Apps")
        case .system: "macOS"
        case .other: String(localized: "Other Files")
        }
    }

    var icon: String {
        switch self {
        case .photos: "photo"
        case .videos: "film"
        case .music: "music.note"
        case .documents: "doc.text"
        case .archives: "shippingbox"
        case .code: "chevron.left.forwardslash.chevron.right"
        case .apps: "app"
        case .system: "gearshape.2"
        case .other: "doc"
        }
    }

    private static let types: [String: Category] = {
        let lists: [Category: String] = [
            .photos: "jpg jpeg png heic heif gif tif tiff bmp webp raw dng cr2 cr3 nef arw orf rw2 raf psd psb ai svg eps ico icns avif jxl xcf afphoto afdesign sketch fig indd",
            .videos: "mov mp4 m4v avi mkv webm mpg mpeg wmv flv 3gp mts m2ts vob ogv mxf r3d braw prproj",
            .music: "mp3 m4a aac wav aif aiff flac alac ogg opus wma caf mid midi m4b m4p amr aup3 als sf2 exs",
            .documents: "pdf doc docx xls xlsx ppt pptx pages numbers key txt rtf rtfd md epub mobi odt ods odp csv tsv tex eml emlx vcf ics one",
            .archives: "zip gz tgz tar bz2 xz 7z rar zst lz4 lzma dmg iso pkg mpkg xip sparseimage sparsebundle cpio cab msi exe deb rpm img vmdk qcow2 vdi vhd vhdx ipa ipsw apk",
            .code: "swift m mm c cc cpp cxx h hh hpp cs java kt kts scala go rs py pyc ipynb rb php pl lua r jl js jsx mjs cjs ts tsx vue svelte html htm css scss sass less json yaml yml toml xml xsd sh bash zsh fish sql gradle cmake make o a rlib rmeta d class jar war wasm map lock pack idx pcm swiftmodule swiftdoc dsym node whl gem crate"
        ]
        return Dictionary(lists.flatMap { kind, names in names.split(separator: " ").map { (String($0), kind) } }, uniquingKeysWith: { first, _ in first })
    }()
    static func of(_ suffix: String) -> Category { types[suffix] ?? .other }

    // Everything inside an app belongs to the app, whatever its type is.
    enum Place {
        case usual, app, system

        var category: Category? { self == .app ? .apps : self == .system ? .system : nil }
        private static let folders: Set<String> = ["System", "usr", "bin", "sbin", "private", "cores"]
        private static let endings = [".app", ".framework", ".appex", ".bundle", ".kext", ".plugin"]

        init(_ node: Node) {
            var place = Place.usual, chain = [Node](), next: Node? = node
            while let current = next, current.kind != .computer { chain.append(current); next = current.parent }
            for item in chain.reversed() where !item.isLeaf { place = place.inside(item) }
            self = place
        }

        @inline(never)
        func inside(_ folder: Node) -> Place {
            guard self == .usual else { return self }
            if folder.flags.contains(.root) {
                if folder.name.hasPrefix("/System/") && !folder.name.hasPrefix("/System/Volumes/Data") || folder.name.hasPrefix("/usr/") { return .system }
                return folder.name.contains(".app/") || folder.name.hasSuffix(".app") ? .app : .usual
            }
            if let parent = folder.parent, parent.withName({ $0.count == 1 && $0[0] == UInt8(ascii: "/") }), Self.folders.contains(folder.name) { return .system }
            return folder.withName { $0.contains(UInt8(ascii: ".")) } && Self.endings.contains(where: folder.name.hasSuffix) ? .app : .usual
        }
    }
}

struct CategoryStat: Identifiable {
    let id: Category
    var files = 0
    var physical: Int64 = 0
    var logical: Int64 = 0
    func size(_ logical: Bool) -> Int64 { logical ? self.logical : physical }
}

enum Palette {
    static let other = rgb(153, 153, 153)

    // The colors and equal brightness come from WinDirStat.
    static let cushion: [UInt32] = [
        (0, 0, 255), (255, 0, 0), (0, 255, 0), (255, 255, 0), (0, 255, 255), (255, 0, 255), (255, 170, 0), (0, 85, 255), (255, 0, 85),
        (85, 255, 0), (170, 0, 255), (0, 255, 85), (255, 0, 170), (0, 170, 255), (255, 85, 0), (0, 255, 170), (85, 0, 255), (255, 255, 255)
    ].map { bright($0, $1, $2) }

    static let branches: [UInt32] = [
        (79, 157, 232), (71, 173, 128), (230, 159, 0), (213, 94, 0), (168, 135, 224), (86, 180, 233), (204, 121, 167), (230, 205, 70)
    ].map { rgb($0, $1, $2) }

    static func rgb(_ red: Int, _ green: Int, _ blue: Int) -> UInt32 { UInt32(red) << 16 | UInt32(green) << 8 | UInt32(blue) }

    static func parts(_ color: UInt32) -> (red: Float, green: Float, blue: Float) {
        (Float(color >> 16 & 255), Float(color >> 8 & 255), Float(color & 255))
    }

    static func bright(_ red: Int, _ green: Int, _ blue: Int, _ level: Double = 0.6) -> UInt32 {
        let factor = 3 * level * 255 / Double(red + green + blue)
        var parts = (Int(Double(red) * factor), Int(Double(green) * factor), Int(Double(blue) * factor))
        normalize(&parts.0, &parts.1, &parts.2)
        return rgb(parts.0, parts.1, parts.2)
    }

    // Moves the excess of a saturated channel to the other two.
    @inline(__always) static func normalize(_ red: inout Int, _ green: inout Int, _ blue: inout Int) {
        @inline(__always) func spread(_ first: inout Int, _ second: inout Int, _ third: inout Int) {
            let half = (first - 255) / 2
            first = 255
            second += half
            third += half
            if second > 255 { third += second - 255; second = 255 }
            else if third > 255 { second += third - 255; third = 255 }
            second = min(second, 255)
            third = min(third, 255)
        }
        if red > 255 { spread(&red, &green, &blue) }
        else if green > 255 { spread(&green, &red, &blue) }
        else if blue > 255 { spread(&blue, &red, &green) }
    }
}
