import Foundation

// Only value types cross the USB session boundary. libmtp owns the device and storage pointers.
struct MTPDevice: Identifiable, Sendable {
    let id: String
    let name: String
    private static let access = NSLock()
    private static let initialize: Void = LIBMTP_Init()

    private static func withDevices<T>(_ body: ([(MTPDevice, UnsafeMutablePointer<LIBMTP_raw_device_t>)]) throws -> T) throws -> T {
        try access.withLock {
            _ = initialize
            var raw: UnsafeMutablePointer<LIBMTP_raw_device_t>?
            var count: Int32 = 0
            let status = LIBMTP_Detect_Raw_Devices(&raw, &count)
            defer { free(raw) }
            if status == LIBMTP_ERROR_NO_DEVICE_ATTACHED { return try body([]) }
            guard status == LIBMTP_ERROR_NONE else { throw AppError(String(localized: "Couldn’t search for USB devices.")) }
            guard let raw else { return try body([]) }
            return try body((0..<Int(count)).map { index in
                let device = raw[index], entry = device.device_entry
                let name = [entry.vendor, entry.product].compactMap { $0.map { String(cString: $0) } }.joined(separator: " ")
                let id = "\(device.bus_location)-\(device.devnum)-\(entry.vendor_id)-\(entry.product_id)"
                return (MTPDevice(id: id, name: name.isEmpty ? "MTP \(id)" : name), raw.advanced(by: index))
            })
        }
    }

    static func discover() throws -> [MTPDevice] { try withDevices { $0.map(\.0) } }

    func scan(options: ScanOptions, progress: TaskProgress) throws -> FileTree {
        try Self.withDevices { devices in
            guard !progress.isCancelled else { throw CancellationError() }
            guard let raw = devices.first(where: { $0.0.id == id })?.1,
                  let device = LIBMTP_Open_Raw_Device_Uncached(raw) else {
                throw AppError(String(localized: "Couldn’t open the MTP device. Unlock it, choose File Transfer and close other USB transfer apps."))
            }
            defer { LIBMTP_Release_Device(device) }
            var stores = [MTPStorage]()
            var next = device.pointee.storage
            while let storage = next {
                let value = storage.pointee
                stores.append(MTPStorage(id: value.id, name: value.StorageDescription.map { String(cString: $0) } ?? "MTP \(value.id)"))
                next = value.next
            }
            return try build(stores, options: options, progress: progress) { storage, folder in
                var handles: UnsafeMutablePointer<UInt32>?
                LIBMTP_Clear_Errorstack(device)
                let count = LIBMTP_Get_Children(device, storage, folder, &handles)
                defer { free(handles) }
                guard count == 0 || count > 0 && handles != nil else { throw AppError(String(localized: "Couldn’t read this folder.")) }
                return Array(UnsafeBufferPointer(start: handles, count: Int(count)))
            } metadata: { id in
                guard let file = LIBMTP_Get_Filemetadata(device, id) else { return nil }
                defer { LIBMTP_destroy_file_t(file) }
                let item = file.pointee
                guard let filename = item.filename else { return nil }
                return MTPItem(name: String(cString: filename), folder: item.filetype == LIBMTP_FILETYPE_FOLDER,
                               size: item.filesize, modified: Int64(item.modificationdate))
            }
        }
    }

    // MTP reports lengths, not allocated blocks. Use file sizes throughout the read-only snapshot.
    func build(_ stores: [MTPStorage], options: ScanOptions, progress: TaskProgress,
               children: (UInt32, UInt32) throws -> [UInt32], metadata: (UInt32) -> MTPItem?) throws -> FileTree {
        func component(_ name: String) -> String {
            name.replacingOccurrences(of: "/", with: "∕").replacingOccurrences(of: "\\", with: "⧵")
        }
        let root = Node.make("mtp://" + component(name), .volume)
        root.flags = .root
        let tree = FileTree(root: root)
        var types: [String: Int32] = ["": 0]
        var total: Int64 = 0
        var accessible = false
        for storage in stores {
            let label = component(storage.name)
            let unique = label.isEmpty || root.children.contains { $0.name == label } ? "\(label) [\(storage.id)]" : label
            let volume = Node.make(unique, .folder)
            volume.parent = root
            root.children.append(volume)
            var stack = [(volume, UInt32.max, 0)]
            var seen = Set<UInt32>()
            while let (folder, handle, depth) = stack.popLast() {
                if progress.isCancelled { throw CancellationError() }
                guard depth < 256, let ids = try? children(storage.id, handle) else {
                    folder.flags.insert(.unreadable)
                    tree.incomplete = true
                    continue
                }
                accessible = true
                let prefix = folder.path + "/"
                for id in ids {
                    if progress.isCancelled { throw CancellationError() }
                    guard seen.insert(id).inserted, let item = metadata(id), !item.name.isEmpty else {
                        tree.incomplete = true
                        continue
                    }
                    let name = component(item.name)
                    if options.skipHidden && name.hasPrefix(".") || options.isExcluded(name, prefix + name) { continue }
                    let node = Node.make(name, item.folder ? .folder : .file)
                    if item.folder {
                        stack.append((node, id, depth + 1))
                    } else {
                        guard let size = Int64(exactly: item.size), size <= Int64.max - total else { tree.incomplete = true; continue }
                        if size < options.minimumSize { continue }
                        total += size
                        node.physical = size
                        node.logical = size
                        let suffix = Node.fileExtension(name)
                        if types[suffix] == nil { types[suffix] = Int32(tree.extensions.count); tree.extensions.append(suffix) }
                        node.type = types[suffix]!
                    }
                    node.modified = item.modified
                    node.parent = folder
                    folder.children.append(node)
                }
            }
        }
        guard accessible else { throw AppError(String(localized: "No accessible storage. Unlock the device and allow file transfer.")) }
        tree.recompute(logical: true, free: false, unknown: false)
        return tree
    }
}

struct MTPStorage {
    let id: UInt32
    let name: String
}

struct MTPItem {
    let name: String
    let folder: Bool
    var size: UInt64 = 0
    var modified: Int64 = 0
}
