import AppKit
import Darwin

// A command from Settings that runs on the selected items.
struct CustomCleanup: Codable, Identifiable, Equatable {
    var id = UUID()
    var title = String(localized: "New Cleanup")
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
        // A file instead of a pipe, because a program that the command leaves running would keep a pipe open.
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("MacDirStat-" + UUID().uuidString)
        guard FileManager.default.createFile(atPath: log.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw CocoaError(.fileWriteUnknown) }
        defer { try? FileManager.default.removeItem(at: log) }
        let process = Process(), errors = try FileHandle(forUpdating: log)
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-c", command, title, path]
        var isFolder: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isFolder)
        guard exists else { throw AppError(String(localized: "“\(path)” no longer exists.")) }
        process.currentDirectoryURL = URL(fileURLWithPath: isFolder.boolValue ? path : (path as NSString).deletingLastPathComponent)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errors
        try process.run()
        process.waitUntilExit()
        try errors.seek(toOffset: 0)
        let message = String(decoding: try errors.read(upToCount: 4096) ?? Data(), as: UTF8.self)
        guard process.terminationStatus == 0 else {
            throw AppError(message.isEmpty ? String(localized: "The command ended with code \(process.terminationStatus).") : String(message.prefix(600)))
        }
    }
}

enum Cleanup {
    private static let system: Set<String> = ["/", "/system", "/usr", "/bin", "/sbin", "/private", "/dev", "/volumes", "/library", "/applications", "/users", "/cores", "/etc", "/var", "/tmp", "/opt",
                                              "/private/etc", "/private/var", "/private/tmp", "/private/var/db", "/private/var/folders"]

    // Scan locations, home folders and the folders that macOS needs are never deleted.
    static func isProtected(_ node: Node) -> Bool {
        guard node.kind == .file || node.kind == .folder else { return true }
        if node.flags.contains(.root) || node.flags.contains(.skippedMount) { return true }
        return isProtected(path: node.path)
    }

    static func isProtected(path: String) -> Bool { isSystem(path) || isChosen(path) }

    // In a folder that the person protects, or around one.
    static func isChosen(_ path: String) -> Bool {
        let folders = ProtectedFolders.list()
        guard !folders.isEmpty else { return false }
        let clean = location(path)
        return folders.contains { folder in
            let folder = location(folder)
            return clean == folder || clean.startsExactly(with: folder == "/" ? "/" : folder + "/") || folder.startsExactly(with: clean == "/" ? "/" : clean + "/")
        }
    }

    private static func isSystem(_ path: String) -> Bool {
        let clean = location(path), home = location(NSHomeDirectory())
        if system.contains(clean) || clean == home || home.startsExactly(with: clean + "/") { return true }
        if ["/system/", "/bin/", "/sbin/"].contains(where: clean.startsExactly) { return true }
        if clean.startsExactly(with: "/usr/") && !clean.startsExactly(with: "/usr/local/") { return true }
        if (clean as NSString).deletingLastPathComponent == "/users" { return true }
        return ["library", "documents", "desktop", "downloads", "library/application support", "library/preferences", "library/keychains", "library/containers"]
            .contains { clean == home + "/" + $0 }
    }

    // One spelling for each place. Paths can lead there through links, with other capitals or with extra parts such as "..".
    // The item itself can be a link, which is safe to delete.
    private static func location(_ path: String) -> String { place(path).lowercased() }

    static func place(_ path: String) -> String {
        func resolved(_ path: String) -> String? {
            guard let result = realpath(path, nil) else { return nil }
            defer { free(result) }
            return String(cString: result)
        }
        let parts = path.pathParts.filter { $0 != "." }
        var result = "/" + parts.joined(separator: "/")
        if parts.last == ".." { result = resolved(path) ?? result }
        else if let last = parts.last, let folder = resolved("/" + parts.dropLast().joined(separator: "/")) { result = (folder == "/" ? "" : folder) + "/" + last }
        let data = "/System/Volumes/Data"
        return result.startsExactly(with: data + "/") ? result.dropping(data) : result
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
    static func removeEmptyFolders(in path: String) -> [String] {
        var folders = [String]()
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
        guard let items = FileManager.default.enumerator(at: URL(fileURLWithPath: path), includingPropertiesForKeys: keys, options: [.skipsPackageDescendants]) else { return [] }
        for case let url as URL in items {
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isPackageKey])
            if values?.isDirectory == true, values?.isSymbolicLink != true, values?.isPackage != true { folders.append(url.path) }
        }
        return folders.sorted { $0.utf8.count > $1.utf8.count }.filter { folder in
            !isProtected(path: folder) && rmdir(folder) == 0
        }
    }

    // Replaces a duplicate with an APFS clone. Both files stay independent but share their disk space.
    static func replaceWithClone(of original: String, at copy: String) throws {
        func info(_ path: String) throws -> stat {
            var value = stat()
            guard lstat(path, &value) == 0, value.st_mode & S_IFMT == S_IFREG else { throw AppError(String(localized: "“\(path)” is no longer available.")) }
            return value
        }
        let first = try info(original), second = try info(copy)
        guard first.st_dev == second.st_dev else { throw AppError(String(localized: "Clones need both files on the same volume.")) }
        guard first.st_ino != second.st_ino else { return }
        guard second.st_nlink == 1 else { throw AppError(String(localized: "“\(copy)” has hard links.")) }
        // The scan can be old, so compare the contents again.
        guard first.st_size == second.st_size, let left = Duplicates.hash(original), left == Duplicates.hash(copy) else {
            throw AppError(String(localized: "“\(copy)” changed since the scan."))
        }
        let temporary = (copy as NSString).deletingLastPathComponent + "/.macdirstat-\(UUID().uuidString)"
        guard clonefile(original, temporary, UInt32(CLONE_NOFOLLOW)) == 0 else { throw AppError(String(localized: "Could not clone “\(original)”. \(String(cString: strerror(errno)))")) }
        var finished = false
        defer { if !finished { unlink(temporary) } }
        // The clone gets the dates, permissions and tags of the file that it replaces.
        let length = max(0, listxattr(temporary, nil, 0, XATTR_NOFOLLOW))
        var names = [CChar](repeating: 0, count: length)
        if length > 0, listxattr(temporary, &names, length, XATTR_NOFOLLOW) > 0 {
            for name in names.split(separator: 0) { removexattr(temporary, String(decoding: name.map { UInt8(bitPattern: $0) }, as: UTF8.self), XATTR_NOFOLLOW) }
        }
        guard copyfile(copy, temporary, nil, copyfile_flags_t(COPYFILE_METADATA)) == 0 else { throw AppError(String(localized: "Could not copy the file information of “\(copy)”.")) }
        var latest = stat()
        guard lstat(copy, &latest) == 0, latest.st_ino == second.st_ino, latest.st_mtimespec.tv_sec == second.st_mtimespec.tv_sec,
              latest.st_mtimespec.tv_nsec == second.st_mtimespec.tv_nsec, latest.st_size == second.st_size else { throw AppError(String(localized: "“\(copy)” changed during the replacement.")) }
        guard rename(temporary, copy) == 0 else { throw AppError(String(localized: "Could not replace “\(copy)”. \(String(cString: strerror(errno)))")) }
        finished = true
    }

    static func removeQuarantine(_ path: String) -> Int {
        var count = removexattr(path, "com.apple.quarantine", XATTR_NOFOLLOW) == 0 ? 1 : 0
        for case let name as String in FileManager.default.enumerator(atPath: path) ?? .init()
        where removexattr(path + "/" + name, "com.apple.quarantine", XATTR_NOFOLLOW) == 0 { count += 1 }
        return count
    }
}
