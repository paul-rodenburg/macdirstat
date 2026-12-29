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
        guard !Cleanup.isProtected(path: path) else { return .failed(String(localized: "macOS needs this item.")) }
        if isCancelled { return .stopped }
        if mode == .trash {
            do {
                try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil)
                return .done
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
        guard Cleanup.exists(path) else { return .done }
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
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", "with timeout of 86400 seconds", "-e", "tell application \"Finder\" to empty trash", "-e", "end timeout"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = pipe
        do { try process.run() } catch { return .failed(error.localizedDescription) }
        let message = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return process.terminationStatus == 0 ? .done : .failed(message.isEmpty ? String(localized: "Finder could not empty the Trash.") : message.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
