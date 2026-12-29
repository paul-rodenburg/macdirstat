import Foundation
import Observation

// All New Scan windows share these shortcuts. Saved comparisons live in History.
@MainActor @Observable
final class Recents {
    static let shared = Recents()
    private let defaults: UserDefaults
    private(set) var scans: [[String]] {
        didSet { defaults.set(scans, forKey: "recents") }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        scans = defaults.array(forKey: "recents") as? [[String]] ?? []
    }

    func add(_ paths: [String]) {
        scans = Array(([paths] + scans.filter { $0 != paths }).prefix(8))
    }

    func remove(_ paths: [String]) {
        scans.removeAll { $0 == paths }
    }
}
