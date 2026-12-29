import Foundation

// A disk with its free space. The app, its widget and its menu bar item share this file.
struct Disk: Identifiable, Hashable, Sendable {
    let path: String
    let name: String
    let total: Int64
    let free: Int64
    var id: String { path }
    var used: Double { total > 0 ? Double(total - free) / Double(total) : 0 }
    var freeShare: Double { 1 - used }

    // The startup disk comes first.
    static func all() -> [Disk] {
        let keys: Set<URLResourceKey> = [.volumeNameKey, .volumeIsBrowsableKey, .volumeIsReadOnlyKey]
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: Array(keys), options: [.skipHiddenVolumes]) ?? []
        return urls.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: keys), values.volumeIsBrowsable == true, url.path == "/" || values.volumeIsReadOnly != true else { return nil }
            var info = statfs()
            guard statfs(url.path, &info) == 0, info.f_blocks > 0 else { return nil }
            let block = Int64(info.f_bsize)
            return Disk(path: url.path, name: values.volumeName ?? url.lastPathComponent, total: Int64(info.f_blocks) * block, free: Int64(info.f_bavail) * block)
        }.sorted { ($0.path == "/" ? 0 : 1, $0.name) < ($1.path == "/" ? 0 : 1, $1.name) }
    }
}

// Decides when to scan and when to warn.
enum Schedule {
    enum Interval: String, CaseIterable, Identifiable {
        case off = "Off", daily = "Every Day", weekly = "Every Week", monthly = "Every Month"
        var id: Self { self }
        var days: Double { switch self { case .off: 0; case .daily: 1; case .weekly: 7; case .monthly: 30 } }
    }

    // An hour of slack keeps a daily scan at about the same time.
    static func isDue(_ interval: Interval, last: Date?, now: Date = Date()) -> Bool {
        guard interval != .off else { return false }
        guard let last, last <= now else { return true }
        return now.timeIntervalSince(last) >= interval.days * 86_400 - 3600
    }

    // Warns once for each disk. A little more free space than the limit is needed before it can warn again.
    static func almostFull(_ disks: [Disk], percent: Int, warned: Set<String>) -> (new: [Disk], warned: Set<String>) {
        guard percent > 0 else { return ([], []) }
        let limit = Double(percent) / 100
        let low = disks.filter { $0.freeShare < limit }
        let still = warned.filter { path in disks.first { $0.path == path }.map { $0.freeShare < limit + 0.02 } ?? false }
        return (low.filter { !still.contains($0.path) }, still.union(low.map(\.path)))
    }
}
