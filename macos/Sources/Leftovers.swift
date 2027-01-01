import AppKit
import CoreServices

// Files of an app that isn’t on this Mac anymore.
struct Leftover: Identifiable, Sendable {
    struct Item: Identifiable, Sendable {
        let path: String
        let folder: Bool
        var size: Int64 = 0
        var count = 0
        var modified: Int64 = 0
        var id: String { path }

        // Measures several items at once. Those that don't exist are left out.
        static func measure(_ paths: [String]) -> [String: Item] {
            var result = [String: Item](), folders = [String]()
            for path in Set(paths) {
                var info = stat()
                guard lstat(path, &info) == 0 else { continue }
                if info.st_mode & S_IFMT == S_IFDIR { folders.append(path) }
                else { result[path] = Item(path: path, folder: false, size: Int64(info.st_blocks) * 512, modified: Int64(info.st_mtimespec.tv_sec)) }
            }
            guard !folders.isEmpty else { return result }
            let tree = Scanner(folders).run()
            for path in folders {
                guard let node = tree.find(path) else { continue }
                var newest = node.modified
                node.visit { if $0.isLeaf { newest = max(newest, $0.modified) } }
                result[path] = Item(path: path, folder: true, size: node.physical, count: node.items, modified: newest)
            }
            return result
        }
    }
    // The bundle identifier, such as com.example.Editor.
    let id: String
    let name: String
    // Other apps of the same developer are installed, and one of them may still use these files.
    let shared: Bool
    // Something changed these files in the last weeks, so they may still be in use.
    var recent = false
    var items: [Item]
    var uncertain: Bool { shared || recent }
    var size: Int64 { items.reduce(0) { $0 + $1.size } }
    var modified: Int64 { items.map(\.modified).max() ?? 0 }
}

enum Leftovers {
    static let places = ["Application Support", "Caches", "Preferences", "Containers", "Group Containers", "Saved Application State", "HTTPStorages",
                                 "WebKit", "Logs", "Cookies", "LaunchAgents", "Application Scripts"]
    static let endings = [".plist", ".savedState", ".binarycookies"]
    // Parts of an identifier that don’t name the app.
    private static let generic: Set<String> = ["app", "client", "mac", "macos", "osx", "desktop", "helper", "agent", "main", "application", "electron", "launcher", "updater", "stable", "beta",
                                              "cache", "network", "plugins", "plugin", "shared"]
    // Command line tools and shared parts without an app of their own.
    private static let tools = ["org.swift", "com.crashlytics", "com.plausiblelabs", "org.sparkle-project", "com.google.firebase", "com.segment", "io.sentry"]

    // Lowercase identifiers of every app that macOS knows, also outside the Applications folder.
    static func installed(home: String = NSHomeDirectory()) -> Set<String> {
        var result = Set<String>()
        for path in apps(home: home) { if let id = Bundle(path: path)?.bundleIdentifier { result.insert(id.lowercased()) } }
        // Background programs can run without an app.
        for folder in [home + "/Library/LaunchAgents", "/Library/LaunchAgents", "/Library/LaunchDaemons"] {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [] where name.hasSuffix(".plist") {
                guard let info = NSDictionary(contentsOfFile: folder + "/" + name), let program = info["Program"] as? String ?? (info["ProgramArguments"] as? [String])?.first,
                      Cleanup.exists(program), let label = info["Label"] as? String else { continue }
                result.insert(label.lowercased())
            }
        }
        for app in NSWorkspace.shared.runningApplications { if let id = app.bundleIdentifier { result.insert(id.lowercased()) } }
        if let id = Bundle.main.bundleIdentifier { result.insert(id.lowercased()) }
        return result
    }

    static func apps(home: String = NSHomeDirectory()) -> Set<String> {
        var paths = Set<String>()
        if let query = MDQueryCreate(nil, "kMDItemContentTypeTree == 'com.apple.application'" as CFString, nil, nil), MDQueryExecute(query, CFOptionFlags(kMDQuerySynchronous.rawValue)) {
            for index in 0..<MDQueryGetResultCount(query) {
                let item = unsafeBitCast(MDQueryGetResultAtIndex(query, index), to: MDItem.self)
                if let path = MDItemCopyAttribute(item, kMDItemPath) as? String { paths.insert(path) }
            }
        }
        // Spotlight can be off, so also look in the usual folders.
        for folder in ["/Applications", home + "/Applications", "/System/Applications", "/System/Library/CoreServices"] {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [] {
                let path = folder + "/" + name
                if name.hasSuffix(".app") { paths.insert(path) } else if !name.contains(".") {
                    for inner in (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [] where inner.hasSuffix(".app") { paths.insert(path + "/" + inner) }
                }
            }
        }
        return paths.filter { !$0.contains("/.Trash/") }
    }

    // The bundle identifier in the name of a file or folder, or nil if the name is something else.
    static func identifier(_ name: String) -> String? {
        var text = name
        for ending in endings where text.hasSuffix(ending) { text.removeLast(ending.count) }
        // Shared containers start with the ID of the developer or with "group".
        if let match = text.firstMatch(of: /^[A-Z0-9]{10}\./) { text.removeSubrange(match.range) }
        for prefix in ["group.", "groups."] where text.hasPrefix(prefix) { text.removeFirst(prefix.count) }
        guard text.wholeMatch(of: /[A-Za-z][A-Za-z0-9-]{1,}(\.[A-Za-z0-9_-]+){2,}/) != nil else { return nil }
        let lower = text.lowercased()
        guard !lower.hasPrefix("com.apple."), !tools.contains(where: { lower == $0 || lower.hasPrefix($0 + ".") }) else { return nil }
        return text
    }

    private static func vendor(_ id: String) -> String {
        let parts = id.lowercased().split(separator: ".")
        // These domains belong to many developers.
        let count = parts.count > 2 && ["github", "gitlab"].contains(parts[1]) ? 3 : 2
        return parts.prefix(count).joined(separator: ".")
    }

    static func name(_ id: String) -> String {
        let parts = id.split(separator: ".").map(String.init)
        let part = parts.dropFirst().last { !generic.contains($0.lowercased()) } ?? parts.last!
        return part.prefix(1).uppercased() + part.dropFirst()
    }

    static func find(home: String = NSHomeDirectory(), installed: Set<String>, isKnown: (String) -> Bool = isRegistered, now: Date = Date(), progress: TaskProgress) -> [Leftover] {
        var found = [(id: String, path: String)](), plain = [String]()
        for place in places {
            let folder = home + "/Library/" + place
            for name in (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [] {
                if let id = identifier(name) { found.append((id, folder + "/" + name)) } else if ["Application Support", "Caches", "Logs"].contains(place) { plain.append(folder + "/" + name) }
            }
        }
        let vendors = Set(installed.map(vendor))
        func isInstalled(_ id: String) -> Bool {
            let id = id.lowercased()
            // Extensions and helpers have longer or shorter names than their app.
            return installed.contains(id) || installed.contains { id.hasPrefix($0 + ".") || $0.hasPrefix(id + ".") }
        }
        // Short names come first, so the parts of an app join it.
        var groups = [(id: String, paths: [String])]()
        for (id, path) in found.sorted(by: { ($0.id.count, $0.id.lowercased(), $0.path) < ($1.id.count, $1.id.lowercased(), $1.path) }) {
            if let index = groups.firstIndex(where: { id.lowercased() == $0.id.lowercased() || id.lowercased().hasPrefix($0.id.lowercased() + ".") }) { groups[index].paths.append(path) }
            else if !isInstalled(id), !isKnown(id) { groups.append((id, [path])) }
        }
        var result = [Leftover]()
        for (id, paths) in groups {
            guard !progress.isCancelled else { return [] }
            let shared = vendors.contains(vendor(id))
            var paths = paths
            // A folder such as "Application Support/Editor" belongs to com.example.Editor, but only if nobody else can own it.
            if !shared {
                let title = name(id).lowercased()
                paths += plain.filter { title.count > 3 && ($0 as NSString).lastPathComponent.lowercased() == title }
            }
            let items = Array(Leftover.Item.measure(paths).values)
            guard let newest = items.map(\.modified).max() else { continue }
            let recent = Double(newest) > now.timeIntervalSince1970 - 30 * 86_400
            result.append(Leftover(id: id, name: name(id), shared: shared, recent: recent, items: items.sorted { $0.size > $1.size }))
        }
        return result.sorted { ($0.uncertain ? 0 : 1, $0.size) > ($1.uncertain ? 0 : 1, $1.size) }
    }

    private static func isRegistered(_ id: String) -> Bool {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return false }
        return Cleanup.exists(url.path) && !url.path.contains("/.Trash/")
    }
}
