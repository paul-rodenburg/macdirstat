import Foundation

struct AppError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

// Saves and loads scans. The columns match the reports of WinDirStat for Windows.
enum Reports {
    static let columns = ["Name", "Files", "Folders", "Logical Size", "Physical Size", "Attributes", "Last Change", "WinDirStat Attributes", "Index", "Owner"]

    private struct Bits {
        static let computer: UInt32 = 1, drive: UInt32 = 2, folder: UInt32 = 4, file: UInt32 = 8, free: UInt32 = 16, unknown: UInt32 = 32
        static let error: UInt32 = 1 << 14, symlink: UInt32 = 1 << 20, cloud: UInt32 = 1 << 23, hardlink: UInt32 = 1 << 27, root: UInt32 = 1 << 28
    }

    private final class Writer {
        private let handle: FileHandle
        private let temporary: URL
        private let target: URL
        private var buffer = Data()
        init(_ url: URL) throws {
            target = url
            temporary = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString.prefix(8))")
            guard FileManager.default.createFile(atPath: temporary.path, contents: nil) else { throw AppError(String(localized: "The report can’t be written to this folder.")) }
            handle = try FileHandle(forWritingTo: temporary)
        }
        func write(_ text: String) throws {
            buffer.append(contentsOf: text.utf8)
            if buffer.count > 1 << 20 { try flush() }
        }
        private func flush() throws {
            try handle.write(contentsOf: buffer)
            buffer.removeAll(keepingCapacity: true)
        }
        // An existing report stays intact until the new one is complete.
        func finish() throws {
            try flush()
            try handle.close()
            guard rename(temporary.path, target.path) == 0 else { throw AppError(String(localized: "The report could not be saved.")) }
        }
        func discard() {
            try? handle.close()
            try? FileManager.default.removeItem(at: temporary)
        }
    }

    private static func csv(_ value: String) -> String { "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }

    private static func json(_ value: String) -> String {
        let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes])
        return data.map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
    }

    private static func date(_ seconds: Int64) -> String {
        var time = time_t(seconds), parts = tm()
        gmtime_r(&time, &parts)
        func two(_ value: Int32) -> String { value < 10 ? "0\(value)" : "\(value)" }
        return "\(Int(parts.tm_year) + 1900)-\(two(parts.tm_mon + 1))-\(two(parts.tm_mday))T\(two(parts.tm_hour)):\(two(parts.tm_min)):\(two(parts.tm_sec))Z"
    }

    private static func write(_ url: URL, _ columns: [String], _ rows: ((([String], Set<Int>) throws -> Void)) throws -> Void) throws {
        let writer = try Writer(url)
        do {
            let asJSON = url.pathExtension.lowercased() == "json"
            var first = true
            try writer.write(asJSON ? "[" : columns.map(csv).joined(separator: ",") + "\r\n")
            try rows { values, numbers in
                if asJSON {
                    let fields = zip(columns, values).enumerated().map { "    \(json($1.0)): " + (numbers.contains($0) ? $1.1 : json($1.1)) }
                    try writer.write((first ? "\n" : ",\n") + "  {\n" + fields.joined(separator: ",\n") + "\n  }")
                } else {
                    try writer.write(values.enumerated().map { numbers.contains($0) ? $1 : csv($1) }.joined(separator: ",") + "\r\n")
                }
                first = false
            }
            if asJSON { try writer.write("\n]\n") }
            try writer.finish()
        } catch {
            writer.discard()
            throw error
        }
    }

    static func save(_ tree: FileTree, to url: URL) throws {
        try write(url, columns) { row in
            func add(_ node: Node, _ path: String) throws {
                var bits: UInt32 = switch node.kind {
                case .computer: Bits.computer
                case .volume: Bits.drive
                case .folder: Bits.folder
                case .file: Bits.file
                case .free: Bits.free
                case .unknown: Bits.unknown
                }
                if node.flags.contains(.symlink) { bits |= Bits.symlink }
                if node.flags.contains(.cloudOnly) { bits |= Bits.cloud }
                if node.flags.contains(.hardlink) { bits |= Bits.hardlink }
                if node.flags.contains(.unreadable) || node === tree.root && tree.incomplete { bits |= Bits.error }
                if node === tree.root { bits |= Bits.root }
                let link = tree.links[ObjectIdentifier(node)]
                try row([path.isEmpty ? "All Locations" : path, String(node.files), String(node.folders), String(node.logical), String(link?.physical ?? node.physical),
                         tree.isRemote ? "" : Permissions.text(node), date(node.modified), "0x" + hex(UInt64(bits), 8), "0x" + hex(link?.inode ?? 0, 16), tree.isRemote ? "" : Owners.name(node.owner)], [1, 2, 3, 4])
                for child in node.children {
                    let next = node.kind == .computer ? child.name : path == "/" ? "/" + child.name : path + "/" + child.name
                    try add(child, next)
                }
            }
            try add(tree.root, tree.root.name)
        }
    }

    private static func hex(_ value: UInt64, _ width: Int) -> String {
        let text = String(value, radix: 16, uppercase: true)
        return String(repeating: "0", count: max(0, width - text.count)) + text
    }

    static func save(_ groups: [DuplicateGroup], to url: URL, algorithm: DuplicateHash = .sha256) throws {
        try write(url, [(groups.first?.algorithm ?? algorithm).rawValue, "Name", "Logical Size", "Physical Size", "Last Change", "Shares Storage"]) { row in
            for group in groups {
                for file in group.files {
                    try row([group.hash, file.path, String(file.logical), String(file.physical), date(file.modified), group.isShared(file) ? "Yes" : "No"], [2, 3])
                }
            }
        }
    }

    static func savePermissions(_ nodes: [Node], to url: URL) throws {
        try write(url, ["Name", "Finding", "Permissions", "Owner", "Access Control List"]) { row in
            for node in nodes {
                let path = node.path
                try row([path, Permissions.reason(node) ?? "", Permissions.text(node), Owners.name(node.owner),
                         Permissions.accessList(path)?.replacingOccurrences(of: "\n", with: "; ") ?? ""], [])
            }
        }
    }

    // MARK: Loading

    static func load(_ url: URL, logical: Bool, free: Bool, unknown: Bool) throws -> FileTree {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        var loader = Loader()
        let isJSON = data.prefix(64).first { ![0xEF, 0xBB, 0xBF, 0x20, 0x09, 0x0A, 0x0D].contains($0) } == UInt8(ascii: "[")
        if isJSON {
            guard let rows = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { throw AppError(String(localized: "This file isn’t a scan report.")) }
            for row in rows { try loader.add(columns.map { row[$0].map { "\($0)" } ?? "" }) }
        } else {
            var order: [Int]?
            try parseCSV(data) { fields in
                if let order { try loader.add(order.map { $0 >= 0 && $0 < fields.count ? fields[$0] : "" }) } else {
                    let map = columns.map { fields.firstIndex(of: $0) ?? -1 }
                    guard map.prefix(9).allSatisfy({ $0 >= 0 }) else { throw AppError(String(localized: "This file isn’t a scan report. Reports need English column names.")) }
                    order = map
                }
            }
        }
        guard let tree = loader.finish() else { throw AppError(String(localized: "This report doesn’t contain a scan.")) }
        withLargeStack { tree.recompute(logical: logical, free: free, unknown: unknown) }
        // A report has no date of its own.
        tree.scanned = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
        return tree
    }

    private static func parseCSV(_ data: Data, _ body: ([String]) throws -> Void) throws {
        try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var fields = [String](), field = [UInt8]()
            var quoted = false, index = bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
            func end() { fields.append(String(decoding: field, as: UTF8.self)); field.removeAll(keepingCapacity: true) }
            while index < bytes.count {
                let byte = bytes[index]
                if quoted {
                    if byte == UInt8(ascii: "\"") {
                        if index + 1 < bytes.count, bytes[index + 1] == byte { field.append(byte); index += 1 } else { quoted = false }
                    } else { field.append(byte) }
                } else if byte == UInt8(ascii: "\"") { quoted = true }
                else if byte == UInt8(ascii: ",") { end() }
                else if byte == 0x0A {
                    end()
                    if fields != [""] { try body(fields) }
                    fields.removeAll(keepingCapacity: true)
                } else if byte != 0x0D { field.append(byte) }
                index += 1
            }
            if quoted { throw AppError(String(localized: "The report is damaged or incomplete.")) }
            if !field.isEmpty || !fields.isEmpty { end(); try body(fields) }
        }
    }

    // Rows list parents before their children, so a stack of open folders is enough.
    private struct Loader {
        private var root: Node?
        private var open: [(node: Node, prefix: String)] = []
        private var ids: [String: Int32] = ["": 0]
        private var extensions = [""]
        private var links = [ObjectIdentifier: HardLink]()
        private var spaces = [ObjectIdentifier: VolumeSpace]()
        private var incomplete = false
        private var owners = [String: UInt32]()

        // Asking macOS for each row would make a large report slow.
        private mutating func owner(_ name: String) -> UInt32 {
            if let id = owners[name] { return id }
            let id = name.isEmpty ? UInt32(bitPattern: -2) : getpwnam(name)?.pointee.pw_uid ?? UInt32(name) ?? UInt32(bitPattern: -2)
            owners[name] = id
            return id
        }

        mutating func add(_ row: [String]) throws {
            let path = row[0]
            guard let bits = UInt32(row[7].dropFirst(2), radix: 16), !path.isEmpty, let logical = Int64(row[3]), logical >= 0,
                  let physical = Int64(row[4]), physical >= 0 else { throw AppError(String(localized: "The report contains an invalid row.")) }
            let kind: Kind
            if bits & Bits.computer != 0 { kind = .computer }
            else if bits & Bits.drive != 0 { kind = .volume }
            else if bits & Bits.folder != 0 { kind = .folder }
            else if bits & Bits.free != 0 { kind = .free }
            else if bits & Bits.unknown != 0 { kind = .unknown }
            else if bits & Bits.file != 0 { kind = .file }
            else { throw AppError(String(localized: "The report contains an unsupported item.")) }
            if kind == .computer {
                guard root == nil else { throw AppError(String(localized: "The report contains an invalid row.")) }
                root = Node.make("", .computer)
                open = [(root!, "")]
                return
            }
            while let last = open.last, last.node.kind != .computer, !path.startsExactly(with: last.prefix) { open.removeLast() }
            let parent = open.last
            if root != nil && parent == nil { throw AppError(String(localized: "The report contains an item without a folder.")) }
            guard open.count < FileTree.deepest else { throw AppError(String(localized: "The report contains an invalid row.")) }
            let isRoot = parent == nil || parent!.node.kind == .computer
            // Free and unknown space are calculated again from the volume.
            if kind == .free || kind == .unknown {
                guard let volume = parent?.node else { return }
                var space = spaces[ObjectIdentifier(volume)] ?? VolumeSpace(total: 0, free: 0)
                if kind == .free { space.free = physical } else { space.total = physical }
                spaces[ObjectIdentifier(volume)] = space
                return
            }
            // Windows reports use backslashes.
            let separator = path.utf8.first == UInt8(ascii: "/") || !path.utf8.contains(UInt8(ascii: "\\")) ? "/" : "\\"
            let trimmed = path.utf8.count > 1 && path.utf8.last == separator.utf8.first ? String(path.dropLast()) : path
            let node = Node.make(isRoot ? trimmed : trimmed.dropping(parent!.prefix), kind)
            guard isRoot || !node.name.isEmpty else { throw AppError(String(localized: "The report contains an invalid row.")) }
            node.logical = logical
            node.physical = physical
            node.modified = time(row[6])
            node.mode = Reports.mode(row[5])
            node.owner = owner(row[9])
            if isRoot { node.flags.insert(.root) }
            if bits & Bits.symlink != 0 { node.flags.insert(.symlink) }
            if bits & Bits.cloud != 0 { node.flags.insert(.cloudOnly) }
            if bits & Bits.error != 0 { if isRoot { incomplete = true } else { node.flags.insert(.unreadable) } }
            if let parent { node.parent = parent.node; parent.node.children.append(node) } else { root = node }
            if kind == .file {
                let suffix = Node.fileExtension(node.name)
                if ids[suffix] == nil { ids[suffix] = Int32(extensions.count); extensions.append(suffix) }
                node.type = ids[suffix]!
                if bits & Bits.hardlink != 0, let inode = UInt64(row[8].dropFirst(2), radix: 16), inode != 0 {
                    node.flags.insert(.hardlink)
                    links[ObjectIdentifier(node)] = HardLink(device: 0, inode: inode, physical: physical)
                }
            } else { open.append((node, trimmed.utf8.last == separator.utf8.first ? trimmed : trimmed + separator)) }
        }

        private func time(_ text: String) -> Int64 {
            var parts = tm()
            guard strptime(text, "%Y-%m-%dT%H:%M:%SZ", &parts) != nil else { return 0 }
            return Int64(timegm(&parts))
        }

        func finish() -> FileTree? {
            guard let root else { return nil }
            let tree = FileTree(root: root, extensions: extensions, links: links)
            // A protected folder only has its size in the report.
            root.visit { node in
                guard node.kind == .folder || node.kind == .volume, node.children.isEmpty, node.logical > 0 || node.physical > 0 else { return }
                let contents = Node.make("", .file)
                (contents.parent, contents.logical, contents.physical) = (node, node.logical, node.physical)
                node.flags.insert(.sealed)
                tree.setContents(node, [contents])
            }
            // The report stores the unknown part, so add the file sizes to get the total.
            withLargeStack { tree.recompute(logical: false, free: false, unknown: false) }
            for (id, space) in spaces {
                guard let volume = tree.roots.first(where: { ObjectIdentifier($0) == id }) else { continue }
                tree.spaces[id] = VolumeSpace(total: volume.physical.adding(space.free).adding(space.total), free: space.free)
            }
            tree.incomplete = incomplete
            tree.imported = true
            return tree
        }
    }

    private static func mode(_ text: String) -> UInt16 {
        let letters = Array(text)
        guard letters.count == 10 else { return 0 }
        var result: UInt16 = 0
        for (index, letter) in letters.dropFirst().enumerated() where letter != "-" && letter != "S" && letter != "T" { result |= 1 << UInt16(8 - index) }
        if "sS".contains(letters[3]) { result |= 0o4000 }
        if "sS".contains(letters[6]) { result |= 0o2000 }
        if "tT".contains(letters[9]) { result |= 0o1000 }
        return result
    }
}
