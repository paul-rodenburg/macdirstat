import AppKit
import Observation

// The colored tags of Finder, which macOS stores with each file.
enum FinderTags {
    struct Tag: Hashable {
        let name: String
        // The number of the color, as Finder stores it. Tags without a color have 0.
        let color: Int
    }

    private static let key = "com.apple.metadata:_kMDItemUserTags"

    static func read(_ path: String) -> [Tag] {
        let size = getxattr(path, key, nil, 0, 0, XATTR_NOFOLLOW)
        guard size > 0, size < 1 << 20 else { return [] }
        var data = Data(count: size)
        let count = data.withUnsafeMutableBytes { getxattr(path, key, $0.baseAddress, size, 0, XATTR_NOFOLLOW) }
        guard count > 0, let list = try? PropertyListSerialization.propertyList(from: data.prefix(count), format: nil) as? [String] else { return [] }
        return list.compactMap(parse)
    }

    // "Red\n6": the name and the number of its color.
    static func parse(_ text: String) -> Tag? {
        let parts = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard let name = parts.first, !name.isEmpty else { return nil }
        return Tag(name: String(name), color: parts.count > 1 ? Int(parts[1]).flatMap { (0...7).contains($0) ? $0 : nil } ?? 0 : 0)
    }

    // macOS adds the color that belongs to each name.
    static func write(_ names: [String], _ path: String) throws { try (URL(fileURLWithPath: path) as NSURL).setResourceValue(names, forKey: .tagNamesKey) }

    static func change(_ name: String, _ isOn: Bool, _ path: String) throws {
        var names = read(path).map(\.name)
        guard names.contains(name) != isOn else { return }
        if isOn { names.append(name) } else { names.removeAll { $0 == name } }
        try write(names, path)
    }

    // The tags in the sidebar and the menus of Finder, with the names that this person gave them.
    static let favorites: [Tag] = {
        let chosen = (CFPreferencesCopyAppValue("FavoriteTagNames" as CFString, "com.apple.finder" as CFString) as? [String] ?? []).filter { !$0.isEmpty }
        let labels = NSWorkspace.shared.fileLabels
        // Red, orange, yellow, green, blue, purple and gray, like Finder.
        let usual = [6, 7, 5, 2, 4, 3, 1].compactMap { labels.indices.contains($0) ? Tag(name: labels[$0], color: $0) : nil }
        guard !chosen.isEmpty else { return usual }
        // Only macOS knows which color a name has, and it tells that for a file with those tags.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("MacDirStat " + UUID().uuidString).path
        guard FileManager.default.createFile(atPath: file, contents: nil) else { return usual }
        defer { try? FileManager.default.removeItem(atPath: file) }
        try? write(chosen, file)
        let found = read(file)
        return found.isEmpty ? usual : found
    }()

    static func color(_ number: Int) -> NSColor? {
        [nil, .systemGray, .systemGreen, .systemPurple, .systemBlue, .systemYellow, .systemRed, .systemOrange][number]
    }

    @MainActor private static var dots = [Int: NSImage]()
    @MainActor static func image(_ tag: Tag) -> NSImage {
        if let image = dots[tag.color] { return image }
        let image = NSImage(size: NSSize(width: 12, height: 12), flipped: false) { frame in
            let circle = NSBezierPath(ovalIn: frame.insetBy(dx: 1.5, dy: 1.5))
            if let color = color(tag.color) { color.setFill(); circle.fill() } else { NSColor.secondaryLabelColor.setStroke(); circle.lineWidth = 1; circle.stroke() }
            return true
        }
        dots[tag.color] = image
        return image
    }
}

// The tags of the rows that are visible. Reading them waits for the disk, so that happens in the background.
@MainActor @Observable
final class TagCache {
    static let shared = TagCache()
    // Lists draw their tags again when this changes.
    private(set) var revision = 0
    @ObservationIgnored private var known = [String: [FinderTags.Tag]]()
    @ObservationIgnored private var waiting = [String: [@MainActor ([FinderTags.Tag]) -> Void]]()
    @ObservationIgnored private let queue = DispatchQueue(label: "MacDirStat tags", qos: .userInitiated)
    @ObservationIgnored private var observer: NSObjectProtocol?

    private init() {
        // Finder can have changed them in the meantime.
        observer = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { TagCache.shared.clear() }
        }
    }

    func clear() {
        known = [:]
        revision += 1
    }

    func tags(_ path: String, then show: @escaping @MainActor ([FinderTags.Tag]) -> Void) -> [FinderTags.Tag]? {
        if let tags = known[path] { return tags }
        waiting[path, default: []].append(show)
        guard waiting[path]!.count == 1 else { return nil }
        let revision = revision
        queue.async {
            let tags = FinderTags.read(path)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if self.known.count > 5000 { self.known = [:] }
                    if self.revision == revision { self.known[path] = tags }
                    for show in self.waiting.removeValue(forKey: path) ?? [] { show(tags) }
                }
            }
        }
        return nil
    }
}

// The dots behind a name, over each other like in Finder.
final class TagDots: NSView {
    var tags = [FinderTags.Tag]() {
        didSet {
            guard tags != oldValue else { return }
            invalidateIntrinsicContentSize()
            needsDisplay = true
            toolTip = tags.isEmpty ? nil : tags.map(\.name).joined(separator: ", ")
            setAccessibilityElement(!tags.isEmpty)
            setAccessibilityRole(.image)
            setAccessibilityLabel(toolTip)
        }
    }
    private var shown: ArraySlice<FinderTags.Tag> { tags.suffix(3) }
    override var intrinsicContentSize: NSSize { NSSize(width: shown.isEmpty ? 0 : 12 + CGFloat(shown.count - 1) * 5, height: 12) }

    override func draw(_ dirty: NSRect) {
        for (index, tag) in shown.enumerated() { FinderTags.image(tag).draw(in: NSRect(x: CGFloat(index) * 5, y: 0, width: 12, height: 12)) }
    }
}
