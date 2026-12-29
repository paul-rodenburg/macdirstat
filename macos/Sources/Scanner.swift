import Darwin
import Foundation

struct ScanOptions {
    var followMounts = false
    var skipHidden = false
    var minimumSize: Int64 = 0
    // Shell patterns. A pattern with a slash matches the whole path, others match one name.
    var excluded: [String] = []

    static func current(_ defaults: UserDefaults = .standard) -> ScanOptions {
        ScanOptions(followMounts: defaults.bool(forKey: "followMounts"), skipHidden: defaults.bool(forKey: "skipHidden"),
                    minimumSize: Int64(defaults.integer(forKey: "minimumSize")) * 1000,
                    excluded: (defaults.string(forKey: "excluded") ?? "").split(whereSeparator: \.isNewline)
                        .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
    }
}

struct ScanProgress {
    struct Branch: Identifiable {
        let id: Int
        let name: String
        var bytes: Int64 = 0
        var pending = 1
    }
    var files = 0
    var folders = 0
    var bytes: Int64 = 0
    var unreadable = 0
    var path = ""
    var branches: [Branch] = []
}

enum Volumes {
    static func info(_ path: String) -> statfs? {
        var value = statfs()
        return statfs(path, &value) == 0 ? value : nil
    }

    static func text<T>(_ value: T) -> String {
        withUnsafeBytes(of: value) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    static func mountPoint(_ info: statfs) -> String { text(info.f_mntonname) }

    // "/dev/disk3s5" and "/dev/disk3s1s1" share the APFS container "/dev/disk3".
    static func container(_ info: statfs) -> String? {
        let device = text(info.f_mntfromname)
        guard let match = device.firstMatch(of: /^\/dev\/disk\d+/) else { return nil }
        return String(match.0)
    }

    static func space(_ path: String) -> VolumeSpace? {
        guard let info = info(path), mountPoint(info) == path else { return nil }
        let block = Int64(info.f_bsize)
        return VolumeSpace(total: Int64(info.f_blocks) * block, free: Int64(info.f_bavail) * block)
    }

    // Folders on the data volume that already appear at their usual place under "/".
    static let firmlinkTargets: Set<String> = {
        guard let text = try? String(contentsOfFile: "/usr/share/firmlinks", encoding: .utf8) else { return [] }
        return Set(text.split(separator: "\n").compactMap { $0.split(separator: "\t").last.map { "/System/Volumes/Data/" + $0 } })
    }()
}

// Never download cloud files while reading folders or contents on this thread.
func avoidCloudDownloads() {
    _ = setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
}

// Reads folders on several threads with getattrlistbulk, which returns names and sizes without a stat call for each file.
final class Scanner: @unchecked Sendable {
    private struct Job {
        let node: Node
        let path: String
        let branch: Int
    }

    private let targets: [String]
    private let options: ScanOptions
    private let condition = NSCondition()
    private var jobs = [Job]()
    private var active = 0
    private var paused = false
    private var stopped = false
    private var state = ScanProgress()
    private var extensionIDs: [String: Int32] = ["": 0]
    private var extensionNames = [""]
    private var links = [ObjectIdentifier: HardLink]()
    private let wholeDisk: Bool
    private let systemContainer: String?

    // Set wholeDisk when refreshing part of a scan of the startup disk.
    init(_ targets: [String], options: ScanOptions = ScanOptions(), wholeDisk: Bool = false) {
        // A folder inside another selected folder would be counted twice.
        let clean = targets.map { $0.count > 1 && $0.hasSuffix("/") ? String($0.dropLast()) : $0 }
        self.targets = clean.enumerated().filter { index, path in
            !clean.enumerated().contains { other, parent in
                (other < index && parent == path) || (parent != path && path.hasPrefix(parent == "/" ? "/" : parent + "/")
                    && !(parent == "/" && path.hasPrefix("/Volumes/")))
            }
        }.map(\.element)
        self.options = options
        self.wholeDisk = wholeDisk || clean.contains("/")
        systemContainer = Volumes.info("/").flatMap(Volumes.container)
    }

    var progress: ScanProgress { condition.withLock { state } }
    var isPaused: Bool { condition.withLock { paused } }
    var isStopped: Bool { condition.withLock { stopped } }

    func setPaused(_ value: Bool) {
        condition.withLock { paused = value; condition.broadcast() }
    }

    func stop() {
        condition.withLock { stopped = true; paused = false; condition.broadcast() }
    }

    // Blocks until the scan ends. A stopped scan returns what it found and is marked as incomplete.
    func run(logical: Bool = false, free: Bool = false, unknown: Bool = false) -> FileTree {
        let roots = targets.map { path -> Node in
            let node = Node(path, Volumes.space(path) == nil ? .folder : .volume)
            node.flags = .root
            var info = stat()
            if stat(path, &info) == 0 {
                node.modified = Int64(info.st_mtimespec.tv_sec)
                node.owner = info.st_uid
                node.mode = info.st_mode
            }
            return node
        }
        jobs = roots.enumerated().map { Job(node: $1, path: $1.name, branch: roots.count > 1 ? $0 : -1) }
        if roots.count > 1 { state.branches = roots.enumerated().map { .init(id: $0, name: $1.displayName) } }

        let group = DispatchGroup()
        for _ in 0..<max(2, min(16, ProcessInfo.processInfo.activeProcessorCount)) {
            group.enter()
            let thread = Thread { [self] in work(); group.leave() }
            thread.qualityOfService = .userInitiated
            thread.stackSize = 1 << 20
            thread.start()
        }
        group.wait()

        let root: Node
        if roots.count == 1 { root = roots[0] } else {
            root = Node("", .computer)
            root.children = roots
            for node in roots { node.parent = root }
        }
        var spaces = [ObjectIdentifier: VolumeSpace]()
        for node in roots { spaces[ObjectIdentifier(node)] = Volumes.space(node.name) }
        let tree = FileTree(root: root, extensions: extensionNames, links: links, spaces: spaces)
        tree.incomplete = stopped
        withLargeStack { tree.recompute(logical: logical, free: free, unknown: unknown) }
        return tree
    }

    private func work() {
        avoidCloudDownloads()
        let size = 256 * 1024
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
        defer { buffer.deallocate() }
        var types = [String: Int32]()
        while true {
            condition.lock()
            while !stopped && (paused || (jobs.isEmpty && active > 0)) { condition.wait() }
            guard !stopped, let job = jobs.popLast() else {
                condition.broadcast()
                condition.unlock()
                return
            }
            active += 1
            state.path = job.path
            condition.unlock()
            read(job, buffer, size, &types)
        }
    }

    private func read(_ job: Job, _ buffer: UnsafeMutableRawPointer, _ size: Int, _ types: inout [String: Int32]) {
        let node = job.node
        let prefix = job.path == "/" ? "/" : job.path + "/"
        var children = [Node](), next = [Job](), found = [(ObjectIdentifier, HardLink)]()
        var bytes: Int64 = 0
        var files = 0, unreadable = 0

        let descriptor = open(job.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NONBLOCK)
        if descriptor < 0 {
            // EDEADLK means that the folder is only in the cloud.
            if errno == EDEADLK || node.flags.contains(.cloudOnly) { node.flags.insert(.cloudOnly) }
            else { node.flags.insert(.unreadable); unreadable = 1 }
        } else {
            defer { close(descriptor) }
            var request = attrlist()
            request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
            request.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS) | attrgroup_t(ATTR_CMN_NAME) | attrgroup_t(ATTR_CMN_DEVID)
                | attrgroup_t(ATTR_CMN_OBJTYPE) | attrgroup_t(ATTR_CMN_MODTIME) | attrgroup_t(ATTR_CMN_OWNERID) | attrgroup_t(ATTR_CMN_ACCESSMASK)
                | attrgroup_t(ATTR_CMN_FLAGS) | attrgroup_t(ATTR_CMN_FILEID) | attrgroup_t(ATTR_CMN_ERROR)
            request.dirattr = attrgroup_t(ATTR_DIR_MOUNTSTATUS)
            request.fileattr = attrgroup_t(ATTR_FILE_LINKCOUNT) | attrgroup_t(ATTR_FILE_TOTALSIZE) | attrgroup_t(ATTR_FILE_ALLOCSIZE)
            while !isStopped {
                let count = getattrlistbulk(descriptor, &request, buffer, size, 0)
                if count == 0 { break }
                if count < 0 {
                    if errno == EINTR { continue }
                    if errno == EDEADLK { node.flags.insert(.cloudOnly) } else { node.flags.insert(.unreadable); unreadable += 1 }
                    break
                }
                var entry = buffer
                for _ in 0..<count {
                    let length = entry.loadUnaligned(as: UInt32.self)
                    defer { entry += Int(length) }
                    var field = entry + 4
                    func take<T>(_ type: T.Type) -> T {
                        let value = field.loadUnaligned(as: type)
                        field += (MemoryLayout<T>.size + 3) & ~3
                        return value
                    }
                    let given = take(attribute_set_t.self)
                    func has<T: BinaryInteger>(_ attribute: T) -> Bool { given.commonattr & attrgroup_t(truncatingIfNeeded: attribute) != 0 }
                    let failure = has(ATTR_CMN_ERROR) ? take(UInt32.self) : 0
                    guard has(ATTR_CMN_NAME) else { continue }
                    let nameField = field
                    let reference = take(attrreference_t.self)
                    let characters = (nameField + Int(reference.attr_dataoffset)).assumingMemoryBound(to: UInt8.self)
                    let name = String(decoding: UnsafeBufferPointer(start: characters, count: max(0, Int(reference.attr_length) - 1)), as: UTF8.self)
                    let device = has(ATTR_CMN_DEVID) ? take(dev_t.self) : 0
                    let object = has(ATTR_CMN_OBJTYPE) ? take(fsobj_type_t.self) : 0
                    let modified = has(ATTR_CMN_MODTIME) ? take(timespec.self) : timespec()
                    let owner = has(ATTR_CMN_OWNERID) ? take(uid_t.self) : 0
                    let access = has(ATTR_CMN_ACCESSMASK) ? take(UInt32.self) : 0
                    let status = has(ATTR_CMN_FLAGS) ? take(UInt32.self) : 0
                    let inode = has(ATTR_CMN_FILEID) ? take(UInt64.self) : 0

                    let path = prefix + name
                    let hidden = name.utf8.first == UInt8(ascii: ".") || status & UInt32(UF_HIDDEN) != 0
                    if options.skipHidden && hidden || isExcluded(name, path) { continue }
                    let folder = object == VDIR.rawValue
                    let child = Node(name, folder ? .folder : .file)
                    child.parent = node
                    child.modified = Int64(modified.tv_sec)
                    child.owner = owner
                    child.mode = UInt16(truncatingIfNeeded: access)
                    if hidden { child.flags.insert(.hidden) }
                    if status & UInt32(SF_DATALESS) != 0 { child.flags.insert(.cloudOnly) }
                    if failure != 0 { child.flags.insert(.unreadable); unreadable += 1 }

                    if folder {
                        let mount = given.dirattr & attrgroup_t(ATTR_DIR_MOUNTSTATUS) != 0 ? take(UInt32.self) : 0
                        if wholeDisk && Volumes.firmlinkTargets.contains(path) { continue }
                        if mount & UInt32(DIR_MNTSTATUS_MNTPOINT) != 0 && !entersMount(path) { child.flags.insert(.skippedMount) }
                        else if failure == 0 { next.append(Job(node: child, path: path, branch: job.branch)) }
                    } else {
                        let linkCount = given.fileattr & attrgroup_t(ATTR_FILE_LINKCOUNT) != 0 ? take(UInt32.self) : 1
                        child.logical = given.fileattr & attrgroup_t(ATTR_FILE_TOTALSIZE) != 0 ? take(Int64.self) : 0
                        child.physical = given.fileattr & attrgroup_t(ATTR_FILE_ALLOCSIZE) != 0 ? take(Int64.self) : 0
                        if options.minimumSize > 0 && child.logical < options.minimumSize { continue }
                        if object == VLNK.rawValue { child.flags.insert(.symlink) }
                        let suffix = Node.fileExtension(name)
                        if let known = types[suffix] { child.type = known } else {
                            child.type = identifier(suffix)
                            types[suffix] = child.type
                        }
                        if linkCount > 1 {
                            child.flags.insert(.hardlink)
                            found.append((ObjectIdentifier(child), HardLink(device: device, inode: inode, physical: child.physical)))
                        }
                        files += 1
                        bytes += child.physical
                    }
                    children.append(child)
                }
            }
        }
        node.children = children

        condition.withLock {
            if job.branch < 0 && !next.isEmpty {
                // The first level becomes the list of branches in the progress view.
                for index in next.indices {
                    next[index] = Job(node: next[index].node, path: next[index].path, branch: state.branches.count)
                    state.branches.append(.init(id: state.branches.count, name: next[index].node.name))
                }
            } else if job.branch >= 0 {
                state.branches[job.branch].bytes += bytes
                state.branches[job.branch].pending += next.count - 1
            }
            for (id, link) in found { links[id] = link }
            state.files += files
            state.folders += next.count
            state.bytes += bytes
            state.unreadable += unreadable
            jobs += next
            active -= 1
            condition.broadcast()
        }
    }

    private func identifier(_ suffix: String) -> Int32 {
        condition.withLock {
            if let id = extensionIDs[suffix] { return id }
            let id = Int32(extensionNames.count)
            extensionNames.append(suffix)
            extensionIDs[suffix] = id
            return id
        }
    }

    private func isExcluded(_ name: String, _ path: String) -> Bool {
        options.excluded.contains { fnmatch($0, $0.contains("/") ? path : name, FNM_CASEFOLD) == 0 }
    }

    // A scan of the startup disk includes the system volumes that share its space, but no snapshots, network or other disks.
    private func entersMount(_ path: String) -> Bool {
        if targets.contains(path) { return false }
        guard let info = Volumes.info(path) else { return false }
        let device = Volumes.text(info.f_mntfromname)
        if wholeDisk && path.hasPrefix("/System/Volumes/") {
            return systemContainer != nil && Volumes.container(info) == systemContainer && !device.contains("@")
        }
        return options.followMounts && !device.contains("@") && !["autofs", "devfs"].contains(Volumes.text(info.f_fstypename))
    }
}

// Deep folder trees need more stack than a dispatch worker has.
func withLargeStack(_ body: @escaping () -> Void) {
    let done = DispatchSemaphore(value: 0)
    let thread = Thread { body(); done.signal() }
    thread.stackSize = 64 << 20
    thread.qualityOfService = .userInitiated
    thread.start()
    done.wait()
}
