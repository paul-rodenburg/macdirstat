import Foundation

// Keeps a small copy of each finished scan, so later scans can be compared with it.
// It only holds items of at least 1 MB, which makes a copy of a whole disk about as large as a photo.
enum History {
    static let minimum: Int64 = 1_000_000
    static let limit = 20

    struct Entry: Codable, Identifiable, Hashable {
        let id: UUID
        let date: Date
        let paths: [String]
        let size: Int64
        let items: Int
    }

    private static let lock = NSLock()
    // Tests use a folder of their own.
    static var folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent(Bundle.main.bundleIdentifier ?? "MacDirStat").appendingPathComponent("History")

    static var isOn: Bool { UserDefaults.standard.object(forKey: "keepHistory") as? Bool ?? true }

    private static var index: URL { folder.appendingPathComponent("index.json") }
    private static func file(_ id: UUID) -> URL { folder.appendingPathComponent(id.uuidString + ".scan") }
    private static func read() -> [Entry] { (try? Data(contentsOf: index)).flatMap { try? JSONDecoder().decode([Entry].self, from: $0) } ?? [] }

    // The newest scans of the same locations come first.
    static func entries(_ paths: [String]? = nil) -> [Entry] {
        let wanted = paths.map { $0.sorted() }
        return lock.withLock { read() }.filter { wanted == nil || $0.paths.sorted() == wanted }.sorted { $0.date > $1.date }
    }

    // Works with bytes, because Swift sees a return and a new line as one character. Icons of folders have a name that ends with a return.
    private static let slash = UInt8(ascii: "\\"), line = UInt8(ascii: "\n"), tab = UInt8(ascii: "\t"), letter = UInt8(ascii: "n")
    private static func escaped(_ name: String) -> String {
        guard name.utf8.contains(where: { $0 == slash || $0 == line }) else { return name }
        return String(decoding: name.utf8.flatMap { $0 == slash ? [slash, slash] : $0 == line ? [slash, letter] : [$0] }, as: UTF8.self)
    }

    private static func original(_ name: some Sequence<UInt8>) -> String {
        var bytes = [UInt8](), escaped = false
        for byte in name {
            if escaped { bytes.append(byte == letter ? line : byte); escaped = false } else if byte == slash { escaped = true } else { bytes.append(byte) }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    // Call this where the tree can’t change. The result can be written on any thread.
    static func rows(_ tree: FileTree) -> String {
        var text = ""
        func add(_ node: Node, _ depth: Int) {
            let name = escaped(node.name)
            text += "\(depth)\t\(node.kind.rawValue)\t\(node.physical)\t\(node.logical)\t\(node.modified)\t\(node.files)\t\(node.folders)\t\(name)\n"
            for child in node.children where child.isReal && max(child.physical, child.logical) >= minimum { add(child, depth + 1) }
        }
        add(tree.root, 0)
        return text
    }

    @discardableResult
    static func save(_ rows: String, paths: [String], date: Date, size: Int64, items: Int) throws -> Entry {
        let entry = Entry(id: UUID(), date: date, paths: paths, size: size, items: items)
        let data = try (Data(rows.utf8) as NSData).compressed(using: .lzfse) as Data
        return try lock.withLock {
            // Names of files are private, so only this user can read them.
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try data.write(to: file(entry.id), options: .atomic)
            let all = read() + [entry]
            let kept = keep(all)
            try JSONEncoder().encode(kept).write(to: index, options: .atomic)
            let ids = Set(kept.map(\.id))
            for old in all where !ids.contains(old.id) { try? FileManager.default.removeItem(at: file(old.id)) }
            return entry
        }
    }

    // Keeps the five newest scans of each location and one for each earlier day.
    static func keep(_ entries: [Entry]) -> [Entry] {
        Dictionary(grouping: entries) { $0.paths.sorted() }.values.flatMap { group in
            var days = Set<Date>(), result = [Entry]()
            for (position, entry) in group.sorted(by: { $0.date > $1.date }).enumerated() {
                let fresh = days.insert(Calendar.current.startOfDay(for: entry.date)).inserted
                if position < 5 || fresh { result.append(entry) }
            }
            return result.prefix(limit)
        }
    }

    static func load(_ entry: Entry) throws -> FileTree {
        let damaged = AppError(String(localized: "This earlier scan can’t be read."))
        guard let data = try? (NSData(contentsOf: file(entry.id)).decompressed(using: .lzfse)) as Data else { throw damaged }
        var open = [Node]()
        for row in data.split(separator: line) {
            let parts = row.split(separator: tab, maxSplits: 7, omittingEmptySubsequences: false)
            guard parts.count == 8 else { throw damaged }
            let numbers = parts.prefix(7).map { Int64(String(decoding: $0, as: UTF8.self)) ?? -1 }
            let depth = Int(numbers[0])
            guard open.isEmpty ? depth == 0 : (1...open.count).contains(depth), depth < FileTree.deepest, let kind = UInt8(exactly: numbers[1]).flatMap(Kind.init),
                  numbers[2] >= 0, numbers[3] >= 0 else { throw damaged }
            let node = Node.make(original(parts[7]), kind)
            (node.physical, node.logical, node.modified) = (numbers[2], numbers[3], numbers[4])
            (node.files, node.folders) = (Int32(clamping: max(0, numbers[5])), Int32(clamping: max(0, numbers[6])))
            open.removeLast(open.count - depth)
            if let parent = open.last { node.parent = parent; parent.children.append(node) }
            if open.isEmpty || open.last?.kind == .computer { node.flags.insert(.root) }
            open.append(node)
        }
        guard let root = open.first else { throw damaged }
        let tree = FileTree(root: root)
        tree.scanned = entry.date
        tree.imported = true
        tree.minimum = minimum
        return tree
    }

    static func clear() {
        lock.withLock {
            for entry in read() { try? FileManager.default.removeItem(at: file(entry.id)) }
            try? FileManager.default.removeItem(at: index)
        }
    }
}

// An item whose size is different in two scans.
final class Difference: Identifiable {
    enum Status { case added, removed, changed }
    let name: String
    let path: String
    let folder: Bool
    let status: Status
    let before: Int64
    let after: Int64
    // Nil for items without contents, so lists don’t show an arrow.
    let children: [Difference]?
    var change: Int64 { after - before }
    var id: ObjectIdentifier { ObjectIdentifier(self) }

    init(name: String, path: String, folder: Bool, status: Status, before: Int64, after: Int64, children: [Difference]?) {
        self.name = name
        self.path = path
        self.folder = folder
        self.status = status
        self.before = before
        self.after = after
        self.children = children
    }
}

enum Comparison {
    // Lists what changed between two scans. The largest changes come first.
    static func run(_ old: FileTree, _ new: FileTree, logical: Bool, progress: TaskProgress) -> [Difference] {
        // A scan from the history leaves out small items, so small changes would be guesses.
        let minimum = max(old.minimum, new.minimum, 1)
        func compare(_ left: Node?, _ right: Node?, _ path: String) -> Difference? {
            guard !progress.isCancelled, let node = right ?? left else { return nil }
            let before = left?.used(logical) ?? 0, after = right?.used(logical) ?? 0
            guard max(before, after) >= minimum else { return nil }
            var children = [Difference]()
            // The contents of a new or removed folder all changed in the same way, so the folder says enough.
            if let left, let right, !left.isLeaf || !right.isLeaf {
                children = pairs(left.children, right.children).compactMap { compare($0, $1, path == "/" ? "/" + ($1 ?? $0)!.name : path + "/" + ($1 ?? $0)!.name) }
            }
            guard abs(after - before) >= minimum || !children.isEmpty else { return nil }
            return Difference(name: node.displayName, path: path, folder: !node.isLeaf, status: left == nil ? .added : right == nil ? .removed : .changed,
                              before: before, after: after, children: children.isEmpty ? nil : children.sorted { abs($0.change) > abs($1.change) })
        }
        let single = old.roots.count == 1 && new.roots.count == 1
        let roots = single ? [(old.roots.first, new.roots.first)] : pairs(old.roots, new.roots)
        return roots.compactMap { compare($0, $1, ($1 ?? $0)!.name) }.sorted { abs($0.change) > abs($1.change) }
    }

    private struct Key: Hashable { let name: String; let leaf: Bool }

    private static func pairs(_ old: [Node], _ new: [Node]) -> [(Node?, Node?)] {
        // A server can have several items with the same name, such as a file and a folder.
        var known = [Key: [Node]](minimumCapacity: old.count)
        for node in old.reversed() where node.isReal { known[Key(name: node.name, leaf: node.isLeaf), default: []].append(node) }
        let result: [(Node?, Node?)] = new.filter(\.isReal).map { (known[Key(name: $0.name, leaf: $0.isLeaf)]?.popLast(), $0) }
        return result + known.values.joined().map { ($0, nil) }
    }

    // The deepest folders that grew by at least this much, so a message can name the cause instead of the whole disk.
    static func growth(_ items: [Difference], limit: Int64) -> [Difference] {
        items.flatMap { item -> [Difference] in
            guard item.folder else { return [] }
            let inside = growth(item.children ?? [], limit: limit)
            return inside.isEmpty && item.change >= limit ? [item] : inside
        }.sorted { $0.change > $1.change }
    }
}
