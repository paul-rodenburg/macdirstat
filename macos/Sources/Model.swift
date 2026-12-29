import Foundation

enum Kind: UInt8 { case file, folder, volume, computer, free, unknown }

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
}

// One file or folder. A scan can hold millions of these, so paths are derived from the parents.
final class Node {
    let name: String
    // Safe because FileTree keeps removed branches until the whole scan is closed.
    unowned(unsafe) var parent: Node?
    var children: [Node] = []
    var physical: Int64 = 0
    var logical: Int64 = 0
    var modified: Int64 = 0
    var files: Int32 = 0
    var folders: Int32 = 0
    var type: Int32 = 0
    var owner: UInt32 = 0
    var mode: UInt16 = 0
    var flags: Flags = []
    let kind: Kind

    init(_ name: String, _ kind: Kind) {
        self.name = name
        self.kind = kind
    }

    var isLeaf: Bool { kind == .file || kind == .free || kind == .unknown }
    var isReal: Bool { kind == .file || kind == .folder || kind == .volume }
    var items: Int { Int(files) + Int(folders) }
    func size(_ logical: Bool) -> Int64 { logical ? self.logical : physical }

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
        case .free: "Free Space"
        case .unknown: "Unknown"
        case .computer: "All Locations"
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
    var title: String { name.isEmpty ? "No extension" : "." + name }
    func size(_ logical: Bool) -> Int64 { logical ? self.logical : physical }
}

struct HardLink {
    let device: Int32
    let inode: UInt64
    let physical: Int64
}

struct VolumeSpace {
    var total: Int64
    var free: Int64
}

// The result of a scan. After it is handed over, only the main thread changes it, and never while a background task reads it.
final class FileTree {
    let root: Node
    var extensions: [String]
    var links: [ObjectIdentifier: HardLink]
    var spaces: [ObjectIdentifier: VolumeSpace]
    var types: [TypeStat] = []
    var colors: [UInt32] = []
    var scanned = Date()
    var incomplete = false
    var imported = false
    private(set) var unreadable = 0
    private(set) var useLogical = false
    private var showFree = false
    private var showUnknown = false
    private var removed: [Node] = []

    init(root: Node, extensions: [String] = [""], links: [ObjectIdentifier: HardLink] = [:], spaces: [ObjectIdentifier: VolumeSpace] = [:]) {
        self.root = root
        self.extensions = extensions
        self.links = links
        self.spaces = spaces
    }

    var roots: [Node] { root.kind == .computer ? root.children : [root] }

    // Bytes that belong to files, without the free and unknown blocks.
    func used(_ logical: Bool) -> Int64 {
        roots.reduce(0) { total, item in
            total + item.size(logical) - item.children.reduce(0) { $1.kind == .free || $1.kind == .unknown ? $0 + $1.physical : $0 }
        }
    }

    // Rebuilds totals, order, file types and shared hard links.
    func recompute(logical: Bool, free: Bool, unknown: Bool) {
        useLogical = logical
        showFree = free
        showUnknown = unknown
        unreadable = 0
        var stats = [TypeStat](repeating: TypeStat(id: 0, name: ""), count: extensions.count)
        for index in stats.indices { stats[index] = TypeStat(id: Int32(index), name: extensions[index]) }
        var seen = [Int32: Set<UInt64>]()
        stats.withUnsafeMutableBufferPointer { total(root, $0, &seen) }
        types = stats.filter { $0.files > 0 }.sorted { ($0.size(logical), $1.name) > ($1.size(logical), $0.name) }
        colors = [UInt32](repeating: Palette.other, count: extensions.count)
        for (index, color) in zip(types.indices, Palette.cushion) {
            types[index].color = color
            colors[Int(types[index].id)] = color
        }
    }

    private func total(_ node: Node, _ stats: UnsafeMutableBufferPointer<TypeStat>, _ seen: inout [Int32: Set<UInt64>]) {
        if node.kind == .volume {
            node.children.removeAll { $0.kind == .free || $0.kind == .unknown }
        }
        var physical: Int64 = 0, size: Int64 = 0
        var files: Int32 = 0, folders: Int32 = 0
        for child in node.children {
            if child.isLeaf {
                if child.flags.contains(.hardlink), let link = links[ObjectIdentifier(child)] {
                    let first = seen[link.device, default: []].insert(link.inode).inserted
                    child.physical = first ? link.physical : 0
                    if first { child.flags.remove(.sharedLink) } else { child.flags.insert(.sharedLink) }
                }
                files += 1
                let index = Int(child.type)
                stats[index].files += 1
                stats[index].physical += child.physical
                stats[index].logical += child.logical
            } else {
                total(child, stats, &seen)
                files += child.files
                folders += child.folders + 1
            }
            if child.flags.contains(.unreadable) { unreadable += 1 }
            physical += child.physical
            size += child.logical
        }
        if let space = spaces[ObjectIdentifier(node)] {
            func add(_ kind: Kind, _ bytes: Int64) {
                let item = Node(kind == .free ? "<Free Space>" : "<Unknown>", kind)
                item.parent = node
                item.physical = bytes
                item.logical = bytes
                node.children.append(item)
                physical += bytes
                size += bytes
            }
            let hidden = space.total - space.free - physical
            if showUnknown, hidden > 0 { add(.unknown, hidden) }
            if showFree, space.free > 0 { add(.free, space.free) }
        }
        node.physical = physical
        node.logical = size
        node.files = files
        node.folders = folders
        node.sortChildren(useLogical)
    }

    func remove(_ nodes: [Node]) {
        for (_, group) in Dictionary(grouping: nodes.filter { $0.parent != nil && $0.isAlive }, by: { ObjectIdentifier($0.parent!) }) {
            let parent = group[0].parent!
            let ids = Set(group.map(ObjectIdentifier.init))
            parent.children.removeAll { ids.contains(ObjectIdentifier($0)) }
            for node in group { node.flags.insert(.removed) }
            removed += group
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
        let fresh = old.flags.contains(.root) ? scan.root : Node(old.name, old.kind)
        if fresh !== scan.root {
            fresh.children = scan.root.children
            for child in fresh.children { child.parent = fresh }
            fresh.modified = scan.root.modified
            fresh.owner = scan.root.owner
            fresh.mode = scan.root.mode
            fresh.flags = scan.root.flags.subtracting(.root)
        }
        scan.removed.append(scan.root)
        removed.append(old)
        old.flags.insert(.removed)
        fresh.parent = old.parent
        if let parent = old.parent, let index = parent.children.firstIndex(where: { $0 === old }) { parent.children[index] = fresh }
        links.merge(scan.links) { $1 }
        if old.kind == .volume, let space = scan.spaces[ObjectIdentifier(scan.root)] { spaces[ObjectIdentifier(fresh)] = space }
        fresh.visit { if $0.isLeaf { $0.type = map[Int($0.type)] } }
        return fresh
    }

    func find(_ path: String) -> Node? {
        for start in roots {
            if path == start.name { return start }
            let prefix = start.name == "/" ? "/" : start.name + "/"
            guard path.hasPrefix(prefix) else { continue }
            var node = start
            var found = true
            for part in path.dropFirst(prefix.count).split(separator: "/") {
                guard let next = node.children.first(where: { $0.name == part }) else { found = false; break }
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

    fileprivate func sortChildren(_ logical: Bool) {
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
