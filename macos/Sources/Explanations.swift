import AppKit

// Says what a file or folder is for, and whether deleting it is a good idea.
struct Explanation: Equatable {
    enum Verdict { case safe, careful, keep }
    let text: String
    let verdict: Verdict
    // The folder that this is about, when the item is somewhere inside it.
    var place: String?

    var advice: String {
        switch verdict {
        case .safe: String(localized: "Safe to delete")
        case .careful: String(localized: "Check first")
        case .keep: String(localized: "Don’t delete it")
        }
    }
    var icon: String { verdict == .safe ? "checkmark.circle.fill" : verdict == .careful ? "exclamationmark.triangle.fill" : "hand.raised.fill" }

    // The closest known folder around the item. A path that starts with "~" is in the home folder.
    static func find(_ path: String, home: String = NSHomeDirectory(), appName: (String) -> String? = appName) -> Explanation? {
        var current = path
        while true {
            if var result = exact(current.startsExactly(with: home + "/") ? "~" + current.dropping(home) : current == home ? "~" : current, appName) {
                if current != path { result.place = (current as NSString).lastPathComponent }
                return result
            }
            guard current.count > 1 else { return nil }
            current = (current as NSString).deletingLastPathComponent
        }
    }

    static func appName(_ id: String) -> String? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: id).map { FileManager.default.displayName(atPath: $0.path).replacing(/\.app$/, with: "") }
    }

    private static func exact(_ path: String, _ appName: (String) -> String?) -> Explanation? {
        func make(_ text: String, _ verdict: Verdict) -> Explanation { Explanation(text: text, verdict: verdict) }
        let parent = (path as NSString).deletingLastPathComponent, name = (path as NSString).lastPathComponent
        switch path {
        case "/System", "/usr", "/bin", "/sbin", "/private", "/Library/Apple", "/cores": return make(String(localized: "Part of macOS. Your Mac doesn’t work without it."), .keep)
        case "/private/var/vm": return make(String(localized: "Memory that macOS moved to the disk. It gets smaller when you restart."), .keep)
        case "/private/var/folders": return make(String(localized: "Temporary files of macOS and apps. macOS cleans this up itself, for example when you restart."), .keep)
        case "/Library": return make(String(localized: "Settings and parts of apps that all users of this Mac share."), .keep)
        case "/Library/Caches", "~/Library/Caches": return make(String(localized: "Temporary files that apps create again when they need them."), .safe)
        case "/Library/Application Support", "~/Library/Application Support": return make(String(localized: "Data that apps need to work, sometimes including your own work."), .careful)
        case "/opt/homebrew", "/usr/local": return make(String(localized: "Programs for Terminal, often installed with Homebrew. Remove them with the tool that installed them."), .careful)
        case "/Applications", "~/Applications": return make(String(localized: "Use Uninstall Apps to remove an app with all its files."), .careful)
        case "~/Library": return make(String(localized: "Settings and data of your apps. Only delete parts that you know."), .keep)
        case "~/Library/Preferences": return make(String(localized: "The settings of your apps."), .keep)
        case "~/Library/Keychains": return make(String(localized: "Your saved passwords and keys."), .keep)
        case "~/Library/Mail": return make(String(localized: "Your messages and attachments in Mail. Delete them in Mail instead."), .keep)
        case "~/Library/Messages": return make(String(localized: "Your conversations and their attachments. Delete them in Messages instead."), .keep)
        case "~/Library/Mobile Documents": return make(String(localized: "Your files in iCloud Drive. Deleting them here deletes them on all your devices."), .careful)
        case "~/Library/CloudStorage": return make(String(localized: "Your files in a cloud service. Deleting them here also deletes them online."), .careful)
        case "~/Library/Logs", "/Library/Logs", "/private/var/log": return make(String(localized: "Reports for solving problems. Apps don’t need them to work."), .safe)
        case "~/Library/Application Support/MobileSync": return make(String(localized: "Backups of your iPhone or iPad. Remove old ones in Finder, under Manage Backups."), .careful)
        case "~/Library/Developer/Xcode/DerivedData", "~/Library/Developer/CoreSimulator/Caches": return make(String(localized: "Created again when you build"), .safe)
        case "~/Library/Developer/Xcode/Archives": return make(String(localized: "Needed to read crash reports of versions that you released"), .careful)
        case "~/Library/Developer/CoreSimulator", "/Library/Developer/CoreSimulator": return make(String(localized: "Simulated iPhones and other devices. Remove them with Developer Cleanup."), .careful)
        case "~/.Trash": return make(String(localized: "What you moved to the Trash. The space becomes available when you empty it."), .safe)
        case "~/Downloads": return make(String(localized: "Files that you downloaded. Old Downloads finds what you no longer need."), .careful)
        default: break
        }
        if ["~/.npm", "~/.gradle", "~/.cargo", "~/.m2", "~/.cache", "~/.nuget", "~/.bun"].contains(path) || name == "node_modules" || name == "Pods" {
            return make(String(localized: "Downloaded again when needed"), .safe)
        }
        if name == ".git" { return make(String(localized: "The history of a project. Without it, earlier versions are gone."), .keep) }
        if name == ".DocumentRevisions-V100" || name == ".Spotlight-V100" || name == ".fseventsd" { return make(String(localized: "Part of macOS. Your Mac doesn’t work without it."), .keep) }
        switch Node.fileExtension(name) {
        case "photoslibrary": return make(String(localized: "A photo library with all its pictures and videos. Delete photos in Photos instead."), .careful)
        case "app": return make(String(localized: "Use Uninstall Apps to remove an app with all its files."), .careful)
        case "dmg", "pkg", "xip", "iso": return make(String(localized: "An installer or disk image. You can delete it after installing the app."), .safe)
        default: break
        }
        // The data of one app has the identifier of that app as its name.
        let kinds: [(String, Verdict)] = [("Caches", .safe), ("Containers", .careful), ("Group Containers", .careful), ("Application Support", .careful), ("Preferences", .keep), ("HTTPStorages", .safe), ("WebKit", .safe), ("Saved Application State", .safe)]
        if let (_, verdict) = kinds.first(where: { parent == "~/Library/" + $0.0 }) {
            var id = name
            for ending in Leftovers.endings where id.hasSuffix(ending) { id.removeLast(ending.count) }
            if let app = appName(id) ?? appName(Leftovers.identifier(name) ?? id) {
                return make(verdict == .safe ? String(localized: "Temporary files that apps create again when they need them.") : String(localized: "Settings and data of \(app)."), verdict)
            }
        }
        return nil
    }
}
