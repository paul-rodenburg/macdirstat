import Foundation

// Scans that were closed while the app stays open. A recent scan then opens again at once, with what was found in it.
@MainActor
final class KeptScans {
    static let shared = KeptScans()
    // Too much can have changed after this time, so the locations are scanned again.
    static let life: TimeInterval = 6 * 3600
    // The last scan always stays. Older ones only while there are few items, because each item takes memory.
    static let limit = 2_500_000

    struct Scan {
        let paths: [String]
        let tree: FileTree
        // Nil when parts of the scan follow other settings.
        let options: ScanOptions?
        // The settings that the sizes in the tree follow.
        let measure: [Bool]
        let started: Date
        let duration: TimeInterval
        let isCloudFolder: Bool
        let earlier: [History.Entry]
        let duplicates: (groups: [DuplicateGroup], from: Int64)?
        let folders: (groups: [DuplicateGroup], from: Int64)?
        var photos: (groups: [DuplicateGroup], from: Int64)?
        let unused: [Unused.Item]?
        let used: [ObjectIdentifier: Int64]
        let findings: [Node]?
        // Deletions since then.
        var gone: [String] = []
        var stale = Set<String>()
    }

    private(set) var scans: [Scan] = []
    private let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)

    private init() {
        // The newest scan can be a whole disk that took minutes, so it only goes when memory is really full.
        pressure.setEventHandler {
            MainActor.assumeIsolated {
                let kept = KeptScans.shared
                if kept.pressure.data.contains(.critical) { kept.clear() } else { kept.drop(Array(kept.scans.dropFirst())) }
            }
        }
        pressure.activate()
    }

    static func isFresh(_ date: Date, now: Date = Date()) -> Bool { (0..<life).contains(now.timeIntervalSince(date)) }

    func add(_ scan: Scan) {
        forget(scan.paths)
        scans.insert(scan, at: 0)
        var items = 0, count = 0
        for scan in scans {
            items += scan.tree.root.items
            if count > 0, items > Self.limit { break }
            count += 1
        }
        drop(Array(scans[count...]))
        // An app that stays open gives the memory back in time.
        DispatchQueue.main.asyncAfter(deadline: .now() + max(1, Self.life - Date().timeIntervalSince(scan.tree.scanned) + 1)) { self.drop(self.scans.filter { !Self.isFresh($0.tree.scanned) }) }
    }

    // Returns the scan of these locations if it still says enough, and no longer keeps it.
    func take(_ paths: [String], now: Date = Date()) -> Scan? {
        guard let scan = scans.first(where: { $0.paths == paths }) else { return nil }
        guard Self.isFresh(scan.tree.scanned, now: now), scan.options == ScanOptions.current(), paths.allSatisfy(Cleanup.exists) else { forget(paths); return nil }
        scans.removeAll { $0.paths == paths }
        return scan
    }

    func forget(_ paths: [String]) { drop(scans.filter { $0.paths == paths }) }
    func clear() { drop(scans) }

    func deleted(_ paths: [String], changed: Set<String>) {
        for index in scans.indices {
            scans[index].gone += paths
            scans[index].stale.formUnion(changed)
        }
    }

    private func drop(_ old: [Scan]) {
        let ids = Set(old.map { ObjectIdentifier($0.tree) })
        scans.removeAll { ids.contains(ObjectIdentifier($0.tree)) }
        for scan in old { Session.release(scan.tree) }
    }
}
