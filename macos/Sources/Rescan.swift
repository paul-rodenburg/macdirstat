import CoreServices
import CryptoKit
import Foundation

// What the changes since a scan are measured from. macOS keeps a list of the folders that changed, with a number for each change.
struct ScanOrigin: Codable, Equatable {
    var event: UInt64
    let options: ScanOptions
    // An update replaces the system without telling which folders changed.
    let system: String
    // Each disk has a list of its own, which starts again when the disk is erased.
    let disks: [String: String]
    let date: Date

    // Call this before a scan starts, so that changes during the scan are not missed. Returns nil if a disk doesn't keep such a list.
    init?(_ paths: [String], _ options: ScanOptions) {
        guard !options.followMounts else { return nil }
        event = FSEventsGetCurrentEventId()
        self.options = options
        system = ProcessInfo.processInfo.operatingSystemVersionString
        date = Date()
        var disks = [String: String]()
        for path in paths {
            var info = stat()
            guard stat(path, &info) == 0, let space = Volumes.info(path), space.f_flags & UInt32(MNT_LOCAL) != 0,
                  let id = FSEventsCopyUUIDForDevice(info.st_dev), let text = CFUUIDCreateString(nil, id) as String? else { return nil }
            disks[path] = text
        }
        self.disks = disks
    }

    // The same moment for a folder inside the scan.
    func part(_ path: String) -> ScanOrigin? {
        guard let now = ScanOrigin([path], options) else { return nil }
        return ScanOrigin(event: event, options: options, system: system, disks: now.disks, date: date)
    }

    private init(event: UInt64, options: ScanOptions, system: String, disks: [String: String], date: Date) {
        (self.event, self.options, self.system, self.disks, self.date) = (event, options, system, disks, date)
    }

    // A list goes back a limited time, and the few changes that it misses add up.
    func isUsable(_ now: ScanOrigin) -> Bool {
        options == now.options && system == now.system && disks == now.disks && event <= now.event && now.date.timeIntervalSince(date) < 14 * 86_400 && now.date >= date
    }
}

// Updates an earlier scan by only reading the folders that changed.
enum Rescan {
    struct Result {
        let folders: [FolderContents]
        let extensions: [String]
        let links: [ObjectIdentifier: HardLink]
        let blocks: [ObjectIdentifier: BlockMap]
        let origin: ScanOrigin
        // A folder has a new date when something in it changed.
        let details: [(node: Node, modified: Int64, mode: UInt16, owner: UInt32)]
    }

    private final class Collector {
        var folders = [String: Bool]()
        var done = false
        var failed = false
    }

    // The folders that changed, and whether everything inside them has to be read. Returns nil if macOS can't tell or needs too long.
    static func changes(_ paths: [String], since event: UInt64, limit: TimeInterval = 8, isCancelled: () -> Bool = { false }) -> [String: Bool]? {
        let collector = Collector(), queue = DispatchQueue(label: "MacDirStat changes")
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(collector).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            let collector = Unmanaged<Collector>.fromOpaque(info!).takeUnretainedValue()
            let list = unsafeBitCast(paths, to: NSArray.self) as! [String]
            for index in 0..<count {
                let flag = Int(flags[index])
                if flag & kFSEventStreamEventFlagHistoryDone != 0 { collector.done = true; continue }
                if flag & (kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagEventIdsWrapped) != 0 { collector.failed = true }
                let path = list[index].count > 1 && list[index].hasSuffix("/") ? String(list[index].dropLast()) : list[index]
                collector.folders[path] = collector.folders[path] == true || flag & kFSEventStreamEventFlagMustScanSubDirs != 0
            }
        }
        guard let stream = FSEventStreamCreate(nil, callback, &context, paths as CFArray, event, 0, FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes)) else { return nil }
        FSEventStreamSetDispatchQueue(stream, queue)
        defer {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            // The last callback has to be over before the collector goes away.
            queue.sync {}
        }
        guard FSEventStreamStart(stream) else { return nil }
        defer { FSEventStreamStop(stream) }
        let end = Date(timeIntervalSinceNow: limit)
        while !queue.sync(execute: { collector.done || collector.failed }) {
            guard Date() < end, !isCancelled() else { return nil }
            usleep(5000)
        }
        return queue.sync { collector.failed ? nil : collector.folders }
    }

    // Reads what is different. The tree doesn't change yet, so views can go on showing it. Returns nil when a complete scan is needed.
    static func read(_ tree: FileTree, options: ScanOptions, limit: TimeInterval = 8, progress: TaskProgress) -> Result? {
        let paths = tree.roots.map(\.name)
        guard let old = tree.origin, !tree.incomplete, let origin = ScanOrigin(paths, options), old.isUsable(origin),
              paths.allSatisfy(Cleanup.exists) else { return nil }
        // Changes are listed by the real place of a folder, and a scan can start at a link.
        let real = paths.map { path -> String in
            guard let result = realpath(path, nil) else { return path }
            defer { free(result) }
            return String(cString: result)
        }
        guard let changed = changes(real, since: old.event, limit: limit, isCancelled: { progress.isCancelled }) else { return nil }

        var known = [ObjectIdentifier: [String: Node]](), wanted = [ObjectIdentifier: (node: Node, everything: Bool)]()
        func add(_ node: Node, _ everything: Bool) { wanted[ObjectIdentifier(node)] = (node, everything || wanted[ObjectIdentifier(node)]?.everything == true) }
        func child(_ node: Node, _ name: String) -> Node? {
            let id = ObjectIdentifier(node)
            if known[id] == nil { known[id] = Dictionary(tree.contents(node).filter { !$0.isLeaf }.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first }) }
            return known[id]![name]
        }
        let data = "/System/Volumes/Data"
        for (path, everything) in changed {
            for (root, place) in zip(tree.roots, real) {
                let path = place == "/" && path.startsExactly(with: data + "/") && child(root, "System") != nil && Volumes.firmlinkTargets.contains(where: { path == $0 || path.startsExactly(with: $0 + "/") }) ? path.dropping(data) : path
                guard path == place || path.startsExactly(with: place == "/" ? "/" : place + "/") else {
                    // Something above the scanned folder changed in an unknown way.
                    if everything, place.startsExactly(with: path == "/" ? "/" : path + "/") { return nil }
                    continue
                }
                // Folders that aren't in the scan are new, and then the folder around them also changed, or were left out.
                var node: Node? = root
                for part in path.dropping(place).pathParts { node = node.flatMap { child($0, part) } }
                if let node, !node.flags.contains(.skippedMount) { add(node, everything) }
            }
        }
        // These small volumes with parts of macOS don't keep a list.
        for root in tree.roots where root.name == "/" {
            for node in child(root, "System").flatMap({ child($0, "Volumes") })?.children ?? [] where !node.isLeaf && node.name != "Data" { add(node, true) }
        }
        // Access can have changed since the last scan.
        if tree.unreadable > 0 { tree.root.visit { if !$0.isLeaf, $0.flags.contains(.unreadable) { add($0, true) } } }
        guard !progress.isCancelled, wanted.count < max(5000, Int(tree.root.folders) / 2) else { return nil }
        let scanner = Scanner(paths, options: options)
        let result = scanner.reread(tree, wanted.values.filter { Cleanup.exists($0.node.path) })
        let details = result.folders.compactMap { folder -> (Node, Int64, UInt16, UInt32)? in
            var info = stat()
            guard lstat(folder.node.path, &info) == 0 else { return nil }
            return (folder.node, Int64(info.st_mtimespec.tv_sec), info.st_mode, info.st_uid)
        }
        return progress.isCancelled ? nil : Result(folders: result.folders, extensions: result.extensions, links: result.links, blocks: result.blocks, origin: origin, details: details)
    }

    // Call this where nothing else uses the tree.
    static func apply(_ result: Result, to tree: FileTree) {
        tree.apply(result.folders, extensions: result.extensions, links: result.links, blocks: result.blocks)
        for (node, modified, mode, owner) in result.details { (node.modified, node.mode, node.owner) = (modified, mode, owner) }
        tree.origin = result.origin
        tree.scanned = Date()
        for node in tree.roots { tree.spaces[ObjectIdentifier(node)] = Volumes.space(node.name) }
    }
}

// Keeps the last scan of a few locations, so a later scan can start from it. Only this user can read the files.
enum ScanCache {
    static let limit = 3
    private static let version: UInt32 = 2
    private static let lock = NSLock()
    // Tests use a folder of their own.
    static var folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent(Bundle.main.bundleIdentifier ?? "MacDirStat").appendingPathComponent("Scans")

    static var isOn: Bool { UserDefaults.standard.object(forKey: "instantRescan") as? Bool ?? true }

    private static func file(_ paths: [String]) -> URL {
        let name = SHA256.hash(data: Data(paths.sorted().joined(separator: "\0").utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        return folder.appendingPathComponent(name + ".scan")
    }

    static func has(_ paths: [String]) -> Bool { FileManager.default.fileExists(atPath: file(paths).path) }

    static func clear() { lock.withLock { try? FileManager.default.removeItem(at: folder) } }

    // Numbers of disks can change when the Mac restarts, so they are saved with the place of the disk.
    private static func mounts() -> [Int32: String] {
        var list: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&list, MNT_NOWAIT)
        defer { free(list) }
        var result = [Int32: String]()
        for index in 0..<Int(max(0, count)) { result[list![index].f_fsid.val.0] = Volumes.mountPoint(list![index]) }
        return result
    }

    private struct Header: Codable {
        let paths: [String]
        let origin: ScanOrigin
        let extensions: [String]
        let disks: [Int32: String]
        let scanned: Date
    }

    private struct Output {
        var bytes = [UInt8]()
        // Most numbers are small, so each one takes as many bytes as it needs. The lowest bit is the sign.
        mutating func add<T: FixedWidthInteger>(_ value: T) {
            let wide = Int64(truncatingIfNeeded: value)
            var rest = UInt64(bitPattern: wide << 1 ^ wide >> 63)
            while rest > 127 { bytes.append(UInt8(truncatingIfNeeded: rest) | 128); rest >>= 7 }
            bytes.append(UInt8(rest))
        }
        mutating func add(_ data: some Collection<UInt8>) { add(UInt32(data.count)); bytes.append(contentsOf: data) }
    }

    // Call this where the tree can’t change. The result can be written on any thread.
    static func encode(_ tree: FileTree) -> Data? {
        guard let origin = tree.origin, !tree.incomplete, tree.isLocal, tree.root.items < 8_000_000 else { return nil }
        let mounts = mounts()
        let disks = Set(tree.links.values.map(\.device)).union(tree.blocks.values.map(\.device))
        guard disks.allSatisfy({ mounts[$0] != nil }),
              let header = try? JSONEncoder().encode(Header(paths: tree.roots.map(\.name), origin: origin, extensions: tree.extensions, disks: mounts.filter { disks.contains($0.key) }, scanned: tree.scanned)) else { return nil }
        var output = Output()
        output.bytes.reserveCapacity(tree.root.items * 45 + header.count)
        output.add(version)
        output.add(header)
        func add(_ node: Node) {
            let items = tree.contents(node).filter(\.isReal), id = ObjectIdentifier(node)
            let link = node.flags.contains(.hardlink) ? tree.links[id] : nil, map = tree.blocks[id]
            node.withName { output.add($0) }
            output.add(node.kind.rawValue)
            output.add(node.flags.rawValue)
            output.add(node.physical)
            output.add(node.logical)
            output.add(node.modified)
            output.add(node.type)
            output.add(node.owner)
            output.add(node.mode)
            output.add(UInt8((link == nil ? 0 : 1) + (map == nil ? 0 : 2)))
            if let link { output.add(link.device); output.add(link.inode); output.add(link.physical) }
            if let map {
                output.add(map.device)
                output.add(map.physical)
                output.add(UInt32(map.extents.count))
                for extent in map.extents { output.add(extent.lowerBound); output.add(extent.upperBound) }
            }
            output.add(UInt32(items.count))
            items.forEach(add)
        }
        withLargeStack { add(tree.root) }
        return Data(output.bytes)
    }

    static func save(_ data: Data, _ paths: [String]) throws {
        let small = try (data as NSData).compressed(using: .lzfse) as Data
        try lock.withLock {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try small.write(to: file(paths), options: .atomic)
            let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]).filter { $0.pathExtension == "scan" }
            func date(_ url: URL) -> Date { (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast }
            for old in files.sorted(by: { date($0) > date($1) }).dropFirst(limit) { try? FileManager.default.removeItem(at: old) }
        }
    }

    // The sizes of folders are only right after recompute().
    static func load(_ paths: [String]) -> FileTree? {
        guard let small = lock.withLock({ try? Data(contentsOf: file(paths)) }), let data = try? (small as NSData).decompressed(using: .lzfse) as Data else { return nil }
        return decode(data)
    }

    static func decode(_ data: Data) -> FileTree? {
        data.withUnsafeBytes { bytes -> FileTree? in
            var position = 0, failed = false
            func take<T: FixedWidthInteger>(_ type: T.Type) -> T {
                var rest: UInt64 = 0, shift: UInt64 = 0
                while position < bytes.count, shift < 64 {
                    let byte = bytes[position]
                    position += 1
                    rest |= UInt64(byte & 127) << shift
                    shift += 7
                    guard byte > 127 else {
                        // A number that doesn't fit only exists in a damaged file. Numbers with 64 bits always fit.
                        let wide = Int64(bitPattern: rest >> 1) ^ -Int64(rest & 1)
                        if T.bitWidth == 64 { return T(truncatingIfNeeded: wide) }
                        guard let value = T(exactly: wide) else { failed = true; return 0 }
                        return value
                    }
                }
                failed = true
                return 0
            }
            func block() -> UnsafeRawBufferPointer {
                let count = Int(take(UInt32.self))
                guard count <= bytes.count - position else { failed = true; return UnsafeRawBufferPointer(start: nil, count: 0) }
                defer { position += count }
                return UnsafeRawBufferPointer(rebasing: bytes[position..<position + count])
            }
            guard take(UInt32.self) == version, let header = try? JSONDecoder().decode(Header.self, from: Data(block())), !failed else { return nil }
            let mounts = mounts()
            var disks = [Int32: Int32]()
            for (device, place) in header.disks {
                guard let now = mounts.first(where: { $0.value == place })?.key else { return nil }
                disks[device] = now
            }
            var links = [ObjectIdentifier: HardLink](), blocks = [ObjectIdentifier: BlockMap](), sealed = [ObjectIdentifier: [Node]]()
            func read(_ depth: Int) -> Node? {
                let name = String(decoding: block(), as: UTF8.self)
                guard !failed, depth < FileTree.deepest, let kind = Kind(rawValue: take(UInt8.self)), [.file, .folder, .volume, .computer].contains(kind) else { return nil }
                let node = Node.make(name, kind)
                node.flags = Flags(rawValue: take(UInt16.self))
                node.physical = max(0, take(Int64.self))
                node.logical = max(0, take(Int64.self))
                node.modified = take(Int64.self)
                node.type = take(Int32.self)
                node.owner = take(UInt32.self)
                node.mode = take(UInt16.self)
                let extra = take(UInt8.self)
                if extra & 1 != 0 {
                    guard let device = disks[take(Int32.self)] else { return nil }
                    links[ObjectIdentifier(node)] = HardLink(device: device, inode: take(UInt64.self), physical: take(Int64.self))
                }
                if extra & 2 != 0 {
                    guard let device = disks[take(Int32.self)] else { return nil }
                    let size = take(Int64.self), count = Int(take(UInt32.self))
                    var extents = [Range<Int64>]()
                    for _ in 0..<count {
                        let start = take(Int64.self), end = take(Int64.self)
                        guard !failed, start < end else { return nil }
                        extents.append(start..<end)
                    }
                    blocks[ObjectIdentifier(node)] = BlockMap(device: device, physical: size, extents: extents)
                }
                let count = Int(take(UInt32.self))
                guard !failed, count <= bytes.count - position, !node.isLeaf || count == 0 && header.extensions.indices.contains(Int(node.type)) else { return nil }
                var items = [Node]()
                items.reserveCapacity(count)
                for _ in 0..<count {
                    guard let child = read(depth + 1) else { return nil }
                    child.parent = node
                    items.append(child)
                }
                if node.flags.contains(.sealed) { sealed[ObjectIdentifier(node)] = items } else { node.children = items }
                return node
            }
            var result: Node?
            withLargeStack { result = read(0) }
            guard let result, !failed, position == bytes.count else { return nil }
            let final = FileTree(root: result, extensions: header.extensions, links: links, blocks: blocks)
            final.sealed = sealed
            final.origin = header.origin
            final.scanned = header.scanned
            return final.roots.map(\.name) == header.paths ? final : nil
        }
    }
}
