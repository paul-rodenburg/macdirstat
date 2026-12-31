import AppKit
import CoreServices
import CryptoKit
import Darwin
import Foundation
import Observation

final class TaskProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var done: Int64 = 0
    private var total: Int64 = 0
    private var cancelled = false
    private var found = 0
    // Files found so far, for work without a known end.
    var files: Int { lock.withLock { found } }
    func count(_ files: Int) { lock.withLock { found = files } }
    var fraction: Double? { lock.withLock { total > 0 ? min(1, Double(done) / Double(total)) : nil } }
    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() { lock.withLock { cancelled = true } }
    func expect(_ bytes: Int64) { lock.withLock { done = 0; total = bytes } }
    func add(_ bytes: Int64) { lock.withLock { done += bytes } }
}

enum DuplicateHash: String, CaseIterable {
    case sha256 = "SHA-256", sha384 = "SHA-384", sha512 = "SHA-512"

    static var current: Self {
        Self(rawValue: UserDefaults.standard.string(forKey: "duplicateHash") ?? "") ?? .sha256
    }
}

final class DuplicateGroup {
    let algorithm: DuplicateHash
    let hash: String
    let size: Int64
    var files: [Node]
    // Files with the same clone ID already share their blocks on APFS.
    var clones: [ObjectIdentifier: UInt64]
    // The full size on disk. A clone counts as zero in the scan, because its blocks belong to another file.
    let disk: [ObjectIdentifier: Int64]

    init(algorithm: DuplicateHash, hash: String, size: Int64, files: [Node], clones: [ObjectIdentifier: UInt64], disk: [ObjectIdentifier: Int64] = [:]) {
        self.disk = disk
        self.algorithm = algorithm
        self.hash = hash
        self.size = size
        self.files = files
        self.clones = clones
    }

    func isShared(_ node: Node) -> Bool {
        guard let id = clones[ObjectIdentifier(node)] else { return false }
        return files.contains { $0 !== node && clones[ObjectIdentifier($0)] == id }
    }

    // Disk space that would be free if one copy stayed.
    var reclaimable: Int64 {
        var seen = Set<UInt64>(), sizes = [Int64]()
        for file in files {
            if let id = clones[ObjectIdentifier(file)], !seen.insert(id).inserted { continue }
            sizes.append(disk[ObjectIdentifier(file)] ?? file.physical)
        }
        return sizes.total { $0 } - (sizes.max() ?? 0)
    }
    var physical: Int64 { files.total(\.physical) }
}

enum Duplicates {
    // Files of "below" bytes and more are left out, for when those were compared before.
    static func find(in root: Node, minimum: Int64, below: Int64 = .max, algorithm: DuplicateHash = .sha256, progress: TaskProgress) -> [DuplicateGroup] {
        _ = Unused.keepDates
        var sizes = [Int64: [Node]]()
        let finished = root.search { node in
            if node.kind == .file, node.logical >= max(1, minimum), node.logical < below, node.flags.isDisjoint(with: [.symlink, .sharedLink, .cloudOnly, .unreadable]) {
                sizes[node.logical, default: []].append(node)
            }
            return !progress.isCancelled
        }
        guard finished else { return [] }
        let candidates = sizes.values.filter { $0.count > 1 }.flatMap { $0 }
        let head: Int64 = 128 * 1024
        // Most files with equal sizes already differ at the start.
        progress.expect(candidates.total { min($0.logical, head) })
        let quick = grouped(candidates, limit: head, algorithm, progress)
        let small = quick.filter { $0.files[0].logical <= head }
        let large = quick.filter { $0.files[0].logical > head }.flatMap(\.files)
        progress.expect(large.total(\.logical))
        let groups = small + grouped(large, limit: nil, algorithm, progress)
        guard !progress.isCancelled else { return [] }
        return groups.map { group in
            let files = group.files.sorted { ($0.modified, $0.name) < ($1.modified, $1.name) }
            var clones = [ObjectIdentifier: UInt64]()
            var disk = [ObjectIdentifier: Int64]()
            for file in files {
                let path = file.path
                var info = stat()
                clones[ObjectIdentifier(file)] = cloneID(path)
                if lstat(path, &info) == 0 { disk[ObjectIdentifier(file)] = Int64(info.st_blocks) * 512 }
            }
            return DuplicateGroup(algorithm: algorithm, hash: group.hash, size: files[0].logical, files: files, clones: clones, disk: disk)
        }.sorted { ($0.reclaimable, $0.physical) > ($1.reclaimable, $1.physical) }
    }

    private struct Key: Hashable { let size: Int64; let hash: String }

    private static func grouped(_ files: [Node], limit: Int64?, _ algorithm: DuplicateHash, _ progress: TaskProgress) -> [(hash: String, files: [Node])] {
        let lock = NSLock()
        var result = [Key: [Node]]()
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 6
        for start in stride(from: 0, to: files.count, by: 32) {
            queue.addOperation {
                avoidCloudDownloads()
                for file in files[start..<min(start + 32, files.count)] {
                    guard !progress.isCancelled else { return }
                    guard let hash = hash(file.path, algorithm: algorithm, limit: limit, progress) else { continue }
                    lock.withLock { result[Key(size: file.logical, hash: hash), default: []].append(file) }
                }
            }
        }
        queue.waitUntilAllOperationsAreFinished()
        return result.filter { $1.count > 1 }.map { ($0.hash, $1) }
    }

    static func hash(_ path: String, algorithm: DuplicateHash = .sha256, limit: Int64? = nil, _ progress: TaskProgress? = nil) -> String? {
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        _ = fcntl(descriptor, F_NOCACHE, 1)
        switch algorithm {
        case .sha256: return digest(SHA256(), descriptor, limit, progress)
        case .sha384: return digest(SHA384(), descriptor, limit, progress)
        case .sha512: return digest(SHA512(), descriptor, limit, progress)
        }
    }

    private static func digest<H: HashFunction>(_ initial: H, _ descriptor: Int32, _ limit: Int64?, _ progress: TaskProgress?) -> String? {
        var hasher = initial
        var left = limit ?? .max
        let size = 1 << 20
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 4096)
        defer { buffer.deallocate() }
        while left > 0 {
            if progress?.isCancelled == true { return nil }
            let count = read(descriptor, buffer, Int(min(Int64(size), left)))
            if count < 0 { return nil }
            if count == 0 { break }
            hasher.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: count))
            left -= Int64(count)
            progress?.add(Int64(count))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func cloneID(_ path: String) -> UInt64? {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.forkattr = attrgroup_t(ATTR_CMNEXT_CLONEID)
        var result = (UInt32(0), UInt32(0), UInt32(0))
        let status = getattrlist(path, &request, &result, 12, UInt32(FSOPT_ATTR_CMN_EXTENDED | FSOPT_NOFOLLOW))
        let id = UInt64(result.2) << 32 | UInt64(result.1)
        return status == 0 && result.0 == 12 && id != 0 ? id : nil
    }
}

// Folders with the same names, structure and contents. Icons of folders and notes of Finder don’t count.
enum DuplicateFolders {
    private static let ignored: Set<String> = [".DS_Store", ".localized", "Icon\r"]

    static func find(in root: Node, minimum: Int64, algorithm: DuplicateHash = .sha256, progress: TaskProgress) -> [DuplicateGroup] {
        _ = Unused.keepDates
        // Each different combination of names and sizes gets a number, starting with the deepest folders.
        var numbers = [String: Int](), folders = [Int: [Node]]()
        func shape(_ node: Node) -> (id: Int, size: Int64)? {
            guard !progress.isCancelled, node.flags.isDisjoint(with: [.unreadable, .cloudOnly, .skippedMount, .sealed]) else { return nil }
            var parts = [String](), size: Int64 = 0, complete = true
            for child in node.children where child.isReal && !ignored.contains(child.name) {
                if child.isLeaf {
                    guard child.flags.isDisjoint(with: [.unreadable, .cloudOnly]) else { complete = false; continue }
                    parts.append("\(child.flags.contains(.symlink) ? "l" : "f")\(child.logical)/" + child.name)
                    size = size.adding(child.logical)
                } else if let inner = shape(child) { parts.append("d\(inner.id)/" + child.name); size = size.adding(inner.size) } else { complete = false }
            }
            guard complete, !node.flags.contains(.root), node.kind == .folder else { return nil }
            let key = parts.sorted().joined(separator: "\n")
            let id = numbers[key] ?? numbers.count
            numbers[key] = id
            if size >= max(1, minimum) { folders[id, default: []].append(node) }
            return (id, size)
        }
        for node in root.kind == .computer ? root.children : [root] { _ = shape(node) }

        // Compare the start of large files first, because most differences show there.
        let head: Int64 = 128 * 1024
        var groups = folders.values.filter { $0.count > 1 }, result = [ObjectIdentifier: String]()
        for limit in [head, nil] {
            var files = [ObjectIdentifier: Node]()
            for group in groups { for folder in group { folder.visit { if $0.isLeaf, !ignored.contains($0.name) { files[ObjectIdentifier($0)] = $0 } } } }
            let hashes = hash(Array(files.values), limit: limit, algorithm, progress)
            guard !progress.isCancelled else { return [] }
            var digests = [ObjectIdentifier: String]()
            func digest(_ node: Node) -> String {
                if node.isLeaf { return hashes[ObjectIdentifier(node)] ?? "unreadable \(ObjectIdentifier(node))" }
                if let known = digests[ObjectIdentifier(node)] { return known }
                let text = node.children.filter { $0.isReal && !ignored.contains($0.name) }.map { digest($0) + "/" + $0.name }.sorted().joined(separator: "\n")
                let result = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
                digests[ObjectIdentifier(node)] = result
                return result
            }
            groups = groups.flatMap { Dictionary(grouping: $0, by: digest).values.filter { $0.count > 1 } }
            for group in groups { for folder in group { result[ObjectIdentifier(folder)] = digests[ObjectIdentifier(folder)] } }
        }
        // Folders inside duplicates that are in the same places say nothing new.
        var owner = [ObjectIdentifier: Int]()
        for (index, group) in groups.enumerated() { for folder in group { owner[ObjectIdentifier(folder)] = index } }
        return groups.filter { group in
            let parents = group.map { $0.parent.flatMap { owner[ObjectIdentifier($0)] } }
            // Copies of a folder inside one duplicate are still worth showing.
            return parents.contains(nil) || Set(parents).count > 1 || Set(group.compactMap { $0.parent.map(ObjectIdentifier.init) }).count < group.count
        }.map { group in
            let files = group.sorted { ($0.modified, $0.path) < ($1.modified, $1.path) }
            return DuplicateGroup(algorithm: algorithm, hash: result[ObjectIdentifier(files[0])] ?? "", size: files[0].logical, files: files, clones: [:])
        }.sorted { ($0.reclaimable, $0.size) > ($1.reclaimable, $1.size) }
    }

    private static func hash(_ files: [Node], limit: Int64?, _ algorithm: DuplicateHash, _ progress: TaskProgress) -> [ObjectIdentifier: String] {
        let lock = NSLock(), queue = OperationQueue()
        var result = [ObjectIdentifier: String]()
        queue.maxConcurrentOperationCount = 6
        progress.expect(files.total { min($0.logical, limit ?? .max) })
        for start in stride(from: 0, to: files.count, by: 32) {
            queue.addOperation {
                avoidCloudDownloads()
                for file in files[start..<min(start + 32, files.count)] {
                    guard !progress.isCancelled else { return }
                    let path = file.path
                    let hash = file.flags.contains(.symlink) ? (try? FileManager.default.destinationOfSymbolicLink(atPath: path)).map { "link " + $0 }
                        : Duplicates.hash(path, algorithm: algorithm, limit: limit, progress)
                    if let hash { lock.withLock { result[ObjectIdentifier(file)] = hash } }
                }
            }
        }
        queue.waitUntilAllOperationsAreFinished()
        return result
    }
}

// Large files that nobody opened or changed for a long time.
enum Unused {
    struct Item {
        let node: Node
        let used: Int64
    }

    static func find(in root: Node, minimum: Int64, before: Date, home: String = NSHomeDirectory(), progress: TaskProgress) -> [Item] {
        _ = Unused.keepDates
        let limit = Int64(before.timeIntervalSince1970)
        // Apps manage the files here on their own, and macOS doesn’t record when they use them.
        let library = home + "/Library", synced = [library + "/Mobile Documents", library + "/CloudStorage"]
        let system: Set<String> = ["/System", "/Library", "/private", "/usr", "/opt", "/bin", "/sbin", "/cores"]
        var result = [Item]()

        func check(_ node: Node, _ path: String, _ modified: Int64) {
            guard node.physical >= minimum, modified < limit, node.flags.isDisjoint(with: [.symlink, .cloudOnly, .unreadable]) else { return }
            let used = max(modified, lastUsed(path))
            if used < limit { result.append(Item(node: node, used: used)) }
        }
        func visit(_ node: Node, _ path: String) {
            guard !progress.isCancelled, node.physical >= minimum else { return }
            if node.isLeaf {
                if node.kind == .file { check(node, path, node.modified) }
                return
            }
            if system.contains(path) || path == library || node.name == ".Trash" {
                if path == library { for child in node.children where synced.contains(path + "/" + child.name) { visit(child, path + "/" + child.name) } }
                return
            }
            // An app or a photo library is one item for the person who uses it.
            if !node.flags.contains(.root), isPackage(node.name) {
                var newest = node.modified
                node.visit { if $0.isLeaf { newest = max(newest, $0.modified) } }
                return check(node, path, newest)
            }
            for child in node.children { visit(child, path == "/" ? "/" + child.name : path + "/" + child.name) }
        }
        if root.kind == .computer { for node in root.children { visit(node, node.name) } } else { visit(root, root.path) }
        return result.sorted { $0.node.physical > $1.node.physical }
    }

    static func isPackage(_ name: String) -> Bool {
        ["app", "photoslibrary", "musiclibrary", "tvlibrary", "imovielibrary", "fcpbundle", "logicx", "band", "sparsebundle", "bundle", "framework", "plugin", "pvm", "utm", "vmwarevm", "xcarchive", "rtfd", "key", "pages", "numbers"]
            .contains(Node.fileExtension(name))
    }

    // Reading files to compare them or to look into archives isn't using them. This also counts for the programs that MacDirStat starts.
    static let keepDates: Void = { _ = setiopolicy_np(IOPOL_TYPE_VFS_ATIME_UPDATES, IOPOL_SCOPE_PROCESS, IOPOL_ATIME_UPDATES_OFF) }()

    // Finder’s "last opened" date only covers files that were opened by an app, so other dates count too.
    static func lastUsed(_ path: String) -> Int64 {
        var info = stat()
        guard lstat(path, &info) == 0 else { return .max }
        var dates = [Int64(info.st_atimespec.tv_sec), Int64(info.st_birthtimespec.tv_sec)]
        if let item = MDItemCreate(nil, path as CFString) {
            for key in [kMDItemLastUsedDate, kMDItemDateAdded] {
                if let date = MDItemCopyAttribute(item, key) as? Date { dates.append(Int64(date.timeIntervalSince1970)) }
            }
        }
        return dates.max()!
    }
}

struct SearchQuery: Codable, Equatable {
    enum Mode: String, Codable, CaseIterable, Identifiable { case contains = "Contains", wildcard = "Wildcard", regex = "Regular Expression"; var id: Self { self } }
    enum Target: String, Codable, CaseIterable, Identifiable { case all = "Files and Folders", files = "Files", folders = "Folders"; var id: Self { self } }
    var text = ""
    var mode = Mode.contains
    var target = Target.all
    var wholePath = false
    var caseSensitive = false
    var minimum: Int64 = 0
    var maximum: Int64 = 0
    var owner = ""
    var category: Category?
    // The name of a Finder tag. Empty finds everything that has a tag.
    var tag: String?

    static let limit = 50_000

    func run(in root: Node, logical: Bool, tree: FileTree? = nil, progress: TaskProgress) throws -> [Node] {
        var regex: NSRegularExpression?
        if mode == .regex, !text.isEmpty { regex = try NSRegularExpression(pattern: text, options: caseSensitive ? [] : .caseInsensitive) }
        let folded = caseSensitive ? text : text.lowercased()
        let ascii = folded.utf8.allSatisfy { $0 < 128 }
        var result = [Node]()
        _ = root.search { node in
            guard node.isReal, !node.flags.contains(.root) else { return !progress.isCancelled }
            let size = node.size(logical)
            guard target == .all || (target == .files) == node.isLeaf, size >= minimum, maximum == 0 || size <= maximum,
                  owner.isEmpty || Owners.name(node.owner).localizedCaseInsensitiveContains(owner) else { return !progress.isCancelled }
            if let category { guard node.isLeaf, tree?.category(node) == category else { return !progress.isCancelled } }
            let value = wholePath ? node.path : node.name
            let match: Bool
            if text.isEmpty { match = true } else {
                switch mode {
                case .contains:
                    // Comparing bytes is much faster than comparing characters for plain searches.
                    match = ascii ? Self.contains(value, folded, caseSensitive)
                        : value.range(of: text, options: caseSensitive ? [] : .caseInsensitive) != nil
                case .wildcard: match = fnmatch(text, value, caseSensitive ? 0 : FNM_CASEFOLD) == 0
                case .regex: match = regex!.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil
                }
            }
            if match { result.append(node) }
            return !progress.isCancelled && (tag != nil || result.count < Self.limit)
        }
        if let tag { result = Self.tagged(result, tag, progress) }
        return result.sorted { $0.size(logical) > $1.size(logical) }
    }

    // A scan doesn’t read tags, because that takes a moment for each file. So this comes after all other conditions.
    private static func tagged(_ nodes: [Node], _ tag: String, _ progress: TaskProgress) -> [Node] {
        let size = 512, lock = NSLock()
        var result = [Node]()
        progress.expect(Int64(nodes.count))
        DispatchQueue.concurrentPerform(iterations: (nodes.count + size - 1) / size) { part in
            guard !progress.isCancelled, lock.withLock({ result.count < limit }) else { return }
            let some = nodes[part * size..<min((part + 1) * size, nodes.count)]
            let found = some.filter { node in FinderTags.read(node.path).contains { tag.isEmpty || $0.name == tag } }
            lock.withLock { result += found }
            progress.add(Int64(some.count))
        }
        return Array(result.prefix(limit))
    }

    private static func contains(_ value: String, _ needle: String, _ exact: Bool) -> Bool {
        let result = needle.withCString { needle in value.withCString { exact ? strstr($0, needle) != nil : strcasestr($0, needle) != nil } }
        return result
    }
}

// A search with a name, which stays in the sidebar.
struct SavedSearch: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var query: SearchQuery
}

@MainActor @Observable
final class SavedSearches {
    static let shared = SavedSearches()
    private let defaults: UserDefaults
    var items: [SavedSearch] { didSet { defaults.set(try? JSONEncoder().encode(items), forKey: "savedSearches") } }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        items = defaults.data(forKey: "savedSearches").flatMap { try? JSONDecoder().decode([SavedSearch].self, from: $0) } ?? []
    }

    func add(_ name: String, _ query: SearchQuery) -> SavedSearch {
        let item = SavedSearch(name: name, query: query)
        items.append(item)
        return item
    }

    // Asks for the name of a search. Returns nil when the person cancels.
    static func askName(_ name: String, title: String = String(localized: "Name of this search")) -> String? {
        let alert = NSAlert(), field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        alert.messageText = title
        field.stringValue = name
        alert.accessoryView = field
        alert.addButton(withTitle: String(localized: "Save"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    func rename(_ id: UUID, _ name: String) { if let index = items.firstIndex(where: { $0.id == id }) { items[index].name = name } }
    func remove(_ id: UUID) { items.removeAll { $0.id == id } }
}

enum Owners {
    private static let lock = NSLock()
    private static var names = [UInt32: String]()
    static func name(_ id: UInt32) -> String {
        lock.withLock {
            if let name = names[id] { return name }
            let name = getpwuid(id).map { String(cString: $0.pointee.pw_name) } ?? String(id)
            names[id] = name
            return name
        }
    }
}

enum Permissions {
    static func text(_ node: Node) -> String {
        let mode = node.mode
        var result = node.isLeaf ? (node.flags.contains(.symlink) ? "l" : "-") : "d"
        for (shift, special, letter) in [(6, UInt16(0o4000), "s"), (3, 0o2000, "s"), (0, 0o1000, "t")] {
            let bits = mode >> UInt16(shift)
            result += bits & 4 != 0 ? "r" : "-"
            result += bits & 2 != 0 ? "w" : "-"
            result += mode & special != 0 ? (bits & 1 != 0 ? letter : letter.uppercased()) : bits & 1 != 0 ? "x" : "-"
        }
        return result
    }

    static func reason(_ node: Node) -> String? {
        guard node.kind == .file || node.kind == .folder, !node.flags.contains(.symlink) else { return nil }
        if node.flags.contains(.unreadable) { return String(localized: "Can’t be read") }
        if node.isLeaf, node.mode & 0o6000 != 0 { return node.mode & 0o4000 != 0 ? String(localized: "Runs as its owner") : String(localized: "Runs as its group") }
        if node.mode & 0o002 != 0, node.mode & 0o1000 == 0 { return String(localized: "Everyone can write") }
        if let parent = node.parent, parent.kind != .computer, parent.owner != node.owner { return String(localized: "Owner differs from its folder") }
        return nil
    }

    static func find(in root: Node, progress: TaskProgress) -> [Node] {
        var result = [Node]()
        _ = root.search { node in
            if reason(node) != nil { result.append(node) }
            return !progress.isCancelled && result.count < SearchQuery.limit
        }
        return result
    }

    static func accessList(_ path: String) -> String? {
        guard let list = acl_get_link_np(path, ACL_TYPE_EXTENDED) else { return nil }
        defer { acl_free(UnsafeMutableRawPointer(list)) }
        guard let text = acl_to_text(list, nil) else { return nil }
        defer { acl_free(text) }
        // Each line holds a group or user, its UUID, name, ID, rule and rights.
        return String(cString: text).split(separator: "\n").dropFirst().map { line in
            let parts = line.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count >= 6 else { return String(line) }
            return "\(parts[2]) \(parts[4].replacingOccurrences(of: ",", with: " ")) \(parts[5].replacingOccurrences(of: ",", with: ", "))"
        }.joined(separator: "\n")
    }
}
