import AppKit
import ImageIO

// Checks protected folders, undo, quick rescans, the clean up tools, duplicate folders, categories and servers with temporary files.
extension EngineChecks {
    // Turns a tree into text, to compare two scans of the same folder. A file keeps its mark of a hard link when the other link is gone, which doesn't matter for its size.
    static func text(_ tree: FileTree) -> [String] {
        var result = [String]()
        func add(_ node: Node, _ path: String) {
            result.append("\(path) \(node.kind) \(node.physical) \(node.logical) \(node.files) \(node.folders) \(node.flags.subtracting([.removed, .hardlink]).rawValue) \(node.isLeaf ? tree.extensions[Int(node.type)] : "") \(node.modified)")
            for child in tree.contents(node) { add(child, path + "/" + child.name) }
        }
        add(tree.root, "")
        result.sort()
        result += tree.types.map { "type \($0.name) \($0.files) \($0.physical) \($0.logical)" }.sorted()
        result += tree.categories.map { "category \($0.id) \($0.files) \($0.physical)" }.sorted()
        return result
    }

    static func difference(_ a: FileTree, _ b: FileTree) -> String {
        let x = Set(text(a)), y = Set(text(b))
        return (x.subtracting(y).sorted().prefix(6).map { "− " + $0 } + y.subtracting(x).sorted().prefix(6).map { "+ " + $0 }).joined(separator: "\n")
    }

    static func features(_ work: String) throws {
        try protection(work)
        try undo(work)
        try rescans(work)
        try categories(work)
        try duplicateFolders(work)
        try apps(work)
        try developer(work)
        try installers(work)
        explanations()
        try searches()
        try stopping(work)
        try finderTags(work)
        try similarPhotos(work)
        try servers(work)
    }

    static func bytes(_ path: String) -> Int { (try? Data(contentsOf: URL(fileURLWithPath: path)))?.count ?? -1 }

    static func protection(_ work: String) throws {
        let base = work + "/protect"
        try write(base + "/safe/deep/a.jpg", 50_000)
        try write(base + "/safe/b.txt", 20_000)
        try write(base + "/other/c.txt", 30_000)
        try write(base + "/safer/d.txt", 30_000)
        let open = scan(base), sealed = scan(base, ScanOptions(sealed: [base + "/safe"])), folder = sealed.find(base + "/safe")!
        check(sealed.root.physical == open.root.physical && sealed.root.logical == open.root.logical && sealed.root.files == open.root.files, "a hidden folder still counts")
        check(folder.children.isEmpty && folder.physical == open.find(base + "/safe")!.physical && sealed.find(base + "/safe/b.txt") == nil, "a hidden folder shows only its size")
        check(sealed.largest(10).count == 2 && !sealed.types.contains { $0.name == "jpg" }, "files of a hidden folder aren't in lists")
        check(scan(base + "/safe", ScanOptions(sealed: [base + "/safe"])).root.children.count == 2, "a chosen folder always shows its contents")
        for name in ["report.csv", "report.json"] {
            let url = URL(fileURLWithPath: work + "/" + name)
            try Reports.save(sealed, to: url)
            let loaded = try Reports.load(url, logical: false, free: false, unknown: false)
            check(loaded.root.physical == sealed.root.physical && loaded.find(base + "/safe")?.physical == folder.physical, "\(name) keeps the size of a hidden folder")
        }

        let defaults = UserDefaults.standard
        ProtectedFolders.add([base + "/safe"])
        defer { defaults.removeObject(forKey: "protectedFolders") }
        for path in ["/safe", "/safe/deep/a.jpg", ""] { check(Cleanup.isProtected(path: base + path), "\(path) is protected") }
        for path in ["/other", "/safer", "/safer/d.txt"] { check(!Cleanup.isProtected(path: base + path), "\(path) isn't protected") }
        for path in [base + "/safe/b.txt", base + "/safe", base] {
            for mode in [DeletionJob.Mode.delete, .trash] {
                if case .failed = DeletionJob(path, mode, .init(path)).run() {} else { check(false, "\(path) can't be deleted") }
            }
        }
        check(FileManager.default.fileExists(atPath: base + "/safe/deep/a.jpg"), "protected files stay")
        check(symlink(base + "/safe", base + "/way in") == 0 && Cleanup.isProtected(path: base + "/way in/b.txt"), "a link doesn't lead around the protection")
        ProtectedFolders.remove([base + "/safe"])
        check(DeletionJob(base + "/safe/b.txt", .delete, .init(base + "/safe/b.txt")).run() == .done, "after that it can be deleted")
    }

    static func undo(_ work: String) throws {
        // This moves files itself instead of using the real Trash.
        let base = work + "/undo", trash = work + "/undo trash"
        try write(base + "/a.txt", 1000)
        try FileManager.default.createDirectory(atPath: trash, withIntermediateDirectories: true)
        try FileManager.default.moveItem(atPath: base + "/a.txt", toPath: trash + "/a 2.txt")
        let item = Trashed(path: base + "/a.txt", trash: trash + "/a 2.txt")!
        try write(base + "/a.txt", 5)
        check((try? item.putBack()) == nil && bytes(base + "/a.txt") == 5, "a new file is never replaced")
        try FileManager.default.removeItem(atPath: base + "/a.txt")
        try item.putBack()
        check(bytes(base + "/a.txt") == 1000 && !FileManager.default.fileExists(atPath: trash + "/a 2.txt"), "an item returns to its old place")
        try write(trash + "/a 2.txt", 7)
        try FileManager.default.removeItem(atPath: base + "/a.txt")
        check((try? item.putBack()) == nil, "another item in the Trash stays there")
        try FileManager.default.moveItem(atPath: trash + "/a 2.txt", toPath: trash + "/b")
        let lost = Trashed(path: base + "/gone/b", trash: trash + "/b")!
        check((try? lost.putBack()) == nil && FileManager.default.fileExists(atPath: trash + "/b"), "a missing folder leaves the item in the Trash")
    }

    static func rescans(_ work: String) throws {
        let base = work + "/rescan", options = ScanOptions(sealed: [base + "/vault"])
        for index in 0..<60 { try write(base + "/f\(index % 6)/s\(index % 4)/file\(index).\(["txt", "jpg", "swift"][index % 3])", 3000 + index * 100, UInt8(index)) }
        try write(base + "/vault/in/x.bin", 9000)
        check(link(base + "/f0/s0/file0.txt", base + "/f1/hard.txt") == 0, "a hard link")
        check(clonefile(base + "/f1/s1/file1.jpg", base + "/f2/clone.jpg", 0) == 0, "a clone")
        ScanCache.folder = URL(fileURLWithPath: work + "/Scans")
        sleep(1)
        guard let origin = ScanOrigin([base], options) else { return check(false, "this disk keeps a list of changes") }
        let tree = scan(base, options)
        tree.origin = origin
        func same(_ what: String, _ tree: FileTree) {
            guard let result = Rescan.read(tree, options: options, progress: TaskProgress()) else { return check(false, "\(what): needs a complete scan") }
            Rescan.apply(result, to: tree)
            tree.recompute(logical: false, free: false, unknown: false)
            let fresh = scan(base, options), difference = difference(tree, fresh)
            check(difference.isEmpty, "\(what):\n\(difference)")
        }
        // The list of macOS runs a moment behind.
        func settle() { usleep(1_500_000) }
        guard let data = ScanCache.encode(tree), let copy = ScanCache.decode(data) else { return check(false, "a scan can be saved") }
        copy.recompute(logical: false, free: false, unknown: false)
        check(difference(copy, tree).isEmpty, "a saved scan is the same:\n\(difference(copy, tree))")
        for length in stride(from: 0, to: data.count, by: max(1, data.count / 300)) { check(ScanCache.decode(data.prefix(length)) == nil, "a cut off file is refused") }
        for index in stride(from: 0, to: data.count, by: max(1, data.count / 500)) {
            var damaged = data
            damaged[index] ^= 0x55
            _ = ScanCache.decode(damaged)
        }
        let settledChanges = Rescan.changes([base], since: tree.origin!.event)
        check(settledChanges != nil, "macOS tells what changed")
        same("nothing changed", tree)

        let manager = FileManager.default, kept = tree.find(base + "/f3/s3/file3.txt")!
        try write(base + "/f3/s3/new.jpg", 40_000)
        try write(base + "/f4/fresh/deep/er/new.zzz", 7000)
        try manager.removeItem(atPath: base + "/f5/s1")
        try manager.moveItem(atPath: base + "/f2/s2", toPath: base + "/f0/moved")
        try write(base + "/f3/s3/file15.txt", 90_000)
        try write(base + "/vault/in/y.bin", 20_000)
        try manager.removeItem(atPath: base + "/f0/s0/file0.txt")
        settle()
        same("files added, moved and removed", tree)
        check(kept.isAlive && tree.find(base + "/f3/s3/file3.txt") === kept, "items that stay are the same items")
        same("the saved copy catches up", copy)

        // Another folder with an old name is not the old folder.
        try manager.removeItem(atPath: base + "/f1/s1")
        try write(base + "/f1/s1/other.txt", 500)
        try manager.removeItem(atPath: base + "/f1/s3")
        try write(base + "/f1/s3", 800)
        chmod(base + "/f4/s0", 0)
        settle()
        same("folders replaced", tree)
        chmod(base + "/f4/s0", 0o755)
        settle()
        same("a folder that can be read again", tree)

        try ScanCache.save(ScanCache.encode(tree)!, [base])
        check(ScanCache.has([base]) && ScanCache.load([base])?.root.children.count == tree.root.children.count, "the saved scan is found")
        let mode = try manager.attributesOfItem(atPath: ScanCache.folder.path)[.posixPermissions] as? Int
        check(mode == 0o700, "only this user can read saved scans")
        for index in 0..<4 { try ScanCache.save(data, ["/\(index)"]) }
        check(try manager.contentsOfDirectory(atPath: ScanCache.folder.path).count == ScanCache.limit, "only the last scans stay")
        ScanCache.clear()
        check(!ScanCache.has([base]), "saved scans can be removed")
        check(Rescan.read(tree, options: ScanOptions(skipHidden: true), progress: TaskProgress()) == nil, "other settings need a complete scan")
        tree.incomplete = true
        check(Rescan.read(tree, options: options, progress: TaskProgress()) == nil && ScanCache.encode(tree) == nil, "a stopped scan needs a complete scan")
    }

    static func categories(_ work: String) throws {
        let base = work + "/categories"
        try write(base + "/a.HEIC", 10_000)
        try write(base + "/b.mov", 20_000)
        try write(base + "/c.swift", 5000)
        try write(base + "/Tool.app/Contents/picture.png", 30_000)
        try write(base + "/d.unknown", 5000)
        let tree = scan(base), sizes = Dictionary(uniqueKeysWithValues: tree.categories.map { ($0.id, $0.files) })
        check(sizes == [.photos: 1, .videos: 1, .code: 1, .apps: 1, .other: 1], "categories: \(sizes)")
        check(tree.category(tree.find(base + "/Tool.app/Contents/picture.png")!) == .apps, "everything in an app belongs to the app")
        check(tree.categories.reduce(0) { $0 + $1.physical } == tree.root.physical, "categories add up")
        let found = try SearchQuery(target: .files, category: .photos).run(in: tree.root, logical: false, tree: tree, progress: TaskProgress())
        check(found.map(\.name) == ["a.HEIC"], "search by category: \(found.map(\.name))")
    }

    static func duplicateFolders(_ work: String) throws {
        let base = work + "/folders"
        for name in ["one", "two", "deeper/three"] {
            try write(base + "/\(name)/a.txt", 200_000)
            try write(base + "/\(name)/sub/b.txt", 3000, 2)
        }
        try write(base + "/two/.DS_Store", 6000)
        // The same names and sizes, with a difference near the end of a file.
        try write(base + "/almost/a.txt", 200_000)
        try write(base + "/almost/sub/b.txt", 3000, 2)
        let handle = FileHandle(forWritingAtPath: base + "/almost/a.txt")!
        try handle.seek(toOffset: 199_000)
        try handle.write(contentsOf: Data([1, 2, 3]))
        try handle.close()
        try write(base + "/renamed/A.txt", 200_000)
        try write(base + "/renamed/sub/b.txt", 3000, 2)
        try FileManager.default.createDirectory(atPath: base + "/empty1", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: base + "/empty2", withIntermediateDirectories: true)
        let tree = scan(base), groups = DuplicateFolders.find(in: tree.root, minimum: 1, progress: TaskProgress())
        let names = groups.map { Set($0.files.map { $0.path.dropping(base) }) }
        check(names.contains(["/one", "/two", "/deeper/three"]), "duplicate folders: \(names)")
        // The subfolder also has copies in folders that aren't duplicates themselves.
        check(!names.contains { $0.contains("/almost") || $0.contains("/renamed") || $0.contains("/empty1") }, "only equal folders are listed: \(names)")
        check(DuplicateFolders.find(in: tree.root, minimum: 1_000_000, progress: TaskProgress()).isEmpty, "small folders are left out")
        let twins = work + "/twins"
        for name in ["x", "y"] { try write(twins + "/\(name)/in/side/f.txt", 5000) }
        let pair = scan(twins), outer = DuplicateFolders.find(in: pair.root, minimum: 1, progress: TaskProgress())
        check(outer.count == 1 && Set(outer[0].files.map(\.name)) == ["x", "y"], "folders inside duplicates aren't listed again: \(outer.map { $0.files.map(\.path) })")
    }

    static func app(_ path: String, _ id: String) throws {
        try write(path + "/Contents/MacOS/program", 20_000)
        try (["CFBundleIdentifier": id, "CFBundlePackageType": "APPL", "CFBundleExecutable": "program"] as NSDictionary).write(to: URL(fileURLWithPath: path + "/Contents/Info.plist"))
    }

    static func apps(_ work: String) throws {
        let home = work + "/apps", library = home + "/Library/"
        try app(home + "/Applications/Chrome.app", "com.maker.Chrome")
        try app(home + "/Applications/Chrome Canary.app", "com.maker.Chrome.canary")
        try app(home + "/Applications/Suite/Writer.app", "org.suite.writer")
        try app(home + "/Applications/Copy.app", "org.suite.copy")
        try app(home + "/Applications/Copy 2.app", "org.suite.copy")
        for path in ["Caches/com.maker.Chrome/x", "Caches/com.maker.Chrome.canary/x", "Preferences/com.maker.Chrome.plist", "Preferences/com.maker.Chrome.canary.plist", "Containers/com.maker.Chrome.Helper/x", "Application Support/Writer/x",
                     "Caches/org.suite.copy/x", "Caches/com.maker.Chromecast/x", "Group Containers/TEAM123456.shared/x", "Group Containers/TEAM123456.own/x", "Application Support/com.maker.Chrome.sync/x"] { try write(library + path, 100) }
        let list = AppFiles.apps(folders: [home + "/Applications"])
        check(Set(list.map(\.name)) == ["Chrome", "Chrome Canary", "Writer", "Copy", "Copy 2"], "apps: \(list.map(\.name))")
        // Another installed app also has an identifier that starts in the same way.
        let related = AppFiles.related(list, home: home, installed: ["com.maker.chrome.sync"]) { app in app.name == "Chrome" ? ["TEAM123456.shared", "TEAM123456.own"] : app.name == "Writer" ? ["TEAM123456.shared"] : [] }
        func files(_ name: String) -> Set<String> { Set((related[list.first { $0.name == name }!.path] ?? []).map { $0.dropping(library) }) }
        check(files("Chrome") == ["Caches/com.maker.Chrome", "Preferences/com.maker.Chrome.plist", "Containers/com.maker.Chrome.Helper", "Group Containers/TEAM123456.own"], "files of an app: \(files("Chrome"))")
        check(files("Chrome Canary") == ["Caches/com.maker.Chrome.canary", "Preferences/com.maker.Chrome.canary.plist"], "the longest name wins: \(files("Chrome Canary"))")
        check(files("Writer") == ["Application Support/Writer"], "a folder with the name of the app: \(files("Writer"))")
        check(files("Copy").isEmpty && files("Copy 2").isEmpty, "two copies of an app share their files")
        check(!AppFiles.apps(folders: ["/System/Applications", "/System/Applications/Utilities"]).contains { $0.id.hasPrefix("com.apple.") }, "apps of macOS stay")
    }

    static func developer(_ work: String) throws {
        let home = work + "/developer", size = 11_000_000
        try write(home + "/Projects/site/package.json", 10)
        try write(home + "/Projects/site/node_modules/lib/node_modules/x.js", size)
        try write(home + "/Projects/rust/Cargo.toml", 10)
        try write(home + "/Projects/rust/target/debug/x", size)
        try write(home + "/Projects/notes/target/video.mov", size)
        try write(home + "/Projects/notes/node_modules/video.mov", size)
        try write(home + "/Projects/py/env/pyvenv.cfg", 10)
        try write(home + "/Projects/py/env/lib/x", size)
        try write(home + "/.npm/_cacache/x", size)
        try write(home + "/Library/Developer/Xcode/Archives/x", size)
        let items = DeveloperFiles.find(home: home, tools: false, progress: TaskProgress())
        let found = Dictionary(uniqueKeysWithValues: items.map { ($0.id.dropping(home), $0.section) })
        check(found == ["/Projects/site/node_modules": 0, "/Projects/rust/target": 0, "/Projects/py/env": 1, "/.npm/_cacache": 0, "/Library/Developer/Xcode/Archives": 1], "developer files: \(found)")
        check(items.allSatisfy { $0.size >= Int64(size) }, "developer files have a size")

        let devices = """
            {"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-17-2":[{"udid":"00000000-0000-0000-0000-000000000001","name":"iPhone 15","isAvailable":false,"dataPathSize":123,"state":"Shutdown"}],
            "com.apple.CoreSimulator.SimRuntime.iOS-26-0":[{"udid":"00000000-0000-0000-0000-000000000002","name":"iPhone 17","isAvailable":true,"dataPathSize":900000000,"state":"Shutdown"},
            {"udid":"00000000-0000-0000-0000-000000000003","name":"Busy","isAvailable":true,"dataPathSize":900000000,"state":"Booted"},{"udid":"--all","name":"Odd","isAvailable":false,"state":"Shutdown"}]}}
            """
        let simulators = DeveloperFiles.simulators(Data(devices.utf8)).sorted { $0.title < $1.title }
        check(simulators.map(\.title) == ["iPhone 15", "iPhone 17"] && simulators.map(\.section) == [0, 1] && simulators[0].detail == "iOS 17.2", "simulators: \(simulators)")
        check(DeveloperFiles.simulators(Data("no".utf8)).isEmpty, "a wrong answer has no simulators")
        let docker = DeveloperFiles.docker("{\"Type\":\"Images\",\"Reclaimable\":\"1.5GB (75%)\"}\n{\"Type\":\"Local Volumes\",\"Reclaimable\":\"9GB\"}\n{\"Type\":\"Build Cache\",\"Reclaimable\":\"20kB\"}\n?", program: "/x")
        check(docker.map(\.size) == [1_500_000_000, 20_000] && !docker.contains { $0.action == .command(["/x", "volume", "prune"]) }, "Docker: \(docker.map(\.size))")

        func item(_ id: String, _ section: Int, _ size: Int64) -> CleanupItem { CleanupItem(id: id, title: id, section: section, bytes: size) }
        let items2 = [item("a", 0, 5), item("b", 1, 20), item("c", 1, 3), item("d", 3, 100), item("e", 2, 50)]
        check(Goal.steps == Goal.steps.sorted() && Goal.steps.allSatisfy { Goal.nearest($0) == $0 } && Goal.marks.allSatisfy(Goal.steps.contains), "the steps of the goal")
        check(Goal.nearest(-3) == 5 && Goal.nearest(27) == 30 && Goal.nearest(.max / 2) == 200 && Goal.bytes(20) == 20_000_000_000, "an earlier goal becomes the nearest step")
        check(Goal.choose(items2, goal: 24) == ["a", "b"] && Goal.choose(items2, goal: 20) == ["b"] && Goal.choose(items2, goal: 1000) == ["a", "b", "c", "e"], "a goal takes the safest items and nothing that needs a check")
    }

    static func installers(_ work: String) throws {
        let home = work + "/installers", downloads = home + "/Downloads/", size = 1_200_000
        try write(downloads + "Editor-2.1-arm64.dmg", size)
        try write(downloads + "Unknown.pkg", size)
        try write(downloads + "film.mov", size)
        try write(downloads + "small.dmg", 10)
        for (name, unpack) in [("done", true), ("packed", false)] {
            try write(downloads + "\(name)/a.bin", size)
            _ = shell("cd \"$1\" && zip -q -r -0 \"$2.zip\" \"$2\" && ( [ $3 = true ] || rm -r \"$2\" )", downloads, name, String(unpack))
        }
        let now = Installers.find(home: home, months: 3, apps: ["Editor"], progress: TaskProgress())
        let found = Dictionary(uniqueKeysWithValues: now.map { ($0.title, $0.section) })
        check(found == ["Editor-2.1-arm64.dmg": 0, "Unknown.pkg": 1, "done.zip": 0], "installers: \(found)")
        let later = Installers.find(home: home, months: 3, apps: [], now: Date(timeIntervalSinceNow: 200 * 86_400), progress: TaskProgress())
        check(Set(later.map(\.title)) == ["Editor-2.1-arm64.dmg", "Unknown.pkg", "done.zip", "packed.zip", "film.mov", "done"], "old downloads: \(later.map(\.title))")
        check(Set(later.filter(\.isOld).map(\.title)) == ["film.mov", "done", "packed.zip"].filter { title in later.first { $0.title == title }?.note == String(localized: "Not used for a long time") }.reduce(into: Set()) { $0.insert($1) } && now.allSatisfy { !$0.isOld }, "only unused downloads depend on the time")
        // Looking into archives must not count as using them.
        let again = Installers.find(home: home, months: 3, apps: ["Editor"], progress: TaskProgress())
        check(Dictionary(uniqueKeysWithValues: again.map { ($0.id, $0.used) }) == Dictionary(uniqueKeysWithValues: now.map { ($0.id, $0.used) }), "a search doesn't change when a download was used: \(now.map { "\($0.title) \($0.used)" }) then \(again.map { "\($0.title) \($0.used)" })")
        // Last read before it changed, which is when macOS notes that a file was read.
        let archive = downloads + "packed.zip", before = [timeval(tv_sec: 1_600_000_000, tv_usec: 0), timeval(tv_sec: 1_700_000_000, tv_usec: 0)]
        utimes(archive, before)
        _ = Installers.find(home: home, months: 3, apps: [], progress: TaskProgress())
        var info = stat(); lstat(archive, &info)
        check(info.st_atimespec.tv_sec == 1_600_000_000, "looking into an archive is not using it: \(info.st_atimespec.tv_sec)")
        // A film that came long ago but was opened today is only old by the date it was added.
        let film = downloads + "film.mov", old = Installers.added(film)
        check(abs(old - Int64(Date().timeIntervalSince1970)) < 600, "the date a download was added: \(old)")
        check(later.allSatisfy { $0.added > 0 && $0.date == $0.used }, "the last use counts unless the person chooses the other date")
        check(!Installers.isInstalled("Go away.dmg", ["go"]) && Installers.isInstalled("GoLand.dmg", ["goland"]), "very short names prove nothing")
    }

    static func explanations() {
        func find(_ path: String) -> Explanation? { Explanation.find(path, home: "/Users/me") { $0 == "com.maker.App" ? "App" : nil } }
        check(find("/System/Library/x")?.verdict == .keep && find("/System/Library/x")?.place == "System", "macOS is explained")
        check(find("/Users/me/Library/Caches")?.verdict == .safe && find("/Users/me/Library/Caches")?.place == nil, "caches are safe")
        check(find("/Users/me/Library/Containers/com.maker.App/Data")?.text.contains("App") == true, "containers have the name of their app")
        check(find("/Users/me/Code/site/node_modules/x/y.js")?.verdict == .safe && find("/Users/me/Code/x/.git/objects")?.verdict == .keep, "projects are explained")
        check(find("/Users/me/Documents/letter.txt") == nil && find("/Users/other/Library/Caches") == nil && find("/") == nil, "nothing is made up")
    }

    static func searches() throws {
        let name = "MacDirStat checks \(getpid())", defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        MainActor.assumeIsolated {
            let list = SavedSearches(defaults: defaults), item = list.add("Films", SearchQuery(text: "*.mov", mode: .wildcard, target: .files, category: .videos))
            list.rename(item.id, "Movies")
            let again = SavedSearches(defaults: defaults)
            check(again.items.count == 1 && again.items[0].name == "Movies" && again.items[0].query == item.query, "saved searches stay")
            again.remove(item.id)
            check(SavedSearches(defaults: defaults).items.isEmpty, "saved searches can be removed")
        }
    }

    // The history has a row for everything that is gone, also when the deletion was stopped at the very end.
    static func stopping(_ work: String) throws {
        var early = 0, late = 0
        for round in 0..<60 {
            let path = work + "/stopping/\(round)"
            for index in 0..<40 { try write(path + "/f\(index)", 10) }
            let job = DeletionJob(path, .delete, .init(path))
            DispatchQueue.global().async { while job.removed < round * 41 / 59, !job.isCancelled { usleep(1) }; job.cancel() }
            let outcome = job.run(), gone = !Cleanup.exists(path)
            check(job.didRemove == gone, "round \(round): \(outcome), removed \(job.removed), \(job.didRemove ? "" : "not ")recorded")
            if gone { late += 1 } else { early += 1 }
        }
        check(early > 0 && late > 0, "stopped \(early) times before the end and \(late) times too late")
    }

    static func finderTags(_ work: String) throws {
        let base = work + "/tags"
        for name in ["red.txt", "both.txt", "own.txt", "none.txt", "folder/in.txt"] { try write(base + "/" + name, 100) }
        for (text, name, color) in [("Red\n6", "Red", 6), ("Work", "Work", 0), ("Work\n4\n0", "Work", 4), ("a\n9", "a", 0), ("b\nx", "b", 0)] { check(FinderTags.parse(text) == .init(name: name, color: color), "\(text) is a tag") }
        check(FinderTags.parse("") == nil && FinderTags.parse("\n6") == nil, "a tag has a name")
        try FinderTags.write(["Red"], base + "/red.txt")
        try FinderTags.write(["Red", "Näme 日本"], base + "/both.txt")
        try FinderTags.change("Own", true, base + "/own.txt")
        try FinderTags.change("Own", true, base + "/own.txt")
        try FinderTags.write(["Own"], base + "/folder")
        check(FinderTags.read(base + "/both.txt").map(\.name) == ["Red", "Näme 日本"] && FinderTags.read(base + "/own.txt").map(\.name) == ["Own"], "tags are stored once")
        check(FinderTags.read(base + "/none.txt").isEmpty && FinderTags.read(base + "/missing").isEmpty, "no tags")
        let known = try URL(fileURLWithPath: base + "/both.txt").resourceValues(forKeys: [.tagNamesKey]).tagNames
        check(known == ["Red", "Näme 日本"], "Finder sees the same tags: \(String(describing: known))")
        check(!FinderTags.favorites.isEmpty && FinderTags.favorites.allSatisfy { (0...7).contains($0.color) }, "the tags of Finder")
        // A damaged list of tags.
        check(setxattr(base + "/none.txt", "com.apple.metadata:_kMDItemUserTags", "bplist00 nonsense", 17, 0, 0) == 0 && FinderTags.read(base + "/none.txt").isEmpty, "damaged tags are ignored")
        let tree = scan(base)
        func found(_ query: SearchQuery) throws -> [String] { try query.run(in: tree.root, logical: false, tree: tree, progress: TaskProgress()).map(\.name).sorted() }
        check(try found(SearchQuery(tag: "Red")) == ["both.txt", "red.txt"], "files with a tag")
        check(try found(SearchQuery(target: .files, tag: "")) == ["both.txt", "own.txt", "red.txt"], "files with any tag")
        check(try found(SearchQuery(tag: "Own")) == ["folder", "own.txt"] && found(SearchQuery(text: "own", tag: "Own")) == ["own.txt"], "a tag together with a name")
        check(try found(SearchQuery(tag: "Blue")).isEmpty, "a tag that nothing has")
        try FinderTags.change("Red", false, base + "/both.txt")
        try FinderTags.change("Red", false, base + "/red.txt")
        check(FinderTags.read(base + "/both.txt").map(\.name) == ["Näme 日本"] && FinderTags.read(base + "/red.txt").isEmpty, "tags can be removed")
        // Searches that were saved by an earlier version don't have a tag.
        let old = Data(#"{"text":"a","mode":"\#(SearchQuery.Mode.allCases[0].rawValue)","target":"\#(SearchQuery.Target.allCases[0].rawValue)","caseSensitive":false,"wholePath":false,"minimum":0,"maximum":0,"owner":""}"#.utf8)
        do { check(try JSONDecoder().decode(SearchQuery.self, from: old).tag == nil, "an old search has no tag") } catch { check(false, "an old search still opens: \(error)") }
        let query = SearchQuery(tag: "Red")
        check(try JSONDecoder().decode(SearchQuery.self, from: JSONEncoder().encode(query)) == query, "a tag is saved")
    }

    // Draws something like a photo: a sky, ground and things in it. The same number always gives the same picture.
    static func picture(_ seed: Int, _ width: Int, _ height: Int, shift: Double = 0, light: Double = 0) -> CGImage {
        var state = UInt64(seed + 1) &* 0x9E3779B97F4A7C15
        func next() -> Double { state = state &* 6364136223846793005 &+ 1442695040888963407; return Double(state >> 40) / Double(1 << 24) }
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.scaleBy(x: Double(width), y: Double(height))
        func color() -> CGColor { CGColor(srgbRed: min(1, next() + light), green: min(1, next() + light), blue: min(1, next() + light), alpha: 1) }
        let sky = CGGradient(colorsSpace: nil, colors: [color(), color()] as CFArray, locations: nil)!
        context.drawLinearGradient(sky, start: .zero, end: CGPoint(x: next(), y: 1), options: [.drawsAfterEndLocation, .drawsBeforeStartLocation])
        context.translateBy(x: shift, y: 0)
        for index in 0..<14 {
            context.setFillColor(color())
            let frame = CGRect(x: next() * 1.1 - 0.1, y: next() * 1.1 - 0.1, width: 0.08 + next() * 0.4, height: 0.08 + next() * 0.4)
            if (index + seed) % 3 == 0 { context.fill([frame]) } else if (index + seed) % 3 == 1 { context.fillEllipse(in: frame) } else {
                context.move(to: frame.origin)
                context.addLine(to: CGPoint(x: frame.maxX, y: frame.minY))
                context.addLine(to: CGPoint(x: frame.midX, y: frame.maxY))
                context.fillPath()
            }
        }
        return context.makeImage()!
    }

    static func similarPhotos(_ work: String) throws {
        let base = work + "/photos"
        func save(_ image: CGImage, _ name: String, _ type: String = "public.jpeg", quality: Double = 0.9) throws {
            let url = URL(fileURLWithPath: base + "/" + name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard let target = CGImageDestinationCreateWithURL(url as CFURL, type as CFString, 1, nil) else { return check(false, "an image can be made") }
            CGImageDestinationAddImage(target, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            check(CGImageDestinationFinalize(target), "\(name) is written")
        }
        for seed in 0..<12 { try save(picture(seed, 1200, 900), "single/\(seed).jpg") }
        try save(picture(0, 600, 450), "copies/small.jpg", quality: 0.6)
        try save(picture(0, 1200, 900), "copies/other type.png", "public.png")
        try save(picture(1, 1200, 900, shift: 0.01), "burst/1.jpg")
        try save(picture(1, 1200, 900, shift: 0.02), "burst/2.jpg")
        try save(picture(2, 1200, 900, light: 0.08), "edited/lighter.heic", "public.heic")
        // Left out: inside a photo library or an app, hidden, too small, damaged and not an image.
        for place in ["Photos.photoslibrary/originals", "Some.app/Contents/Resources", ".hidden"] { try save(picture(3, 1200, 900), place + "/copy.jpg") }
        for index in 0..<3 { try save(picture(4, 120, 90), "icons/\(index).png", "public.png") }
        try write(base + "/broken/a.jpg", 5000)
        try write(base + "/broken/b.jpg", 5000)
        try Data().write(to: URL(fileURLWithPath: base + "/broken/empty.jpg"))
        let tree = scan(base), progress = TaskProgress(), groups = SimilarPhotos.find(in: tree.root, minimum: 1, progress: progress)
        let names = groups.map { $0.files.map { $0.path.dropping(base + "/") } }
        check(Set(names.map(Set.init)) == [["single/0.jpg", "copies/small.jpg", "copies/other type.png"], ["single/1.jpg", "burst/1.jpg", "burst/2.jpg"], ["single/2.jpg", "edited/lighter.heic"]], "similar photos: \(names)")
        check(names.first { $0.contains("copies/small.jpg") }?.last == "copies/small.jpg", "the largest photo is first")
        check(groups.allSatisfy { $0.size == $0.files[0].logical }, "a group has the size of its best photo")
        check(SimilarPhotos.find(in: tree.root, minimum: 1, progress: TaskProgress()).map { $0.files.map(\.path) } == groups.map { $0.files.map(\.path) }, "the same groups every time")
        check(SimilarPhotos.find(in: tree.root, minimum: 1 << 30, progress: TaskProgress()).isEmpty, "the smallest size counts")
        let stopped = TaskProgress()
        stopped.cancel()
        check(SimilarPhotos.find(in: tree.root, minimum: 1, progress: stopped).isEmpty, "the search can stop")
        try FileManager.default.removeItem(atPath: base + "/copies")
        check(SimilarPhotos.find(in: tree.root, minimum: 1, progress: TaskProgress()).count == 2, "photos that are gone are left out")
        check(!SimilarPhotos.isSimilar(cosine: 0.7, 0, 0) && SimilarPhotos.isSimilar(cosine: 0.97, 0, .max) && !SimilarPhotos.isSimilar(cosine: 0.3, 0xFFFF, 0xFFFF), "plain images need more to be similar")
    }

    // Starts the SSH server of macOS for a moment. Only this Mac can reach it, and only with a key that is made here.
    static func servers(_ work: String) throws {
        for (text, host, port) in [("example.com", "example.com", nil), ("sftp://nas:2222", "nas", 2222), ("[fe80::1%en0]:22", "fe80::1%en0", 22), ("10.0.0.2", "10.0.0.2", nil)] as [(String, String, Int?)] {
            let result = SFTPScanner.address(text)
            check(result?.host == host && result?.port == port, "\(text) is an address: \(String(describing: result))")
        }
        for text in ["", "-oProxyCommand=x", "a b", "host:0", "host:99999", "host;ls", "host/path", "$(x)"] { check(SFTPScanner.address(text) == nil, "\(text) is not an address") }
        let typed = try CloudTarget(service: .sftp, endpoint: "me@nas:2222", prefix: "~/files/").checked()
        check(typed.account == "me" && typed.endpoint == "nas:2222" && typed.prefix == "files" && typed.name == "sftp://me@nas:2222/~/files", "a server address: \(typed) \(typed.name)")
        check((try? CloudTarget(service: .sftp, endpoint: "nas", account: "-x").checked()) == nil, "a user name can't be an option")

        let base = work + "/server", keys = work + "/keys"
        try FileManager.default.createDirectory(atPath: keys, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for index in 0..<250 { try write(base + "/many/file \(index).txt", 100) }
        try write(base + "/photos/é/日本 & co.jpg", 20_000)
        try write(base + "/photos/a.heic", 3000)
        try write(base + "/closed/x", 10)
        chmod(base + "/closed", 0)
        defer { chmod(base + "/closed", 0o755) }
        check(symlink(base, base + "/photos/loop") == 0, "a link that leads back")
        for name in ["host", "user", "locked"] { _ = shell("ssh-keygen -q -t ed25519 -N \"$2\" -f \"$1\"", keys + "/" + name, name == "locked" ? "test phrase" : "") }
        _ = shell("cat \"$1/user.pub\" \"$1/locked.pub\" > \"$1/allowed\"", keys)
        let port = Int.random(in: 42_000..<60_000), server = Process()
        try "ListenAddress 127.0.0.1\nPort \(port)\nPasswordAuthentication no\nKbdInteractiveAuthentication no\nHostKey \"\(keys)/host\"\nAuthorizedKeysFile \"\(keys)/allowed\"\nStrictModes no\nUsePAM no\nPidFile none\nSubsystem sftp /usr/libexec/sftp-server\n".write(toFile: keys + "/config", atomically: true, encoding: .utf8)
        server.executableURL = URL(fileURLWithPath: "/usr/sbin/sshd")
        server.arguments = ["-D", "-f", keys + "/config"]
        server.standardError = FileHandle.nullDevice
        try server.run()
        defer { server.terminate(); server.waitUntilExit() }
        sleep(1)
        func list(_ prefix: String, key: String = "user", secret: String = "", options: ScanOptions = ScanOptions(), progress: TaskProgress = TaskProgress(), ask: @escaping SFTPScanner.Ask) throws -> FileTree {
            SFTPScanner.extraArguments = ["-F", "/dev/null", "-i", keys + "/" + key, "-o", "IdentitiesOnly=yes", "-o", "IdentityAgent=none", "-o", "UserKnownHostsFile=\"\(keys)/known\"", "-o", "GlobalKnownHostsFile=/dev/null", "-o", "PreferredAuthentications=publickey"]
            return try SFTPScanner(try CloudTarget(service: .sftp, endpoint: "127.0.0.1:\(port)", account: NSUserName(), prefix: prefix).checked(), CloudCredentials(secret: secret), options: options, progress: progress, ask: ask).scan()
        }
        let refused = TaskProgress()
        check((try? list(base, progress: refused) { _, _, _ in nil }) == nil && refused.isCancelled, "an unknown server can be refused")
        final class Log: @unchecked Sendable {
            private let lock = NSLock()
            private var all = [String]()
            var lines: [String] { lock.withLock { all } }
            func add(_ line: String) { lock.withLock { all.append(line) } }
        }
        let log = Log(), tree: FileTree
        do { tree = try list(base) { question, _, choice in log.add(question); return choice ? "yes" : nil } } catch { return check(false, "the server answers: \(error.localizedDescription)") }
        check(log.lines.count == 1 && log.lines[0].contains("SHA256:"), "a new server shows its fingerprint: \(log.lines)")
        let root = "sftp://\(NSUserName())@127.0.0.1:\(port)" + base
        check(tree.root.name == root && tree.find(root + "/photos/é/日本 & co.jpg")?.logical == 20_000, "SFTP names and sizes are right: \(tree.root.name)")
        check(tree.root.files == 254 - 1 + (tree.find(root + "/photos/loop") == nil ? -1 : 0) && tree.find(root + "/many")?.files == 250, "SFTP lists everything: \(tree.root.files)")
        check(tree.find(root + "/photos/loop")?.isLeaf != false && tree.find(root + "/photos/a.heic")!.modified > 1_700_000_000, "links aren't followed and dates are right")
        check(tree.incomplete && tree.find(root + "/closed")?.flags.contains(.unreadable) == true && tree.isRemote, "a closed folder is marked")
        check(try list(base, options: ScanOptions(excluded: ["many"])) { _, _, _ in nil }.root.files < 10, "SFTP follows the scan settings")
        check(try list(base + "/photos", key: "locked", secret: "test phrase") { _, _, _ in nil }.root.files >= 2, "a saved phrase opens a key")
        do { _ = try list(base + "/nowhere") { _, _, _ in nil }; check(false, "a missing folder fails") } catch { check(error.localizedDescription.contains("exist"), "a missing folder: \(error.localizedDescription)") }
        do { _ = try list(base, key: "host") { _, _, _ in nil }; check(false, "a wrong key fails") } catch { check(error.localizedDescription.contains("denied"), "a wrong key: \(error.localizedDescription)") }
    }
}
