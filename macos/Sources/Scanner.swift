import Darwin
import Foundation

struct ScanOptions: Codable, Equatable {
    var followMounts = false
    var skipHidden = false
    var minimumSize: Int64 = 0
    // Shell patterns. A pattern with a slash matches the whole path, others match one name.
    var excluded: [String] = []
    // Folders that only show their size.
    var sealed: Set<String> = []

    func isExcluded(_ name: String, _ path: String) -> Bool {
        excluded.contains { fnmatch($0, $0.contains("/") ? path : name, FNM_CASEFOLD) == 0 }
    }

    static func current(_ defaults: UserDefaults = .standard) -> ScanOptions {
        ScanOptions(followMounts: defaults.bool(forKey: "followMounts"), skipHidden: defaults.bool(forKey: "skipHidden"),
                    minimumSize: Int64(min(max(0, defaults.integer(forKey: "minimumSize")), 1 << 50)) * 1000,
                    excluded: (defaults.string(forKey: "excluded") ?? "").split(whereSeparator: \.isNewline)
                        .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty },
                    sealed: defaults.bool(forKey: "hideProtected") ? Set(ProtectedFolders.list(defaults)) : [])
    }
}

// Folders that the person chose in Settings. MacDirStat never deletes or changes anything in them.
enum ProtectedFolders {
    static func list(_ defaults: UserDefaults = .standard) -> [String] { defaults.stringArray(forKey: "protectedFolders") ?? [] }
    static func contains(_ path: String) -> Bool { list().contains { path == $0 || path.startsExactly(with: $0 == "/" ? "/" : $0 + "/") } }
    static func add(_ paths: [String]) { UserDefaults.standard.set(list() + paths.filter { !list().contains($0) }, forKey: "protectedFolders") }
    static func remove(_ paths: [String]) { UserDefaults.standard.set(list().filter { !paths.contains($0) }, forKey: "protectedFolders") }
}

struct ScanProgress {
    var files = 0
    var folders = 0
    var bytes: Int64 = 0
    var unreadable = 0
    var path = ""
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
        return VolumeSpace(total: info.totalBytes, free: info.freeBytes)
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
// The threads never change nodes that are already in the tree. They hand over each folder, and advance() adds it.
final class Scanner: @unchecked Sendable {
    // Tells whether a folder is still the same one with the same access.
    private struct Known: Equatable {
        let identity: Int32, mode: UInt16, owner: UInt32
        init(_ node: Node) { (identity, mode, owner) = (node.type, node.mode, node.owner) }
    }

    private struct Job {
        let node: Node
        let path: String
        // It is a protected folder or inside one.
        var sealed = false
        // The folders that were in it at the last scan.
        var known: [String: Known]?
    }

    // Scheduled scans run slower, so they don’t get in the way.
    var quality = QualityOfService.userInitiated
    private let targets: [String]
    private let options: ScanOptions
    private let condition = NSCondition()
    private var jobs = [Job]()
    private var active = 0
    private var paused = false
    private var stopped = false
    private var state = ScanProgress()
    private var ready = [FolderContents]()
    private var logical = false
    private let group = DispatchGroup()
    private var extensionIDs: [String: Int32] = ["": 0]
    private var extensionNames = [""]
    private var links = [ObjectIdentifier: HardLink]()
    private var blocks = [ObjectIdentifier: BlockMap]()
    private let wholeDisk: Bool
    private let systemContainer: String?
    private let part: Bool

    // Set wholeDisk when refreshing part of a scan of the startup disk. A part of a scan can be a protected folder, while a chosen one always shows its contents.
    init(_ targets: [String], options: ScanOptions = ScanOptions(), wholeDisk: Bool = false, part: Bool = false) {
        self.part = part
        // A folder inside another selected folder would be counted twice.
        let clean = targets.map { $0.count > 1 && $0.hasSuffix("/") ? String($0.dropLast()) : $0 }
        self.targets = clean.enumerated().filter { index, path in
            !clean.enumerated().contains { other, parent in
                (other < index && parent == path) || (parent != path && path.startsExactly(with: parent == "/" ? "/" : parent + "/")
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
        let tree = start(logical: logical)
        let spaces = wait()
        withLargeStack { self.finish(tree, spaces, logical: logical, free: free, unknown: unknown) }
        return tree
    }

    // Starts reading and returns a tree without contents. Call advance() to fill it, wait() until the end and then finish().
    func start(logical: Bool) -> FileTree {
        self.logical = logical
        let roots = targets.map { path -> Node in
            let node = Node.make(path, Volumes.space(path) == nil ? .folder : .volume)
            node.flags = .root
            var info = stat()
            if stat(path, &info) == 0 {
                node.modified = Int64(info.st_mtimespec.tv_sec)
                node.owner = info.st_uid
                node.mode = info.st_mode
                node.type = Self.identity(info.st_ino)
            }
            if part, options.sealed.contains(path) { node.flags.insert(.sealed) }
            return node
        }
        jobs = roots.map { Job(node: $0, path: $0.name, sealed: $0.flags.contains(.sealed)) }

        let root: Node
        if roots.count == 1 { root = roots[0] } else {
            root = Node.make("", .computer)
            root.children = roots
            for node in roots { node.parent = root }
        }
        let tree = FileTree(root: root)
        tree.beginReading()
        startThreads()
        return tree
    }

    // Reads folders of an earlier scan again. Folders inside them that are still the same are left alone, unless everything in them has to be read.
    // The tree stays as it is until it applies the result.
    func reread(_ tree: FileTree, _ folders: [(node: Node, everything: Bool)]) -> (folders: [FolderContents], extensions: [String], links: [ObjectIdentifier: HardLink], blocks: [ObjectIdentifier: BlockMap]) {
        extensionNames = tree.extensions
        extensionIDs = Dictionary(tree.extensions.enumerated().map { ($1, Int32($0)) }, uniquingKeysWith: { first, _ in first })
        jobs = folders.map { node, everything in
            Job(node: node, path: node.path, sealed: node.flags.contains(.sealed), known: everything ? nil
                : Dictionary(tree.contents(node).filter { !$0.isLeaf }.map { ($0.name, Known($0)) }, uniquingKeysWith: { first, _ in first }))
        }
        startThreads()
        group.wait()
        return (ready, extensionNames, links, blocks)
    }

    // Reads folders of a scan again while the tree shows what is found. Call advance() to fill it, wait() until the end and then finishAgain().
    func start(_ tree: FileTree, again folders: [(node: Node, info: stat)], logical: Bool) {
        self.logical = logical
        extensionNames = tree.extensions
        extensionIDs = Dictionary(tree.extensions.enumerated().map { ($1, Int32($0)) }, uniquingKeysWith: { first, _ in first })
        tree.beginReading(again: folders, sealed: options.sealed, logical: logical)
        jobs = folders.map { Job(node: $0.node, path: $0.node.path, sealed: $0.node.flags.contains(.sealed)) }
        startThreads()
    }

    func finishAgain(_ tree: FileTree, _ spaces: [String: VolumeSpace], keeping: Bool, logical: Bool, free: Bool, unknown: Bool) {
        if keeping { advance(tree, logical: logical) }
        tree.endReading(keeping: keeping, links: links, blocks: blocks)
        if keeping { for node in tree.roots { if let space = spaces[node.name] { tree.spaces[ObjectIdentifier(node)] = space } } }
        tree.recompute(logical: logical, free: free, unknown: unknown)
    }

    static func identity(_ inode: UInt64) -> Int32 { Int32(truncatingIfNeeded: inode ^ inode >> 32) }

    private func startThreads() {
        for _ in 0..<max(2, min(16, ProcessInfo.processInfo.activeProcessorCount)) {
            group.enter()
            let thread = Thread { [self] in work(); group.leave() }
            thread.qualityOfService = quality
            thread.stackSize = 1 << 20
            thread.start()
        }
    }

    // Adds the folders that were read since the last call.
    func advance(_ tree: FileTree, logical: Bool) {
        let (folders, names) = condition.withLock {
            defer { ready = [] }
            return (ready, extensionNames)
        }
        tree.add(folders, extensions: names, logical: logical)
    }

    // Blocks until all threads are done and returns the space of each scanned volume.
    func wait() -> [String: VolumeSpace] {
        group.wait()
        return Dictionary(targets.compactMap { path in Volumes.space(path).map { (path, $0) } }, uniquingKeysWith: { first, _ in first })
    }

    func finish(_ tree: FileTree, _ spaces: [String: VolumeSpace], logical: Bool, free: Bool, unknown: Bool) {
        advance(tree, logical: logical)
        tree.links = links
        tree.blocks = blocks
        for node in tree.roots { tree.spaces[ObjectIdentifier(node)] = spaces[node.name] }
        tree.incomplete = stopped
        tree.scanned = Date()
        tree.endReading()
        tree.recompute(logical: logical, free: free, unknown: unknown)
    }

    private func work() {
        avoidCloudDownloads()
        let size = 256 * 1024
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
        defer { buffer.deallocate() }
        var types = [String: Int32]()
        // Each thread fills the same list again and again. Growing a new one for every folder would leave gaps in the memory between the items.
        var list = [Node]()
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
            read(job, buffer, size, &types, &list)
        }
    }

    private func read(_ job: Job, _ buffer: UnsafeMutableRawPointer, _ size: Int, _ types: inout [String: Int32], _ list: inout [Node]) {
        let node = job.node
        let prefix = job.path == "/" ? "/" : job.path + "/"
        list.removeAll(keepingCapacity: true)
        var next = [Job](), found = [(ObjectIdentifier, HardLink)](), maps = [(ObjectIdentifier, BlockMap)]()
        var bytes: Int64 = 0, lengths: Int64 = 0
        var files = 0, unreadable = 0
        var kept = Set<ObjectIdentifier>()
        // Other threads may read this node, so its flags are handed over with the contents.
        var flags: Flags = []

        let descriptor = open(job.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NONBLOCK)
        if descriptor < 0 {
            // EDEADLK means that the folder is only in the cloud.
            if errno == EDEADLK || node.flags.contains(.cloudOnly) { flags.insert(.cloudOnly) }
            else { flags.insert(.unreadable); unreadable = 1 }
        } else {
            defer { close(descriptor) }
            var request = attrlist()
            request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
            request.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS) | attrgroup_t(ATTR_CMN_NAME) | attrgroup_t(ATTR_CMN_DEVID)
                | attrgroup_t(ATTR_CMN_OBJTYPE) | attrgroup_t(ATTR_CMN_MODTIME) | attrgroup_t(ATTR_CMN_OWNERID) | attrgroup_t(ATTR_CMN_ACCESSMASK)
                | attrgroup_t(ATTR_CMN_FLAGS) | attrgroup_t(ATTR_CMN_FILEID) | attrgroup_t(ATTR_CMN_ERROR)
            request.dirattr = attrgroup_t(ATTR_DIR_MOUNTSTATUS)
            request.fileattr = attrgroup_t(ATTR_FILE_LINKCOUNT) | attrgroup_t(ATTR_FILE_TOTALSIZE) | attrgroup_t(ATTR_FILE_ALLOCSIZE)
            request.forkattr = attrgroup_t(ATTR_CMNEXT_EXT_FLAGS)
            while !isStopped {
                let count = getattrlistbulk(descriptor, &request, buffer, size, UInt64(FSOPT_ATTR_CMN_EXTENDED))
                if count == 0 { break }
                if count < 0 {
                    if errno == EINTR { continue }
                    if errno == EDEADLK { flags.insert(.cloudOnly) } else { flags.insert(.unreadable); unreadable += 1 }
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
                    if options.skipHidden && hidden || options.isExcluded(name, path) { continue }
                    let folder = object == VDIR.rawValue
                    let child = Node.make(name, folder ? .folder : .file)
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
                        else if failure == 0 {
                            child.type = Self.identity(inode)
                            let seals = !job.sealed && !options.sealed.isEmpty && options.sealed.contains(path)
                            if seals { child.flags.insert(.sealed) }
                            if job.known?[name] == Known(child) { kept.insert(ObjectIdentifier(child)) } else { next.append(Job(node: child, path: path, sealed: job.sealed || seals)) }
                        }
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
                        let extended = given.forkattr & attrgroup_t(ATTR_CMNEXT_EXT_FLAGS) != 0 ? take(UInt64.self) : 0
                        if extended & UInt64(EF_MAY_SHARE_BLOCKS) != 0, object == VREG.rawValue, child.physical > 0, !child.flags.contains(.cloudOnly) {
                            let file = openat(descriptor, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
                            if file >= 0 {
                                if let map = BlockMap(file, device: device, physical: child.physical, length: child.logical) { maps.append((ObjectIdentifier(child), map)) }
                                close(file)
                            }
                        }
                        files += 1
                        bytes += child.physical
                        lengths += child.logical
                    }
                    list.append(child)
                }
            }
        }
        Node.sort(&list, logical)
        // Exactly as large as needed, because this one stays in memory.
        let children = list.withUnsafeBufferPointer { Array($0) }
        let contents = FolderContents(node: node, children: children, reading: next.map(\.node), sealed: job.sealed, kept: kept, flags: flags, files: files, physical: bytes, logical: lengths)

        condition.withLock {
            // A folder is always handed over before the folders inside it.
            ready.append(contents)
            for (id, link) in found { links[id] = link }
            for (id, map) in maps { blocks[id] = map }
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
