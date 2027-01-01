import AppKit
import CoreServices
import Security

// Something that a clean up tool suggests to delete.
struct CleanupItem: Identifiable, Sendable {
    enum Action: Equatable, Sendable {
        case trash, emptyTrash
        // A program that has to delete this itself, because it keeps a list of what it has.
        case command([String])
    }

    let id: String
    let title: String
    var detail = ""
    var note = ""
    // The path whose icon stands for the item.
    var icon: String?
    var action = Action.trash
    // The first section has what is safe to delete.
    var section = 0
    var files: [Leftover.Item] = []
    // For items without files of their own.
    var bytes: Int64 = 0
    var used: Int64 = 0
    // Only in the list because of its age, not because of what it is.
    var isOld = false
    // When it came into its folder, and whether the list shows that instead of the last use.
    var added: Int64 = 0
    var byAdded = false
    var date: Int64 { byAdded ? added : used }
    var size: Int64 { files.reduce(bytes) { $0 + $1.size } }

    init(id: String, title: String, detail: String = "", note: String = "", icon: String? = nil, action: Action = .trash, section: Int = 0, files: [Leftover.Item] = [], bytes: Int64 = 0, used: Int64 = 0) {
        (self.id, self.title, self.detail, self.note, self.icon) = (id, title, detail, note, icon)
        (self.action, self.section, self.files, self.bytes, self.used) = (action, section, files, bytes, used)
    }

    init(_ app: Leftover) {
        self.init(id: app.id, title: app.name, detail: app.id, note: !app.uncertain ? "" : app.shared ? String(localized: "The developer has other apps on this Mac.") : String(localized: "Changed in the last 30 days."),
                  section: app.uncertain ? 1 : 0, files: app.items, used: app.modified)
    }

    static func short(_ path: String, _ home: String) -> String { path.startsExactly(with: home + "/") ? "~" + path.dropping(home) : path }
}

// Runs a program without a window and returns what it prints, or nil if it fails.
func output(of arguments: [String], limit: TimeInterval = 20) -> String? {
    let process = Process(), pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: arguments[0])
    process.arguments = Array(arguments.dropFirst())
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    guard (try? process.run()) != nil else { return nil }
    let timer = DispatchWorkItem { process.terminate() }
    DispatchQueue.global().asyncAfter(deadline: .now() + limit, execute: timer)
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    timer.cancel()
    return process.terminationStatus == 0 ? String(decoding: data, as: UTF8.self) : nil
}

// MARK: Apps

enum AppFiles {
    struct App {
        let path: String
        let id: String
        let name: String
    }

    // Apps that can be deleted. Those of macOS itself can't.
    static func apps(folders: [String] = ["/Applications", NSHomeDirectory() + "/Applications"]) -> [App] {
        var paths = [String]()
        for folder in folders {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [] {
                let path = folder + "/" + name
                if name.hasSuffix(".app") { paths.append(path) } else if !name.contains(".") {
                    for inner in (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [] where inner.hasSuffix(".app") { paths.append(path + "/" + inner) }
                }
            }
        }
        return paths.compactMap { path in
            var info = stat()
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_flags & UInt32(SF_RESTRICTED) == 0, let bundle = Bundle(path: path), let id = bundle.bundleIdentifier,
                  id != Bundle.main.bundleIdentifier, !id.hasPrefix("com.paul-rodenburg.macdirstat") else { return nil }
            return App(path: path, id: id, name: ((path as NSString).lastPathComponent as NSString).deletingPathExtension)
        }
    }

    // The files of each app in the Library folder. Every file belongs to one app at most.
    static func related(_ apps: [App], home: String = NSHomeDirectory(), installed: Set<String>, groups: (App) -> [String] = groups) -> [String: [String]] {
        var result = [String: [String]](), ids = [String: [App]](), names = [String: [App]](), containers = [String: Set<String>]()
        for app in apps {
            ids[app.id.lowercased(), default: []].append(app)
            names[app.name.lowercased(), default: []].append(app)
            for group in groups(app) { containers[group, default: []].insert(app.path) }
        }
        // Two copies of one app share their files.
        let unique = ids.compactMapValues { $0.count == 1 ? $0[0] : nil }, everyone = installed.union(ids.keys)
        for place in Leftovers.places {
            let folder = home + "/Library/" + place
            for name in (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [] {
                var bare = name
                for ending in Leftovers.endings where bare.hasSuffix(ending) { bare.removeLast(ending.count) }
                if place == "Group Containers" {
                    if let owners = containers[name], owners.count == 1 { result[owners.first!, default: []].append(folder + "/" + name); continue }
                    if containers[name] != nil { continue }
                }
                let id = (Leftovers.identifier(name) ?? bare).lowercased()
                // The longest name wins, so the files of Chrome Canary don't belong to Chrome.
                if let owner = everyone.filter({ id == $0 || id.hasPrefix($0 + ".") }).max(by: { $0.count < $1.count }) {
                    if let app = unique[owner] { result[app.path, default: []].append(folder + "/" + name) }
                } else if ["Application Support", "Caches", "Logs"].contains(place), name.count > 3, let found = names[name.lowercased()], found.count == 1 {
                    result[found[0].path, default: []].append(folder + "/" + name)
                }
            }
        }
        return result
    }

    // The shared folders that an app may use, from its signature.
    static func groups(_ app: App) -> [String] {
        var code: SecStaticCode?, info: CFDictionary?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: app.path) as CFURL, [], &code) == errSecSuccess, let code,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSRequirementInformation), &info) == errSecSuccess else { return [] }
        let entitlements = (info as? [CFString: Any])?[kSecCodeInfoEntitlementsDict] as? [String: Any]
        return entitlements?["com.apple.security.application-groups"] as? [String] ?? []
    }

    static func find(progress: TaskProgress) -> [CleanupItem] {
        let apps = apps(), related = related(apps, installed: Leftovers.installed())
        guard !progress.isCancelled else { return [] }
        let sizes = Leftover.Item.measure(apps.flatMap { [$0.path] + (related[$0.path] ?? []) })
        return apps.compactMap { app in
            guard let own = sizes[app.path] else { return nil }
            let used = MDItemCreate(nil, app.path as CFString).flatMap { MDItemCopyAttribute($0, kMDItemLastUsedDate) as? Date }
            return CleanupItem(id: app.path, title: app.name, detail: app.id, icon: app.path, files: [own] + (related[app.path] ?? []).compactMap { sizes[$0] }.sorted { $0.size > $1.size },
                               used: used.map { Int64($0.timeIntervalSince1970) } ?? 0)
        }.sorted { $0.size > $1.size }
    }
}

// MARK: Developer files

enum DeveloperFiles {
    static let minimum: Int64 = 10_000_000

    // Folders in the home folder. Section 0 comes back by itself.
    private static var known: [(path: String, title: String, note: String, section: Int)] {
        let built = String(localized: "Created again when you build"), loaded = String(localized: "Downloaded again when needed")
        return [
            ("Library/Developer/Xcode/DerivedData", "Xcode DerivedData", built, 0), ("Library/Developer/CoreSimulator/Caches", "Simulator Caches", built, 0),
            ("Library/Developer/Xcode/iOS DeviceSupport", "Xcode iOS DeviceSupport", String(localized: "Copied again when you connect a device"), 0),
            ("Library/Developer/Xcode/watchOS DeviceSupport", "Xcode watchOS DeviceSupport", String(localized: "Copied again when you connect a device"), 0),
            ("Library/Developer/Xcode/Archives", "Xcode Archives", String(localized: "Needed to read crash reports of versions that you released"), 1),
            ("Library/Caches/org.swift.swiftpm", "Swift Package Manager", loaded, 0), ("Library/Caches/CocoaPods", "CocoaPods", loaded, 0), ("Library/Caches/org.carthage.CarthageKit", "Carthage", loaded, 0),
            ("Library/Caches/Homebrew", "Homebrew", loaded, 0), (".npm/_cacache", "npm", loaded, 0), ("Library/Caches/Yarn", "Yarn", loaded, 0), ("Library/pnpm/store", "pnpm", loaded, 0),
            (".bun/install/cache", "Bun", loaded, 0), ("Library/Caches/ms-playwright", "Playwright", loaded, 0), ("Library/Caches/pip", "pip", loaded, 0), (".cache/uv", "uv", loaded, 0),
            ("Library/Caches/pypoetry", "Poetry", loaded, 0), (".gradle/caches", "Gradle", loaded, 0), (".m2/repository", "Maven", String(localized: "Downloaded again when needed, except packages that you made yourself"), 1),
            (".cargo/registry", "Cargo", loaded, 0), ("Library/Caches/go-build", "Go Build", built, 0), ("go/pkg/mod", "Go Modules", loaded, 0), (".nuget/packages", "NuGet", loaded, 0),
            (".composer/cache", "Composer", loaded, 0), ("Library/Caches/JetBrains", "JetBrains", String(localized: "Created again when you open a project"), 0),
            (".cache/huggingface", "Hugging Face", loaded, 1), (".ollama/models", "Ollama", loaded, 1), (".android/avd", "Android Emulators", String(localized: "Its apps and data are lost"), 1)
        ]
    }

    // Folders in projects, with the file beside them that shows how to make them again.
    private static let folders: [String: [String]] = [
        "node_modules": ["package.json"], ".next": ["package.json"], ".nuxt": ["package.json"], ".turbo": ["package.json"], ".parcel-cache": ["package.json"],
        ".build": ["Package.swift"], "Pods": ["Podfile"], "target": ["Cargo.toml", "pom.xml"], "build": ["build.gradle", "build.gradle.kts", "pubspec.yaml"],
        ".gradle": ["build.gradle", "build.gradle.kts", "settings.gradle", "settings.gradle.kts"], ".dart_tool": ["pubspec.yaml"]
    ]

    static func projects(in root: Node, home: String) -> [CleanupItem] {
        var result = [CleanupItem]()
        func item(_ node: Node, _ project: Node, _ note: String, _ section: Int) {
            guard node.physical >= minimum else { return }
            var newest = node.modified
            node.visit { if $0.isLeaf { newest = max(newest, $0.modified) } }
            let path = node.path
            result.append(CleanupItem(id: path, title: project.displayName + " – " + node.name, detail: CleanupItem.short(path, home), note: note, icon: path, section: section,
                                      files: [.init(path: path, folder: true, size: node.physical, count: node.items, modified: newest)], used: newest))
        }
        func visit(_ node: Node) {
            guard node.physical >= minimum else { return }
            let names = Set(node.children.lazy.filter(\.isLeaf).map(\.name))
            for child in node.children where !child.isLeaf {
                if let files = folders[child.name], files.contains(where: names.contains) {
                    item(child, node, child.name == "node_modules" || child.name == "Pods" ? String(localized: "Downloaded again when needed") : String(localized: "Created again when you build"), 0)
                } else if child.children.contains(where: { $0.isLeaf && $0.name == "pyvenv.cfg" }) {
                    item(child, node, String(localized: "Python packages that you may have to install again"), 1)
                } else if ![".git", "Library", ".Trash"].contains(child.name) { visit(child) }
            }
        }
        visit(root)
        return result
    }

    // Old simulators that belong to a removed version of iOS can't start anymore.
    static func simulators(_ json: Data) -> [CleanupItem] {
        guard let root = try? JSONSerialization.jsonObject(with: json) as? [String: Any], let runtimes = root["devices"] as? [String: [[String: Any]]] else { return [] }
        return runtimes.flatMap { runtime, devices in
            devices.compactMap { device -> CleanupItem? in
                guard let id = device["udid"] as? String, UUID(uuidString: id) != nil, let name = device["name"] as? String else { return nil }
                let available = device["isAvailable"] as? Bool ?? true, size = (device["dataPathSize"] as? NSNumber)?.int64Value ?? 0
                guard device["state"] as? String != "Booted", !available || size >= 50_000_000 else { return nil }
                let system = (runtime.split(separator: ".").last.map(String.init) ?? runtime).replacing(/-(\d+)-(\d+).*/) { " \($0.output.1).\($0.output.2)" }
                return CleanupItem(id: "simulator " + id, title: name, detail: system, note: available ? String(localized: "Its apps and data are lost") : String(localized: "Can’t start, because its system is no longer installed"),
                                   action: .command(["/usr/bin/xcrun", "simctl", "delete", id]), section: available ? 1 : 0, bytes: size)
            }
        }
    }

    static func bytes(_ text: String) -> Int64 {
        guard let match = text.firstMatch(of: /([0-9.]+)\s*([kKMGT]?)B/), let value = Double(match.output.1) else { return 0 }
        let factor: Double = switch match.output.2.uppercased() { case "K": 1e3; case "M": 1e6; case "G": 1e9; case "T": 1e12; default: 1 }
        return Int64(min(value * factor, 1e15))
    }

    static func docker(_ text: String, program: String) -> [CleanupItem] {
        text.split(separator: "\n").compactMap { line in
            guard let row = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], let type = row["Type"] as? String else { return nil }
            let size = bytes(row["Reclaimable"] as? String ?? "")
            guard size > 0 else { return nil }
            switch type {
            case "Images": return CleanupItem(id: "docker images", title: String(localized: "Unused Docker Images"), detail: "Docker", note: String(localized: "Downloaded again when needed, except images that you made yourself"),
                                              action: .command([program, "image", "prune", "--all", "--force"]), section: 1, bytes: size)
            case "Build Cache": return CleanupItem(id: "docker cache", title: String(localized: "Docker Build Cache"), detail: "Docker", note: String(localized: "Created again when you build"), action: .command([program, "builder", "prune", "--all", "--force"]), bytes: size)
            default: return nil
            }
        }
    }

    // Only looks where it doesn't make macOS offer to install developer tools.
    static func find(home: String = NSHomeDirectory(), tree: FileTree? = nil, tools: Bool = true, progress: TaskProgress) -> [CleanupItem] {
        let known = known, sizes = Leftover.Item.measure(known.map { home + "/" + $0.path })
        var result = known.compactMap { place -> CleanupItem? in
            let path = home + "/" + place.path
            guard let file = sizes[path], file.size >= minimum else { return nil }
            return CleanupItem(id: path, title: place.title, detail: CleanupItem.short(path, home), note: place.note, icon: path, section: place.section, files: [file], used: file.modified)
        }
        guard !progress.isCancelled else { return [] }
        if tools {
            if Cleanup.exists(home + "/Library/Developer/CoreSimulator/Devices"), let text = output(of: ["/usr/bin/xcrun", "simctl", "list", "devices", "--json"]) { result += simulators(Data(text.utf8)) }
            if let program = ["/usr/local/bin/docker", "/opt/homebrew/bin/docker", home + "/.docker/bin/docker", "/Applications/Docker.app/Contents/Resources/bin/docker"].first(where: FileManager.default.isExecutableFile),
               let text = output(of: [program, "system", "df", "--format", "{{json .}}"], limit: 8) { result += docker(text, program: program) }
        }
        guard !progress.isCancelled else { return [] }
        let tree = tree ?? Scanner([home], options: ScanOptions(excluded: [pattern(home + "/Library"), pattern(home + "/.Trash")])).run()
        if let root = tree.find(home) { withLargeStack { result += projects(in: root, home: home) } }
        let places = known.map { home + "/" + $0.path }
        return result.filter { item in places.contains(item.id) || !places.contains { item.id.startsExactly(with: $0 + "/") } }.sorted { $0.size > $1.size }
    }

    private static func pattern(_ path: String) -> String { path.replacing(/[\\*?\[\]]/) { "\\" + $0.output } }
}

// MARK: Installers and downloads

enum Installers {
    static let images: Set<String> = ["dmg", "pkg", "mpkg", "iso", "xip"]
    static let archives: Set<String> = ["zip", "tar", "gz", "tgz", "bz2", "tbz", "xz", "txz", "7z", "rar"]

    private static func plain(_ text: String) -> String { text.lowercased().filter { $0.isLetter || $0.isNumber } }

    // "Example-2.1-arm64.dmg" is the installer of Example.
    static func isInstalled(_ name: String, _ apps: Set<String>) -> Bool {
        let text = plain((name as NSString).deletingPathExtension)
        return apps.contains { $0.count > 2 && text.hasPrefix($0) }
    }

    // Everything at the start of the archive is also beside it, or in a folder with its name.
    static func isUnpacked(_ path: String) -> Bool {
        let folder = (path as NSString).deletingLastPathComponent
        var stem = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        if stem.hasSuffix(".tar") { stem.removeLast(4) }
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/bsdtar")
        process.arguments = ["-tf", path]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        let timer = DispatchWorkItem { process.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: timer)
        var data = Data()
        while data.count < 16_384, let part = try? pipe.fileHandleForReading.read(upToCount: 4096), !part.isEmpty { data += part }
        // Closing the pipe ends the program, however large the archive is.
        try? pipe.fileHandleForReading.close()
        process.terminate()
        process.waitUntilExit()
        timer.cancel()
        // The last line can be incomplete.
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n").prefix(data.count < 16_384 ? .max : 100)
        let names = Set(lines.compactMap { line in line.split(separator: "/").first { $0 != "." }.map(String.init) }).subtracting(["__MACOSX", ".."])
        guard !names.isEmpty else { return false }
        return names.allSatisfy { Cleanup.exists(folder + "/" + $0) } || names.allSatisfy { Cleanup.exists(folder + "/" + stem + "/" + $0) }
    }

    static func added(_ path: String) -> Int64 {
        let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.addedToDirectoryDateKey, .creationDateKey])
        return (values?.addedToDirectoryDate ?? values?.creationDate).map { Int64($0.timeIntervalSince1970) } ?? .max
    }

    // Also finds what was added long ago with byAdded, even when it was used since.
    static func find(home: String = NSHomeDirectory(), months: Int, byAdded: Bool = false, apps: Set<String>? = nil, now: Date = Date(), progress: TaskProgress) -> [CleanupItem] {
        _ = Unused.keepDates
        let apps = Set((apps ?? Set(Leftovers.apps(home: home).map { (($0 as NSString).lastPathComponent as NSString).deletingPathExtension })).map(plain))
        let limit = Int64((Calendar.current.date(byAdding: .month, value: -months, to: now) ?? now).timeIntervalSince1970)
        var paths = [(path: String, top: Bool)]()
        for folder in [home + "/Downloads", home + "/Desktop"] {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [] where !name.hasPrefix(".") {
                let path = folder + "/" + name
                paths.append((path, folder.hasSuffix("/Downloads")))
                var isFolder: ObjCBool = false
                guard FileManager.default.fileExists(atPath: path, isDirectory: &isFolder), isFolder.boolValue, !name.contains(".") else { continue }
                for inner in (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [] where (images.union(archives)).contains(Node.fileExtension(inner)) { paths.append((path + "/" + inner, false)) }
            }
        }
        let sizes = Leftover.Item.measure(paths.map(\.path))
        return paths.compactMap { path, top -> CleanupItem? in
            guard !progress.isCancelled, let file = sizes[path], file.size >= 1_000_000 else { return nil }
            let name = (path as NSString).lastPathComponent, suffix = Node.fileExtension(name), added = added(path), used = max(file.modified, Unused.lastUsed(path), added == .max ? 0 : added)
            let note: String, section: Int
            var old = false
            if images.contains(suffix), !file.folder {
                (note, section) = isInstalled(name, apps) ? (String(localized: "The app is installed"), 0) : (String(localized: "Installer or disk image"), 1)
            } else if archives.contains(suffix), !file.folder, isUnpacked(path) { (note, section) = (String(localized: "Already unpacked beside it"), 0) }
            else if top, used < limit || byAdded && added < limit { (note, section, old) = (String(localized: "Not used for a long time"), 1, true) } else { return nil }
            var item = CleanupItem(id: path, title: name, detail: CleanupItem.short((path as NSString).deletingLastPathComponent, home), note: note, icon: path, section: section, files: [file], used: used)
            (item.isOld, item.added) = (old, added)
            return item
        }.sorted { $0.size > $1.size }
    }
}

// MARK: Goal

// Finds enough to free a chosen amount of space, starting with what nobody will miss.
enum Goal {
    // Amounts to choose from, in GB. Files never add up to an exact amount, so rough steps are enough.
    static let steps = [5, 10, 20, 30, 40, 50, 60, 70, 80, 90, 100, 120, 140, 160, 180, 200]
    // The steps with a number below the slider. They are equally far apart.
    static let marks = [5, 50, 100, 200]
    static func nearest(_ goal: Int) -> Int { steps.min { abs($0 - goal) < abs($1 - goal) }! }
    static func bytes(_ step: Int) -> Int64 { Int64(step) * 1_000_000_000 }

    static func find(home: String = NSHomeDirectory(), progress: TaskProgress) -> [CleanupItem] {
        let defaults = UserDefaults.standard, installed = Leftovers.installed(home: home)
        var result = [CleanupItem]()
        func add(_ items: [CleanupItem], _ section: (CleanupItem) -> Int?) {
            for item in items {
                guard item.size >= DeveloperFiles.minimum, let section = section(item) else { continue }
                // Tools can find the same files, or a file inside a folder that is already in the list.
                let paths = item.files.map(\.path)
                guard !result.contains(where: { known in known.files.contains { file in paths.contains { $0 == file.path || $0.startsExactly(with: file.path + "/") || file.path.startsExactly(with: $0 + "/") } } }) else { continue }
                var item = item
                item.section = section
                result.append(item)
            }
        }
        let trash = home + "/.Trash", bin = (try? FileManager.default.contentsOfDirectory(atPath: trash)).map { $0.filter { $0 != ".DS_Store" } } ?? []
        if !bin.isEmpty, let file = Leftover.Item.measure([trash])[trash] {
            add([CleanupItem(id: trash, title: String(localized: "Trash"), note: String(localized: "What you deleted earlier. You can’t undo this."), action: .emptyTrash, bytes: file.size)]) { _ in 0 }
        }
        let tree = Scanner([home], options: ScanOptions(sealed: Set(ProtectedFolders.list()))).run()
        guard !progress.isCancelled else { return [] }
        add(DeveloperFiles.find(home: home, tree: tree, progress: progress)) { $0.section == 0 ? 0 : 3 }
        add(Installers.find(home: home, months: max(3, defaults.integer(forKey: "downloadMonths")), progress: progress)) { $0.section == 0 ? 0 : 2 }
        add(Leftovers.find(home: home, installed: installed, progress: progress).map(CleanupItem.init)) { $0.section == 0 ? 0 : 3 }
        guard !progress.isCancelled else { return [] }
        let running = Set(NSWorkspace.shared.runningApplications.compactMap { $0.bundleIdentifier?.lowercased() })
        let caches = tree.find(home + "/Library/Caches")?.children.filter { !$0.isLeaf && !$0.name.hasPrefix("com.apple.") && !running.contains($0.name.lowercased()) } ?? []
        add(caches.map { node in
            CleanupItem(id: node.path, title: Leftovers.identifier(node.name).map(Leftovers.name) ?? node.name, detail: CleanupItem.short(node.path, home), note: String(localized: "Temporary files that apps create again when they need them."), icon: node.path,
                        files: [.init(path: node.path, folder: true, size: node.physical, count: node.items, modified: node.modified)], used: node.modified)
        }.sorted { $0.size > $1.size }) { _ in 1 }
        let before = Calendar.current.date(byAdding: .month, value: -max(3, defaults.integer(forKey: "unusedMonths")), to: Date())!
        var unused = [CleanupItem]()
        withLargeStack {
            unused = Unused.find(in: tree.root, minimum: Int64(max(10, defaults.integer(forKey: "unusedMinimum"))) * 1_000_000, before: before, home: home, progress: progress).map { item in
                CleanupItem(id: item.node.path, title: item.node.name, detail: CleanupItem.short(item.node.parent?.path ?? "", home), note: String(localized: "Not used for a long time"), icon: item.node.path,
                            files: [.init(path: item.node.path, folder: !item.node.isLeaf, size: item.node.physical, count: item.node.items, modified: item.node.modified)], used: item.used)
            }
        }
        add(unused) { _ in 2 }
        return progress.isCancelled ? [] : result.filter { item in item.action == .emptyTrash || !item.files.contains { Cleanup.isProtected(path: $0.path) } }
    }

    // The safest items that reach the goal together. What needs a check first is never chosen here.
    static func choose(_ items: [CleanupItem], goal: Int64) -> Set<String> {
        var chosen = [CleanupItem](), sum: Int64 = 0
        for item in items.filter({ $0.section < 3 }).sorted(by: { ($0.section, $1.size) < ($1.section, $0.size) }) where sum < goal {
            chosen.append(item)
            sum += item.size
        }
        // A large item at the end can make smaller ones before it unnecessary.
        for item in chosen.reversed() where sum - item.size >= goal {
            chosen.removeAll { $0.id == item.id }
            sum -= item.size
        }
        return Set(chosen.map(\.id))
    }
}
