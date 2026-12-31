import Darwin
import Foundation

// Deletes one item. It counts what is gone and can stop between two files.
final class DeletionJob: @unchecked Sendable {
    enum Mode: String, Sendable { case trash, delete, emptyTrash }
    enum Outcome: Equatable, Sendable { case done, stopped, failed(String) }

    // Tells whether a path still leads to the item that was chosen.
    struct Identity: Equatable, Sendable {
        let device: Int32
        let inode: UInt64
        init?(_ path: String) {
            var info = stat()
            guard lstat(path, &info) == 0 else { return nil }
            (device, inode) = (info.st_dev, info.st_ino)
        }
    }

    let path: String
    let mode: Mode
    let identity: Identity?
    private let lock = NSLock()
    private var count = 0
    private var cancelled = false
    private var errors = [String]()
    // Where the item is in the Trash, to put it back later.
    private(set) var moved: Trashed?
    // Already missing items also finish with .done, but don't belong in deletion history.
    private(set) var didRemove = false

    // Returns where the item is now. Replaced in tests, which never use the real Trash.
    nonisolated(unsafe) static var moveToTrash: (String) throws -> String? = { path in
        var place: NSURL?
        try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: &place)
        return place?.path
    }

    init(_ path: String, _ mode: Mode, _ identity: Identity?) {
        self.path = path
        self.mode = mode
        self.identity = identity
    }

    var removed: Int { lock.withLock { count } }
    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() { lock.withLock { cancelled = true } }

    func run() -> Outcome {
        if mode == .emptyTrash { return emptyTrash() }
        // Something else already removed it.
        guard let now = Identity(path) else { return .done }
        guard now == identity else { return .failed(String(localized: "Another item is now at this path, so nothing was deleted.")) }
        guard !Cleanup.isProtected(path: path) else { return .failed(Cleanup.isChosen(path) ? String(localized: "This is in a protected folder.") : String(localized: "macOS needs this item.")) }
        if isCancelled { return .stopped }
        if mode == .trash {
            do {
                let place = try Self.moveToTrash(path)
                didRemove = true
                moved = place.flatMap { Trashed(path: path, trash: $0) }
                return .done
            } catch CocoaError.fileWriteNoPermission where path.hasPrefix("/Applications/") && path.hasSuffix(".app") {
                // Apps from the App Store belong to macOS. Finder asks for a password and then moves them.
                switch Finder.run("on run argv", "tell application \"Finder\" to return POSIX path of ((delete (POSIX file (item 1 of argv) as alias)) as alias)", "end run", arguments: [path]) {
                case .success(let place):
                    didRemove = true
                    moved = Trashed(path: path, trash: place.count > 1 && place.hasSuffix("/") ? String(place.dropLast()) : place)
                    return .done
                case .failure(let error): return .failed(error.localizedDescription)
                }
            } catch { return .failed(error.localizedDescription) }
        }
        return delete()
    }

    private func delete() -> Outcome {
        let state = removefile_state_alloc()
        defer { removefile_state_free(state) }
        let status: removefile_callback_t = { _, _, context in
            Unmanaged<DeletionJob>.fromOpaque(context!).takeUnretainedValue().step() ? Int32(REMOVEFILE_PROCEED) : Int32(REMOVEFILE_STOP)
        }
        let failure: removefile_callback_t = { state, path, context in
            var code: Int32 = 0
            removefile_state_get(state, UInt32(REMOVEFILE_STATE_ERRNO), &code)
            let job = Unmanaged<DeletionJob>.fromOpaque(context!).takeUnretainedValue()
            job.fail(path.map { String(cString: $0) } ?? "", code)
            return job.isCancelled ? Int32(REMOVEFILE_STOP) : Int32(REMOVEFILE_PROCEED)
        }
        let context = UnsafeRawPointer(Unmanaged.passUnretained(self).toOpaque())
        removefile_state_set(state, UInt32(REMOVEFILE_STATE_STATUS_CALLBACK), unsafeBitCast(status, to: UnsafeRawPointer.self))
        removefile_state_set(state, UInt32(REMOVEFILE_STATE_STATUS_CONTEXT), context)
        removefile_state_set(state, UInt32(REMOVEFILE_STATE_ERROR_CALLBACK), unsafeBitCast(failure, to: UnsafeRawPointer.self))
        removefile_state_set(state, UInt32(REMOVEFILE_STATE_ERROR_CONTEXT), context)
        // Symbolic links are removed, not followed, and other volumes inside the folder are left alone.
        let result = removefile(path, state, removefile_flags_t(REMOVEFILE_RECURSIVE))
        let code = errno
        guard Cleanup.exists(path) else {
            // Stopping during the last file still removes everything.
            didRemove = removed > 0
            return .done
        }
        if isCancelled { return .stopped }
        let list = lock.withLock { errors }
        if let first = list.first {
            return .failed(list.count == 1 ? first : first + " " + String(localized: "And \(list.count - 1) more."))
        }
        return .failed(String(cString: strerror(result == 0 ? EBUSY : code)))
    }

    private func step() -> Bool { lock.withLock { count += 1; return !cancelled } }

    private func fail(_ path: String, _ code: Int32) {
        // A folder with a file that can't be deleted isn't empty. The file itself says enough.
        guard code != ENOTEMPTY else { return }
        lock.withLock { errors.append("“\((path as NSString).lastPathComponent)”: \(String(cString: strerror(code)))") }
    }

    // Finder shows its own progress and asks for a password if it needs one.
    private func emptyTrash() -> Outcome {
        switch Finder.run("with timeout of 86400 seconds", "tell application \"Finder\" to empty trash", "end timeout") {
        case .success: .done
        case .failure(let error): .failed(error.message.isEmpty ? String(localized: "Finder could not empty the Trash.") : error.message)
        }
    }
}

private enum Finder {
    // Paths are arguments, never part of the script.
    static func run(_ lines: String..., arguments: [String] = []) -> Result<String, AppError> {
        let process = Process(), output = Pipe(), errors = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = lines.flatMap { ["-e", $0] } + arguments
        process.standardOutput = output
        process.standardError = errors
        do { try process.run() } catch { return .failure(AppError(error.localizedDescription)) }
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .newlines)
        let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        process.waitUntilExit()
        return process.terminationStatus == 0 ? .success(text) : .failure(AppError(message))
    }
}

// An item in the Trash and the place where it was.
struct Trashed: Sendable {
    let path: String
    let trash: String
    let identity: DeletionJob.Identity

    init?(path: String, trash: String) {
        guard let identity = DeletionJob.Identity(trash) else { return nil }
        (self.path, self.trash, self.identity) = (path, trash, identity)
    }

    // Never replaces another item.
    func putBack() throws {
        let name = (path as NSString).lastPathComponent, folder = (path as NSString).deletingLastPathComponent
        guard DeletionJob.Identity(trash) == identity else { throw AppError(String(localized: "“\(name)” is no longer in the Trash.")) }
        guard !Cleanup.exists(path) else { throw AppError(String(localized: "Another item is now at the old place of “\(name)”.")) }
        guard Cleanup.exists(folder) else { throw AppError(String(localized: "The folder of “\(name)” no longer exists.")) }
        if renamex_np(trash, path, UInt32(RENAME_EXCL)) == 0 { return }
        let code = errno
        guard code == EPERM || code == EACCES else { throw AppError("“\(name)”: " + String(cString: strerror(code))) }
        // Without Full Disk Access only Finder can take items out of the Trash.
        let result = Finder.run("on run argv", "tell application \"Finder\"", "set found to move (POSIX file (item 1 of argv) as alias) to (POSIX file (item 2 of argv) as alias)",
                                "if name of found is not (item 3 of argv) then set name of found to (item 3 of argv)", "end tell", "end run", arguments: [trash, folder, name.replacingOccurrences(of: ":", with: "/")])
        if case .failure(let error) = result { throw error }
    }
}
