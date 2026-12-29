import Darwin
import Foundation

// Works out how much space comes free when a set of items is deleted together.
enum Reclaim {
    struct Result: Equatable, Sendable {
        // The space that the files use now. Files that share all of their storage count once.
        var used: Int64 = 0
        var freed: Int64 = 0
        var kept: Int64 { max(0, used - freed) }
    }

    private struct Sharing {
        // The bytes that only this file uses, without parts that a clone or a snapshot also needs.
        let own: Int64
        let clone: UInt64
        let copies: Int
    }

    private struct Key: Hashable { let device: Int32; let id: UInt64 }

    // Parts of a disk that files outside the set use. They come from a scan, and are only needed for changed copies of a clone,
    // because APFS counts exact clones by itself.
    struct Outside: Sendable {
        private var ranges = [Int32: [Range<Int64>]]()

        init(_ maps: some Sequence<BlockMap>) {
            for map in maps { ranges[map.device, default: []] += map.extents }
            for (device, list) in ranges {
                var merged = [Range<Int64>]()
                for range in list.sorted(by: { $0.lowerBound < $1.lowerBound }) {
                    if let last = merged.last, range.lowerBound <= last.upperBound { merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound) }
                    else { merged.append(range) }
                }
                ranges[device] = merged
            }
        }

        var isEmpty: Bool { ranges.isEmpty }

        func overlap(_ map: BlockMap) -> Int64 {
            guard let list = ranges[map.device] else { return 0 }
            return map.extents.reduce(0) { total, extent in
                var low = 0, high = list.count
                while low < high { let middle = (low + high) / 2; if list[middle].upperBound <= extent.lowerBound { low = middle + 1 } else { high = middle } }
                var bytes: Int64 = 0
                while low < list.count, list[low].lowerBound < extent.upperBound {
                    bytes += min(extent.upperBound, list[low].upperBound) - max(extent.lowerBound, list[low].lowerBound)
                    low += 1
                }
                return total + bytes
            }
        }
    }

    static func measure(_ paths: [String], outside: Outside = Outside([]), isCancelled: () -> Bool = { false }) -> Result? {
        var result = Result()
        var links = [Key: (left: Int, bytes: Int64, own: Int64)]()
        var clones = [Key: (left: Int, bytes: Int64, own: Int64, shared: Int64)]()

        func add(_ path: UnsafePointer<CChar>, _ info: stat) {
            guard info.st_mode & S_IFMT == S_IFREG, info.st_flags & UInt32(SF_DATALESS) == 0 else { return }
            let blocks = Int64(info.st_blocks) * 512
            let sharing = sharing(path)
            let own = min(blocks, sharing?.own ?? blocks)
            if info.st_nlink > 1 {
                // A hard link frees nothing until every other path to the file is gone too.
                let key = Key(device: info.st_dev, id: info.st_ino)
                if links[key] == nil { result.used += blocks }
                links[key, default: (Int(info.st_nlink), blocks, sharing.map { $0.copies > 1 ? 0 : own } ?? own)].left -= 1
            } else if let sharing, sharing.copies > 1 {
                let key = Key(device: info.st_dev, id: sharing.clone)
                if clones[key] == nil {
                    result.used += blocks
                    clones[key] = (sharing.copies, blocks, 0, outside.isEmpty ? 0 : usedOutside(path, info, blocks))
                }
                clones[key]!.left -= 1
                clones[key]!.own += own
            } else {
                result.used += blocks
                result.freed += own
            }
        }

        func usedOutside(_ path: UnsafePointer<CChar>, _ info: stat, _ blocks: Int64) -> Int64 {
            let file = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard file >= 0 else { return 0 }
            defer { close(file) }
            return BlockMap(file, device: info.st_dev, physical: blocks, length: info.st_size).map(outside.overlap) ?? 0
        }

        let names = paths.map { strdup($0) }
        defer { names.forEach { free($0) } }
        var list: [UnsafeMutablePointer<CChar>?] = names + [nil]
        guard !paths.isEmpty, let walk = fts_open(&list, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else { return result }
        defer { fts_close(walk) }
        while let entry = fts_read(walk) {
            if isCancelled() { return nil }
            if Int32(entry.pointee.fts_info) == FTS_F, let info = entry.pointee.fts_statp?.pointee { add(entry.pointee.fts_path, info) }
        }
        for item in links.values where item.left <= 0 { result.freed += item.own }
        // The last clone frees the storage of all of them.
        for item in clones.values { result.freed += item.left <= 0 ? max(item.own, item.bytes - item.shared) : item.own }
        return result
    }

    private static func sharing(_ path: UnsafePointer<CChar>) -> Sharing? {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
        let wanted = attrgroup_t(ATTR_CMNEXT_PRIVATESIZE) | attrgroup_t(ATTR_CMNEXT_CLONEID) | attrgroup_t(ATTR_CMNEXT_CLONE_REFCNT)
        request.forkattr = wanted
        return withUnsafeTemporaryAllocation(byteCount: 64, alignment: 8) { buffer in
            guard getattrlist(path, &request, buffer.baseAddress!, 64, UInt32(FSOPT_ATTR_CMN_EXTENDED | FSOPT_NOFOLLOW)) == 0 else { return nil }
            let given = buffer.loadUnaligned(fromByteOffset: 4, as: attribute_set_t.self)
            // Disks with another format don’t have these values.
            guard given.forkattr & wanted == wanted else { return nil }
            let start = 4 + MemoryLayout<attribute_set_t>.size
            let copies = buffer.loadUnaligned(fromByteOffset: start + 16, as: UInt32.self)
            guard copies > 0 else { return nil }
            return Sharing(own: buffer.loadUnaligned(fromByteOffset: start, as: Int64.self), clone: buffer.loadUnaligned(fromByteOffset: start + 8, as: UInt64.self), copies: Int(copies))
        }
    }
}
