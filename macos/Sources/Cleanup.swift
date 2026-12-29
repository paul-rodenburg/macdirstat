import AppKit
import Darwin

// A command from Settings that runs on the selected items.
struct CustomCleanup: Codable, Identifiable, Equatable {
    var id = UUID()
    var title = "New Cleanup"
    var command = ""
    var files = true
    var folders = true
    var confirm = true
    var refresh = true

    static func load() -> [CustomCleanup] {
        UserDefaults.standard.data(forKey: "cleanups").flatMap { try? JSONDecoder().decode([CustomCleanup].self, from: $0) } ?? []
    }

    static func save(_ items: [CustomCleanup]) {
        UserDefaults.standard.set(try? JSONEncoder().encode(items), forKey: "cleanups")
    }

    func accepts(_ node: Node) -> Bool { node.isReal && (node.isLeaf ? files : folders) }

    // The path is an argument, never part of the script, so special characters in names are harmless.
    func run(_ path: String) throws {
        let process = Process(), errors = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-c", command, title, path]
        var isFolder: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isFolder)
        guard exists else { throw AppError("“\(path)” no longer exists.") }
        process.currentDirectoryURL = URL(fileURLWithPath: isFolder.boolValue ? path : (path as NSString).deletingLastPathComponent)
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errors
        try process.run()
        let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw AppError(message.isEmpty ? "The command ended with code \(process.terminationStatus)." : String(message.prefix(600)))
        }
    }
}

enum Cleanup {
    private static let system = ["/System", "/usr", "/bin", "/sbin", "/private", "/dev", "/Volumes", "/Library", "/Applications", "/Users", "/cores", "/etc", "/var", "/tmp", "/opt"]

    // Scan locations, home folders and the folders that macOS needs are never deleted.
    static func isProtected(_ node: Node) -> Bool {
        guard node.kind == .file || node.kind == .folder else { return true }
        if node.flags.contains(.root) || node.flags.contains(.skippedMount) { return true }
        return isProtected(path: node.path)
    }

    static func isProtected(path: String) -> Bool {
        let clean = path.hasPrefix("/System/Volumes/Data/") ? String(path.dropFirst("/System/Volumes/Data".count)) : path
        let home = NSHomeDirectory()
        if clean == "/" || system.contains(clean) || clean == home || home.hasPrefix(clean + "/") { return true }
        if clean.hasPrefix("/System/") || clean.hasPrefix("/bin/") || clean.hasPrefix("/sbin/") { return true }
        if clean.hasPrefix("/usr/") && !clean.hasPrefix("/usr/local/") { return true }
        if (clean as NSString).deletingLastPathComponent == "/Users" { return true }
        return ["Library", "Documents", "Desktop", "Downloads", "Library/Application Support", "Library/Preferences", "Library/Keychains", "Library/Containers"]
            .contains { clean == home + "/" + $0 }
    }

    // Leaves out items inside other selected folders.
    static func outermost(_ nodes: [Node]) -> [Node] {
        let ids = Set(nodes.map(ObjectIdentifier.init))
        return nodes.filter { node in
            var parent = node.parent
            while let current = parent {
                if ids.contains(ObjectIdentifier(current)) { return false }
                parent = current.parent
            }
            return true
        }
    }

    static func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    // Deepest folders first, so a folder that only holds empty folders is also removed. rmdir never removes files.
    static func removeEmptyFolders(in path: String) throws -> Int {
        var folders = [String]()
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
        guard let items = FileManager.default.enumerator(at: URL(fileURLWithPath: path), includingPropertiesForKeys: keys, options: [.skipsPackageDescendants]) else { return 0 }
        for case let url as URL in items {
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isPackageKey])
            if values?.isDirectory == true, values?.isSymbolicLink != true, values?.isPackage != true { folders.append(url.path) }
        }
        return folders.sorted { $0.utf8.count > $1.utf8.count }.reduce(0) { count, folder in
            guard !isProtected(path: folder) else { return count }
            return rmdir(folder) == 0 ? count + 1 : count
        }
    }

    // Replaces a duplicate with an APFS clone. Both files stay independent but share their disk space.
    static func replaceWithClone(of original: String, at copy: String) throws {
        func info(_ path: String) throws -> stat {
            var value = stat()
            guard lstat(path, &value) == 0, value.st_mode & S_IFMT == S_IFREG else { throw AppError("“\(path)” is no longer available.") }
            return value
        }
        let first = try info(original), second = try info(copy)
        guard first.st_dev == second.st_dev else { throw AppError("Clones need both files on the same volume.") }
        guard first.st_ino != second.st_ino else { return }
        guard second.st_nlink == 1 else { throw AppError("“\(copy)” has hard links.") }
        // The scan can be old, so compare the contents again.
        guard first.st_size == second.st_size, let left = Duplicates.hash(original), left == Duplicates.hash(copy) else {
            throw AppError("“\(copy)” changed since the scan.")
        }
        let temporary = (copy as NSString).deletingLastPathComponent + "/.macdirstat-\(UUID().uuidString)"
        guard clonefile(original, temporary, UInt32(CLONE_NOFOLLOW)) == 0 else { throw AppError("Could not clone “\(original)”. \(String(cString: strerror(errno)))") }
        var finished = false
        defer { if !finished { unlink(temporary) } }
        // The clone gets the dates, permissions and tags of the file that it replaces.
        let length = max(0, listxattr(temporary, nil, 0, XATTR_NOFOLLOW))
        var names = [CChar](repeating: 0, count: length)
        if length > 0, listxattr(temporary, &names, length, XATTR_NOFOLLOW) > 0 {
            for name in names.split(separator: 0) { removexattr(temporary, String(decoding: name.map { UInt8(bitPattern: $0) }, as: UTF8.self), XATTR_NOFOLLOW) }
        }
        guard copyfile(copy, temporary, nil, copyfile_flags_t(COPYFILE_METADATA)) == 0 else { throw AppError("Could not copy the file information of “\(copy)”.") }
        var latest = stat()
        guard lstat(copy, &latest) == 0, latest.st_ino == second.st_ino, latest.st_mtimespec.tv_sec == second.st_mtimespec.tv_sec,
              latest.st_mtimespec.tv_nsec == second.st_mtimespec.tv_nsec, latest.st_size == second.st_size else { throw AppError("“\(copy)” changed during the replacement.") }
        guard rename(temporary, copy) == 0 else { throw AppError("Could not replace “\(copy)”. \(String(cString: strerror(errno)))") }
        finished = true
    }

    static func removeQuarantine(_ path: String) -> Int {
        var count = removexattr(path, "com.apple.quarantine", XATTR_NOFOLLOW) == 0 ? 1 : 0
        for case let name as String in FileManager.default.enumerator(atPath: path) ?? .init()
        where removexattr(path + "/" + name, "com.apple.quarantine", XATTR_NOFOLLOW) == 0 { count += 1 }
        return count
    }

    @MainActor static func emptyTrash() throws {
        var error: NSDictionary?
        NSAppleScript(source: "tell application \"Finder\" to empty trash")?.executeAndReturnError(&error)
        if let error { throw AppError(error[NSAppleScript.errorMessage] as? String ?? "Finder could not empty the Trash.") }
    }
}

enum DiskAccess {
    // macOS has no API for this. The file only opens with Full Disk Access.
    static var isGranted: Bool {
        let descriptor = open("/Library/Application Support/com.apple.TCC/TCC.db", O_RDONLY)
        if descriptor >= 0 { close(descriptor) }
        return descriptor >= 0
    }

    @MainActor static func openSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles")!)
    }
}
