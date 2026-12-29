import CryptoKit
import Darwin
import Foundation

final class TaskProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var done: Int64 = 0
    private var total: Int64 = 0
    private var cancelled = false
    var fraction: Double? { lock.withLock { total > 0 ? min(1, Double(done) / Double(total)) : nil } }
    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() { lock.withLock { cancelled = true } }
    func expect(_ bytes: Int64) { lock.withLock { done = 0; total = bytes } }
    func add(_ bytes: Int64) { lock.withLock { done += bytes } }
}

final class DuplicateGroup {
    let hash: String
    let size: Int64
    var files: [Node]
    // Files with the same clone ID already share their blocks on APFS.
    var clones: [ObjectIdentifier: UInt64]

    init(hash: String, size: Int64, files: [Node], clones: [ObjectIdentifier: UInt64]) {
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
            sizes.append(file.physical)
        }
        return sizes.reduce(0, +) - (sizes.max() ?? 0)
    }
    var physical: Int64 { files.reduce(0) { $0 + $1.physical } }
}

enum Duplicates {
    static func find(in root: Node, minimum: Int64, progress: TaskProgress) -> [DuplicateGroup] {
        var sizes = [Int64: [Node]]()
        let finished = root.search { node in
            if node.kind == .file, node.logical >= max(1, minimum), node.flags.isDisjoint(with: [.symlink, .sharedLink, .cloudOnly, .unreadable]) {
                sizes[node.logical, default: []].append(node)
            }
            return !progress.isCancelled
        }
        guard finished else { return [] }
        let candidates = sizes.values.filter { $0.count > 1 }.flatMap { $0 }
        let head: Int64 = 128 * 1024
        // Most files with equal sizes already differ at the start.
        progress.expect(candidates.reduce(0) { $0 + min($1.logical, head) })
        let quick = grouped(candidates, limit: head, progress)
        let small = quick.filter { $0.files[0].logical <= head }
        let large = quick.filter { $0.files[0].logical > head }.flatMap(\.files)
        progress.expect(large.reduce(0) { $0 + $1.logical })
        let groups = small + grouped(large, limit: nil, progress)
        guard !progress.isCancelled else { return [] }
        return groups.map { group in
            let files = group.files.sorted { ($0.modified, $0.name) < ($1.modified, $1.name) }
            var clones = [ObjectIdentifier: UInt64]()
            for file in files { clones[ObjectIdentifier(file)] = cloneID(file.path) }
            return DuplicateGroup(hash: group.hash, size: files[0].logical, files: files, clones: clones)
        }.sorted { ($0.reclaimable, $0.physical) > ($1.reclaimable, $1.physical) }
    }

    private struct Key: Hashable { let size: Int64; let hash: String }

    private static func grouped(_ files: [Node], limit: Int64?, _ progress: TaskProgress) -> [(hash: String, files: [Node])] {
        let lock = NSLock()
        var result = [Key: [Node]]()
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 6
        for start in stride(from: 0, to: files.count, by: 32) {
            queue.addOperation {
                avoidCloudDownloads()
                for file in files[start..<min(start + 32, files.count)] {
                    guard !progress.isCancelled else { return }
                    guard let hash = hash(file.path, limit: limit, progress) else { continue }
                    lock.withLock { result[Key(size: file.logical, hash: hash), default: []].append(file) }
                }
            }
        }
        queue.waitUntilAllOperationsAreFinished()
        return result.filter { $1.count > 1 }.map { ($0.hash, $1) }
    }

    static func hash(_ path: String, limit: Int64? = nil, _ progress: TaskProgress? = nil) -> String? {
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        _ = fcntl(descriptor, F_NOCACHE, 1)
        var hasher = SHA256()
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

struct SearchQuery: Equatable {
    enum Mode: String, CaseIterable, Identifiable { case contains = "Contains", wildcard = "Wildcard", regex = "Regular Expression"; var id: Self { self } }
    enum Target: String, CaseIterable, Identifiable { case all = "Files and Folders", files = "Files", folders = "Folders"; var id: Self { self } }
    var text = ""
    var mode = Mode.contains
    var target = Target.all
    var wholePath = false
    var caseSensitive = false
    var minimum: Int64 = 0
    var maximum: Int64 = 0
    var owner = ""

    static let limit = 50_000

    func run(in root: Node, logical: Bool, progress: TaskProgress) throws -> [Node] {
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
            return !progress.isCancelled && result.count < Self.limit
        }
        return result.sorted { $0.size(logical) > $1.size(logical) }
    }

    private static func contains(_ value: String, _ needle: String, _ exact: Bool) -> Bool {
        let result = needle.withCString { needle in value.withCString { exact ? strstr($0, needle) != nil : strcasestr($0, needle) != nil } }
        return result
    }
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
        if node.flags.contains(.unreadable) { return "Can’t be read" }
        if node.isLeaf, node.mode & 0o6000 != 0 { return node.mode & 0o4000 != 0 ? "Runs as its owner" : "Runs as its group" }
        if node.mode & 0o002 != 0, node.mode & 0o1000 == 0 { return "Everyone can write" }
        if let parent = node.parent, parent.kind != .computer, parent.owner != node.owner { return "Owner differs from its folder" }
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

// Groups files by the time since their last change to compare storage costs.
struct StorageAge {
    struct Tier: Identifiable {
        let id: Int
        let name: String
        var files = 0
        var bytes: Int64 = 0
    }
    static let names = ["Hot", "Cool", "Cold", "Archive"]
    var tiers: [Tier]

    init(_ root: Node, days: [Int], logical: Bool) {
        var counts = [Int](repeating: 0, count: 4), bytes = [Int64](repeating: 0, count: 4)
        let now = Int64(Date().timeIntervalSince1970)
        root.visit { node in
            guard node.kind == .file else { return }
            let age = Int((now - node.modified) / 86400)
            let tier = days.firstIndex { age < $0 } ?? 3
            counts[tier] += 1
            bytes[tier] += node.size(logical)
        }
        tiers = (0..<4).map { Tier(id: $0, name: Self.names[$0], files: counts[$0], bytes: bytes[$0]) }
    }
}
