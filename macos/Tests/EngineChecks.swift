import AppKit
import UniformTypeIdentifiers

@main struct EngineChecks {
    static var failures = 0
    static func check(_ condition: Bool, _ message: String, line: Int = #line) {
        if !condition { failures += 1; print("FAILED line \(line): \(message)") }
    }

    static func shell(_ command: String, _ arguments: String...) -> String {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command, "sh"] + arguments
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try! process.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func main() throws {
        // ssh starts this program to ask for a password.
        if let status = SFTPScanner.answerQuestion() { exit(status) }
        if CommandLine.arguments[1] == "--case" { try StressChecks.runCase(Int(CommandLine.arguments[2])!, CommandLine.arguments[3]) }
        if CommandLine.arguments[1] == "--stress" {
            let failed = StressChecks.runAll(CommandLine.arguments[2])
            print(failed == 0 ? "Stress checks passed" : "\(failed) stress checks failed")
            exit(failed == 0 ? 0 : 1)
        }
        if CommandLine.arguments[1] == "--features" {
            try features(CommandLine.arguments[2])
            print(failures == 0 ? "Feature checks passed" : "\(failures) feature checks failed")
            exit(failures == 0 ? 0 : 1)
        }
        let work = CommandLine.arguments[1]
        let base = work + "/scan"
        try files(base)
        let tree = scan(base)
        scanning(tree, base)
        layouts(tree)
        splitSizing()
        guidePlacement()
        welcome()
        recentScans()
        olderVersions()
        try freshInstall(work)
        try deviceScan(work)
        try hashes(work)
        analysis(tree, base)
        try reports(tree, work)
        changes(base)
        try cleanup(work)
        try sharedStorage(work)
        try deletion(work)
        try history(work)
        try unused(work)
        try leftovers(work)
        schedule()
        try reclaim(work)
        try cloud()
        if CommandLine.arguments.count > 2 { try pictures(CommandLine.arguments[2], CommandLine.arguments[3]) }
        guard failures == 0 else { print("\(failures) checks failed"); exit(1) }
        print("Engine checks passed")
    }

    static func scan(_ path: String, _ options: ScanOptions = ScanOptions()) -> FileTree { Scanner([path], options: options).run() }

    static func write(_ path: String, _ size: Int, _ seed: UInt8 = 1) throws {
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        var data = Data(count: size)
        for index in 0..<size { data[index] = UInt8(truncatingIfNeeded: index &* 31 &+ Int(seed)) }
        try data.write(to: URL(fileURLWithPath: path))
    }

    static let awkward = "odd \"name\", with\nnewline é 日本.TXT"

    static func files(_ base: String) throws {
        try write(base + "/photos/a.jpg", 300_000)
        try write(base + "/photos/copy of a.jpg", 300_000)
        try write(base + "/photos/other.jpg", 300_000, 9)
        try write(base + "/docs/" + awkward, 5000)
        try write(base + "/docs/deep/er/still/file.tar.gz", 70_000, 3)
        try write(base + "/.hidden/secret.log", 12_000, 4)
        try write(base + "/node_modules/pkg/index.js", 8000, 5)
        try write(base + "/empty.dat", 0)
        try FileManager.default.createDirectory(atPath: base + "/nothing/inside/here", withIntermediateDirectories: true)
        check(link(base + "/photos/other.jpg", base + "/docs/linked.jpg") == 0, "hard link")
        check(symlink(base + "/photos", base + "/shortcut") == 0, "symlink")
        try write(base + "/locked/file.bin", 100)
        chmod(base + "/locked", 0)
        chmod(base + "/docs/deep/er/still/file.tar.gz", 0o666)
    }

    static func scanning(_ tree: FileTree, _ base: String) {
        // du doesn't count the folders in the same way, so add up the blocks of the files.
        let blocks = Int64(shell("find \"$1\" -type f -links 1 -exec stat -f %b {} + | awk '{s+=$1} END {print s}'", base))! * 512
        let linked = Int64(shell("stat -f %b \"$1\"", base + "/docs/linked.jpg"))! * 512
        check(tree.root.physical == blocks + linked, "disk usage \(tree.root.physical) is not \(blocks + linked)")
        check(tree.root.files == 10, "\(tree.root.files) files")
        check(tree.root.folders == Int32(shell("find \"$1\" -mindepth 1 -type d | wc -l", base))!, "\(tree.root.folders) folders")
        check(tree.unreadable == 1, "unreadable folders are reported")
        let link = tree.find(base + "/docs/linked.jpg"), other = tree.find(base + "/photos/other.jpg")
        check(link != nil && other != nil && link!.physical + other!.physical == linked, "hard links count once")
        check(tree.find(base + "/shortcut")?.flags.contains(.symlink) == true && tree.find(base + "/shortcut")!.children.isEmpty, "symlinks are not followed")
        check(tree.find(base + "/docs/" + awkward)?.path == base + "/docs/" + awkward, "awkward names keep their path")
        check(tree.types.first?.name == "jpg", "largest type")
        check(tree.extensions[Int(tree.find(base + "/docs/deep/er/still/file.tar.gz")!.type)] == "gz", "extension")
        check(tree.root.children.map(\.physical) == tree.root.children.map(\.physical).sorted(by: >), "sorted by size")
        check(tree.largest(2).count == 2 && tree.largest(2)[0].physical >= tree.largest(2)[1].physical, "largest files")
        check(tree.roots[0].kind == .folder && Node.fileExtension(".profile") == "" && Node.fileExtension("a.b c") == "", "extensions of dot files")

        var options = ScanOptions(skipHidden: true, excluded: ["node_modules", "*/docs/deep"])
        let filtered = scan(base, options)
        check(filtered.find(base + "/.hidden") == nil && filtered.find(base + "/node_modules") == nil && filtered.find(base + "/docs/deep") == nil, "excluded items")
        options = ScanOptions(minimumSize: 100_000)
        check(scan(base, options).root.files == 4, "minimum size")
        let several = Scanner([base + "/photos", base + "/docs", base + "/docs/deep", base + "/photos/"]).run()
        check(several.root.kind == .computer && several.root.children.count == 2, "nested locations are scanned once")
        check(several.find(base + "/docs/deep/er") != nil, "paths with several locations")
        let stopped = Scanner([base])
        stopped.stop()
        check(stopped.run().incomplete, "stopped scans are incomplete")
        let paused = Scanner([base])
        paused.setPaused(true)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { paused.setPaused(false) }
        check(paused.run().root.files == 10, "paused scans continue")
        live(base)
        let missing = scan(base + "/missing")
        check(missing.root.flags.contains(.unreadable), "missing folders")
    }

    // Reads a tree in steps, like the window does during a scan.
    static func live(_ base: String) {
        let scanner = Scanner([base])
        scanner.setPaused(true)
        let tree = scanner.start(logical: false)
        check(tree.progress(tree.root) == 0 && tree.root.children.isEmpty, "a scan starts empty")
        scanner.setPaused(false)
        var last = 0.0, steps = 0
        while let progress = tree.progress(tree.root) {
            check(progress >= last && progress <= 1, "progress only goes up")
            last = progress
            steps += 1
            scanner.advance(tree, logical: false)
            tree.root.visit { node in
                guard !node.isLeaf else { return }
                check(node.physical == node.children.reduce(0) { $0 + $1.physical }, "running totals of \(node.name)")
                check(Int(node.files) == node.children.reduce(0) { $0 + ($1.isLeaf ? 1 : Int($1.files)) }, "running file count")
                check(Int(node.folders) == node.children.reduce(0) { $0 + ($1.isLeaf ? 0 : Int($1.folders) + 1) }, "running folder count")
                check(node.children.map(\.physical) == node.children.map(\.physical).sorted(by: >), "running order")
                check(tree.progress(node) != nil || node.children.allSatisfy { tree.progress($0) == nil }, "a finished folder has no unread folders")
            }
            check(tree.types.reduce(0) { $0 + $1.files } == Int(tree.root.files), "running file types")
        }
        check(!tree.isReading, "all folders are read")
        scanner.finish(tree, scanner.wait(), logical: false, free: false, unknown: false)
        let complete = scan(base)
        check(tree.root.physical == complete.root.physical && tree.root.files == complete.root.files && tree.root.folders == complete.root.folders, "live and complete scans match")
        let several = Scanner([base + "/photos", base + "/docs"]), both = several.start(logical: false), spaces = several.wait()
        several.advance(both, logical: false)
        check(!both.isReading && both.root.files == both.roots.reduce(0) { $0 + $1.files } && both.root.folders == both.roots.reduce(0) { $0 + $1.folders + 1 }, "live scan of several locations")
        several.finish(both, spaces, logical: false, free: false, unknown: false)
    }

    static func layouts(_ tree: FileTree) {
        var generator = SystemRandomNumberGenerator()
        for style in TreemapStyle.allCases {
            for count in [1, 2, 3, 4, 5, 17, 400] {
                let weights = (0..<count).map { _ in Int64.random(in: 1...1_000_000, using: &generator) }.sorted(by: >) + [0, 0]
                let bounds = PixelRect(left: 13, top: 7, right: 13 + 611, bottom: 7 + 377)
                let regions = TreemapLayout.arrange(weights, in: bounds, style: style)
                var pixels = [UInt8](repeating: 0, count: 611 * 377)
                for region in regions {
                    let rect = region.rect
                    if rect.isEmpty { continue }
                    check(rect.left >= 13 && rect.top >= 7 && rect.right <= bounds.right && rect.bottom <= bounds.bottom, "\(style) stays inside")
                    for y in rect.top..<rect.bottom { for x in rect.left..<rect.right { pixels[(y - 7) * 611 + x - 13] += 1 } }
                }
                check(pixels.allSatisfy { $0 == 1 }, "\(style) with \(count) items fills every pixel once")
                if count == 5 {
                    let total = Double(weights.reduce(0, +))
                    for (weight, region) in zip(weights, regions) {
                        let area = Double(region.rect.width * region.rect.height) / Double(611 * 377)
                        check(abs(area - Double(weight) / total) < 0.02, "\(style) keeps proportions")
                    }
                }
            }
        }
        for style in GraphStyle.allCases {
            let picture = GraphRenderer(tree: tree, root: tree.root, options: GraphOptions(style: style, frames: true, labels: true), width: 640, height: 400, scale: 2).draw()
            check(picture.image != nil, "\(style) draws")
            let nodes = picture.tiles.map(\.node) + picture.slices.map(\.node)
            check(nodes.contains { $0.name == "a.jpg" }, "\(style) shows files")
            let file = nodes.first { $0.name == "a.jpg" }!
            let box = picture.outline(of: file)!.boundingBox
            if style != .sunburst { check(picture.node(atX: box.midX, y: box.midY) === file, "\(style) finds the file under the pointer") }
        }
    }

    @MainActor static func welcome() {
        let suite = "MacDirStat.WelcomeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        check(Introduction.claim("1.2", in: defaults) == .welcome, "first scan window gets the welcome sheet")
        check(Introduction.claim("1.2", in: defaults) == nil, "another scan window skips the welcome sheet")
        check(Introduction.claim("1.2", in: UserDefaults(suiteName: suite)!) == nil, "welcome choice persists")
        check(Introduction.claim("1.2.1", in: defaults) == nil, "a small update has no introduction")

        func updated(from old: String?, to new: String) -> Introduction? {
            defaults.set(true, forKey: "hasSeenWelcome")
            defaults.set(old, forKey: "introducedVersion")
            let first = Introduction.claim(new, in: defaults)
            check(Introduction.claim(new, in: defaults) == nil, "an introduction appears once")
            return first
        }
        check(updated(from: nil, to: "1.2") == .news(since: "1.1"), "an update from before 1.2 shows what is new")
        check(updated(from: nil, to: "1.2.3") == .news(since: "1.1"), "skipping 1.2 itself still shows what is new")
        check(updated(from: "1.1.3", to: "1.2") == .news(since: "1.1.3"), "a large update shows what is new")
        check(updated(from: "1.1", to: "2.0") == .news(since: "1.1"), "a skipped large update is shown")
        check(updated(from: "1.2", to: "1.2.1") == nil && updated(from: "1.2.3", to: "1.2") == nil, "small and earlier versions show nothing")
        check(defaults.string(forKey: "introducedVersion") == "1.2.3", "going back keeps what was shown")
        check(News.large(from: "1.2", to: "2.0") && News.large(from: "1.9", to: "1.10") && !News.large(from: "1.1", to: "1.1.1") && !News.large(from: "2.0", to: "1.9"), "large updates")
        check(News.since("1.1", upTo: "1.1.9").isEmpty && News.since("1.2", upTo: "1.2").isEmpty, "only what this version has")
        check(News.since("1.2", upTo: "1.3").map(\.version) == ["1.3"] && News.since("1.1.3", upTo: "1.3").map(\.version) == ["1.3", "1.2"] && News.since("1.1", upTo: "1.2").map(\.version) == ["1.2"], "every skipped version, the newest first")
        check(updated(from: "1.2", to: "1.3") == .news(since: "1.2") && updated(from: "1.3", to: "1.3.1") == nil, "1.3 shows what is new")
        // A new large version needs an introduction.
        let newest = (try? String(contentsOfFile: "versions.md", encoding: .utf8))?.firstMatch(of: /(?m)^## ([0-9.]+)/).map { String($0.1) } ?? ""
        check(!newest.isEmpty && !News.large(from: News.all.last!.version, to: newest) && !News.older(newest, News.all.last!.version), "version \(newest) has an introduction")
        for news in News.all { check(Set(news.features.map(\.id)).count == news.features.count, "features of \(news.version) differ") }
    }

    // Icons that macOS 14 doesn't have would stay empty there, which the compiler doesn't notice.
    @MainActor static func olderVersions() {
        struct Availability: Decodable { let symbols: [String: String], year_to_release: [String: [String: String]] }
        let file = "/System/Library/CoreServices/CoreGlyphs.bundle/Contents/Resources/name_availability.plist"
        guard let data = FileManager.default.contents(atPath: file), let known = try? PropertyListDecoder().decode(Availability.self, from: data) else { return check(false, "list of icons") }
        func missing(_ name: String) -> Bool {
            guard let year = known.symbols[name], let version = known.year_to_release[year]?["macOS"] else { return false }
            return version.compare("14.0", options: .numeric) == .orderedDescending
        }
        check(missing("finder") && !missing("folder"), "icons of older versions")
        for folder in ["Sources", "Extensions"] {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [] where name.hasSuffix(".swift") && name != "Compatibility.swift" {
                let code = (try? String(contentsOfFile: "\(folder)/\(name)", encoding: .utf8)) ?? ""
                // "numbers" is a file extension here.
                for match in code.matches(of: /"([a-z0-9]+(?:\.[a-z0-9]+)*)"/) where match.1 != "numbers" { check(!missing(String(match.1)), "macOS 14 has no icon \(match.1), used in \(name)") }
            }
        }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText, .json]
        let picker = FormatPicker(panel: panel)
        check(picker.menuButton.numberOfItems == 2 && panel.allowedContentTypes == [.commaSeparatedText], "the first format is chosen")
        picker.menuButton.selectItem(at: 1)
        picker.choose()
        check(panel.allowedContentTypes == [.json], "the chosen format")
        picker.menuButton.selectItem(at: 0)
        picker.choose()
        check(panel.allowedContentTypes == [.commaSeparatedText], "back to the first format")
    }

    @MainActor static func recentScans() {
        let suite = "MacDirStat.RecentsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = ["/one"], pair = ["/one", "/two"], other = ["/other/one"]
        defaults.set([first, pair, other], forKey: "recents")
        let recent = Recents(defaults: defaults)
        recent.remove(pair)
        check(recent.scans == [first, other], "remove only the selected set of locations")
        check(Recents(defaults: defaults).scans == [first, other], "recent scan removal persists")
        recent.add(pair)
        recent.add(pair)
        check(recent.scans == [pair, first, other], "rescanning restores a single shortcut")
        for paths in [pair, first, other] { recent.remove(paths) }
        check(Recents(defaults: defaults).scans.isEmpty, "remove the last recent scan")
    }

    static func freshInstall(_ work: String) throws {
        let suite = "MacDirStat.InstallTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "hasSeenWelcome")
        defaults.set([["/example"]], forKey: "recents")
        let token = UUID().uuidString
        check(!FreshInstall.consumeApproval(token, defaults: defaults, domain: suite), "no reset without approval")
        FreshInstall.authorize(token, defaults: defaults)
        check(!FreshInstall.consumeApproval(nil, defaults: defaults, domain: suite), "ordinary launch cannot reset the app")
        check(!FreshInstall.consumeApproval(token, defaults: defaults, domain: suite), "expired approval is discarded")
        FreshInstall.authorize(token, defaults: defaults)
        check(FreshInstall.consumeApproval(token, defaults: defaults, domain: suite), "confirmed fresh install")
        check(!FreshInstall.consumeApproval(token, defaults: defaults, domain: suite), "reset runs only once")

        let library = URL(fileURLWithPath: work).appendingPathComponent("Library")
        let manager = FileManager.default
        let paths = ["Caches/" + suite, "Application Support/" + suite + "/History", "HTTPStorages/" + suite]
        for path in paths {
            let folder = library.appendingPathComponent(path)
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("saved".utf8).write(to: folder.appendingPathComponent("data"))
        }
        let report = library.appendingPathComponent("report.csv")
        let neighbor = library.appendingPathComponent("Caches/" + suite + ".other")
        for url in [report, neighbor] { try Data("keep".utf8).write(to: url) }
        try FreshInstall.clearData(in: library, defaults: defaults, domain: suite)
        check(paths.allSatisfy { !manager.fileExists(atPath: library.appendingPathComponent($0).path) }, "fresh install clears only app data")
        check([report, neighbor].allSatisfy { (try? Data(contentsOf: $0)) == Data("keep".utf8) }, "reports and other apps survive")
        check(!defaults.bool(forKey: "hasSeenWelcome") && defaults.array(forKey: "recents") == nil, "reset includes onboarding and preferences")
    }

    static func guidePlacement() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 870)
        let settings = CGRect(x: 350, y: 100, width: 740, height: 625)
        let left = GuidePlacement(screen: screen, settings: settings, height: 570)
        check(left.onLeft && left.frame.maxX == settings.minX - 12, "guide fits next to centered Settings")
        let moved = settings.offsetBy(dx: -320, dy: 90)
        let right = GuidePlacement(screen: screen, settings: moved, height: 570)
        check(!right.onLeft && right.frame.minX == moved.maxX + 12, "guide uses the other side near the left edge")
        // A standard Open sheet is wider than Settings but has less total area.
        let dialog = CGRect(x: 280, y: 190, width: 880, height: 448)
        func window(_ frame: CGRect, pid: pid_t = 42) -> [String: Any] {
            [kCGWindowOwnerPID as String: pid, kCGWindowLayer as String: 0,
             kCGWindowBounds as String: frame.dictionaryRepresentation]
        }
        let windows = [window(screen, pid: 7), window(dialog), window(settings)]
        let target = GuidePlacement.frontWindow(in: windows, pid: 42)
        check(target == dialog, "the frontmost Open dialog takes priority over its larger parent")
        let besideDialog = GuidePlacement(screen: screen, settings: target, height: 620)
        check(left.frame.intersects(dialog) && !besideDialog.frame.intersects(dialog), "guide clears the Open dialog")
        check(screen.contains(besideDialog.frame), "the guide fits in a narrow margin")
        check(GuidePlacement.frontWindow(in: [window(settings)], pid: 42) == settings, "follow Settings when the dialog closes")
        let other = CGRect(x: -1280, y: 900, width: 1280, height: 540)
        let bounds = CGRect(x: -1100, y: -640, width: 740, height: 625)
        let converted = GuidePlacement.settingsFrame(bounds, primaryHeight: 900)
        check(converted.minX == -1100 && converted.maxY == 1540, "Settings on a secondary display")
        for frame in [converted, nil] {
            let panel = GuidePlacement(screen: other, settings: frame, height: 570)
            check(other.contains(panel.frame), "guide stays visible on short displays and during launch")
        }
    }

    static func splitSizing() {
        let below = SplitSizing(vertical: true, length: 600)
        let collapsed = below.fraction(at: 600)
        check(collapsed == 1 && below.first(collapsed) + below.handle == 600, "graph collapses with handle visible")
        check(below.first(below.fraction(at: 530)) == 530, "dragging up from the bottom reopens the graph")
        check(below.first(0) == 130, "list stays usable")
        let beside = SplitSizing(vertical: false, length: 900)
        check(beside.first(1) == beside.available - 220, "side-by-side minimum is unchanged")
    }

    static func deviceScan(_ work: String) throws {
        let device = MTPDevice(id: "test", name: "Phone")
        let stores = [MTPStorage(id: 1, name: "Internal"), MTPStorage(id: 2, name: "Card")]
        let items: [UInt32: MTPItem] = [
            1: MTPItem(name: "DCIM", folder: true),
            2: MTPItem(name: "Photo.JPG", folder: false, size: 600, modified: 1700000000),
            3: MTPItem(name: "film.mp4", folder: false, size: 5_000_000_000),
            4: MTPItem(name: "skip.tmp", folder: false, size: 60),
            5: MTPItem(name: ".hidden", folder: false, size: 40),
            6: MTPItem(name: "tiny", folder: false, size: 5)
        ]
        let tree = try device.build(stores, options: ScanOptions(skipHidden: true, minimumSize: 10, excluded: ["*.tmp"]),
                                    progress: TaskProgress()) { storage, folder in
            if storage == 2 { return [3] }
            return folder == UInt32.max ? [1, 4, 5, 6] : [2]
        } metadata: { items[$0] }
        let path = "mtp://Phone/Internal/DCIM/Photo.JPG"
        check(!tree.isLocal && tree.isRemote && !tree.incomplete, "MTP scans stay read-only")
        check(tree.root.files == 2 && tree.used(true) == 5_000_000_600, "multiple stores, filters and 64-bit MTP sizes")
        check(tree.find(path)?.modified == 1700000000 && tree.types.count == 2, "MTP hierarchy and file types")
        for type in ["csv", "json"] {
            let url = URL(fileURLWithPath: work + "/device." + type)
            try Reports.save(tree, to: url)
            let copy = try Reports.load(url, logical: false, free: false, unknown: false)
            check(copy.isRemote && !copy.isLocal && copy.find(path)?.logical == 600, "MTP report round trip")
        }
        let partial = try device.build(stores, options: ScanOptions(), progress: TaskProgress()) { storage, _ in
            if storage == 2 { throw AppError("disconnected") }
            return [1, 9]
        } metadata: { items[$0] }
        check(partial.incomplete && partial.unreadable == 1, "cycles, missing metadata and disconnected storage are flagged")
        let cancelled = TaskProgress()
        cancelled.cancel()
        do {
            _ = try device.build(stores, options: ScanOptions(), progress: cancelled, children: { _, _ in [] }, metadata: { _ in nil })
            check(false, "device scan should cancel")
        } catch is CancellationError {}
    }

    static func hashes(_ work: String) throws {
        let base = work + "/hashes"
        for name in ["a", "b", "c"] { try write(base + "/" + name, 240_000) }
        let file = try FileHandle(forWritingTo: URL(fileURLWithPath: base + "/c"))
        try file.seek(toOffset: 220_000)
        try file.write(contentsOf: Data([0, 0]))
        try file.close()
        for name in ["d", "e"] { try write(base + "/" + name, 300) }
        let tree = scan(base)
        for (algorithm, bits) in [(DuplicateHash.sha256, 256), (.sha384, 384), (.sha512, 512)] {
            let groups = Duplicates.find(in: tree.root, minimum: 1, algorithm: algorithm, progress: TaskProgress())
            check(groups.count == 2 && groups.allSatisfy { $0.files.count == 2 }, "full comparison past the common prefix")
            for group in groups {
                let expected = shell("shasum -a \(bits) \"$1\" | cut -d ' ' -f1", group.files[0].path)
                check(group.algorithm == algorithm && group.hash == expected, "correct digest for \(algorithm)")
            }
            let url = URL(fileURLWithPath: work + "/groups.csv")
            try Reports.save(groups, to: url)
            let report = try String(contentsOf: url, encoding: .utf8)
            check(report.hasPrefix("\"\(algorithm.rawValue)\""), "report names the selected algorithm")
        }
    }

    static func analysis(_ tree: FileTree, _ base: String) {
        let groups = Duplicates.find(in: tree.root, minimum: 1, progress: TaskProgress())
        check(groups.count == 1 && Set(groups[0].files.map(\.name)) == ["a.jpg", "copy of a.jpg"], "duplicates compare contents")
        check(groups.first?.reclaimable == groups.first?.files[0].physical, "reclaimable space")
        func search(_ query: SearchQuery) -> [String] { (try? query.run(in: tree.root, logical: false, progress: TaskProgress()))?.map(\.name) ?? ["error"] }
        check(Set(search(SearchQuery(text: "JPG", target: .files))) == ["a.jpg", "copy of a.jpg", "other.jpg", "linked.jpg"], "search ignores case")
        check(search(SearchQuery(text: "JPG", caseSensitive: true)).isEmpty, "case-sensitive search")
        check(search(SearchQuery(text: "日本")).count == 1, "unicode search")
        check(search(SearchQuery(text: "file.*", mode: .wildcard)).count == 1, "wildcards")
        check(search(SearchQuery(text: "^(a|other)\\.jpg$", mode: .regex)).count == 2, "regular expressions")
        check(search(SearchQuery(text: "[", mode: .regex)) == ["error"], "invalid expressions fail")
        check(search(SearchQuery(text: "still", target: .folders)) == ["still"], "folders")
        check(search(SearchQuery(text: "deep/er", target: .files, wholePath: true)) == ["file.tar.gz"], "whole paths")
        check(search(SearchQuery(target: .files, minimum: 200_000)).count == 3, "minimum size")
        let findings = Permissions.find(in: tree.root, progress: TaskProgress())
        check(Set(findings.map(\.name)) == ["locked", "file.tar.gz"], "permission findings")
        check(Permissions.text(tree.find(base + "/docs/deep/er/still/file.tar.gz")!) == "-rw-rw-rw-", "permission text")
    }

    static func reports(_ tree: FileTree, _ work: String) throws {
        // Which of two hard links counts can depend on the order, so compare without the second one.
        tree.remove([tree.find(work + "/scan/docs/linked.jpg")!])
        tree.recompute(logical: false, free: false, unknown: false)
        func lines(_ tree: FileTree) -> [String] {
            var result = [String]()
            tree.root.visit { result.append("\($0.path)|\($0.logical)|\($0.physical)|\($0.modified)|\($0.files)|\($0.folders)|\($0.owner)|\($0.mode & 0o7777)|\($0.kind)") }
            return result.sorted()
        }
        for name in ["report.csv", "report.json"] {
            let url = URL(fileURLWithPath: work + "/" + name)
            try Reports.save(tree, to: url)
            let copy = try Reports.load(url, logical: false, free: false, unknown: false)
            let (left, right) = (lines(copy), lines(tree))
            check(left == right, "\(name) keeps the scan: \(zip(left, right).first { $0 != $1 }.map { "\($0)" } ?? "count")")
            check(copy.unreadable == tree.unreadable && copy.imported, "\(name) keeps unreadable folders")
        }
        let several = Scanner([work + "/scan/photos", work + "/scan/docs/deep"]).run()
        let url = URL(fileURLWithPath: work + "/several.csv")
        try Reports.save(several, to: url)
        check(try lines(Reports.load(url, logical: false, free: false, unknown: false)) == lines(several), "reports with several locations")
        try Data("Hello,World\n1,2\n".utf8).write(to: url)
        check((try? Reports.load(url, logical: false, free: false, unknown: false)) == nil, "other CSV files are rejected")
        let windows = """
        Name,Files,Folders,Logical Size,Physical Size,Attributes,Last Change,WinDirStat Attributes,Index,Owner\r
        "C:\\",2,1,300,8192,,2026-01-02T03:04:05Z,0x10000002,0x0000000000000000,""\r
        "C:\\Users",1,0,100,4096,"",2026-01-02T03:04:05Z,0x00000004,0x0000000000000001,""\r
        "C:\\Users\\a.txt",0,0,100,4096,"A",2026-01-02T03:04:05Z,0x00000008,0x0000000000000002,""\r
        "C:\\b.txt",0,0,200,4096,"A",2026-01-02T03:04:05Z,0x00000008,0x0000000000000003,""\r
        """
        try Data(windows.utf8).write(to: url)
        let imported = try Reports.load(url, logical: false, free: false, unknown: false)
        check(imported.root.files == 2 && imported.root.folders == 1 && imported.root.physical == 8192 && imported.root.logical == 300, "Windows reports")
        let volume = Node.make("/", .volume)
        volume.flags = .root
        let file = Node.make("a.txt", .file)
        (file.parent, file.physical, file.logical) = (volume, 100, 100)
        volume.children = [file]
        let disk = FileTree(root: volume, spaces: [ObjectIdentifier(volume): VolumeSpace(total: 1000, free: 300)])
        disk.recompute(logical: false, free: true, unknown: true)
        check(volume.physical == 1000 && disk.used(false) == 100 && volume.children.map(\.physical) == [600, 300, 100], "free and unknown space")
        try Reports.save(disk, to: url)
        let again = try Reports.load(url, logical: false, free: true, unknown: true)
        check(again.root.physical == 1000 && again.root.children.map(\.kind) == [.unknown, .free, .file], "reports keep free space")
    }

    static func changes(_ base: String) {
        let tree = scan(base)
        let counted = [tree.find(base + "/docs/linked.jpg")!, tree.find(base + "/photos/other.jpg")!].first { $0.physical > 0 }!
        let before = tree.root.physical
        tree.remove([counted])
        tree.recompute(logical: false, free: false, unknown: false)
        check(tree.root.physical == before && !counted.isAlive, "the other hard link counts after a removal")
        try! write(base + "/docs/new.zip", 50_000)
        let docs = tree.find(base + "/docs")!
        let fresh = tree.replace(docs, with: scan(base + "/docs"))
        tree.recompute(logical: false, free: false, unknown: false)
        check(fresh.path == base + "/docs" && !docs.isAlive && tree.find(base + "/docs/new.zip")?.parent === fresh, "refresh keeps paths")
        check(tree.types.contains { $0.name == "zip" && $0.files == 1 }, "refresh adds file types")
        for path in [base, base + "/docs", base + "/photos"] {
            // A folder that opens in a tab of its own looks like a new scan of it.
            let part = tree.part(tree.find(path)!), again = scan(path)
            part.recompute(logical: false, free: false, unknown: false)
            func rows(_ tree: FileTree) -> [String] { var rows = [String](); tree.root.visit { rows.append("\($0.path) \($0.logical) \($0.files) \($0.folders) \($0.modified) \($0.mode) \($0.flags.subtracting(.sharedLink).rawValue)") }; return rows.sorted() }
            func types(_ tree: FileTree) -> [String] { tree.types.map { "\($0.name) \($0.files) \($0.logical)" }.sorted() }
            // Either of two hard links can be the one that counts.
            let odd = Array(Set(rows(part)).symmetricDifference(rows(again)))
            check(odd.isEmpty && types(part) == types(again) && part.root.physical == again.root.physical, "\(path) as a part is like a scan: \(odd.prefix(4))")
            check(part.root !== tree.find(path) && part.roots.map(\.name) == [path] && part.scanned == tree.scanned, "the part is a copy")
        }
        // Folders that are read again fill up like in a new scan, and go back when that is cancelled.
        func state(_ tree: FileTree) -> [String] {
            var rows = tree.types.map { "\($0.name) \($0.files) \($0.logical)" } + ["\(tree.root.physical) \(tree.unreadable)"]
            tree.root.visit { rows.append("\($0.path) \($0.logical) \($0.files) \($0.folders) \($0.modified) \($0.mode)") }
            return rows.sorted()
        }
        for paths in [[base], [base + "/docs"], [base + "/docs", base + "/photos"]] {
            for keeping in [false, true] {
                let live = scan(base), before = state(live), nodes = paths.map { live.find($0)! }
                try! write(base + "/docs/later.new", 70_000)
                let scanner = Scanner(paths, part: true)
                scanner.start(live, again: nodes.map { node in var info = stat(); stat(node.path, &info); return (node: node, info: info) }, logical: false)
                check(live.isReading && nodes.allSatisfy { $0.children.isEmpty } && live.progress(live.root) == 0, "\(paths) start empty")
                let spaces = scanner.wait()
                scanner.advance(live, logical: false)
                check(!live.isReading && live.root.files == scan(base).root.files, "\(paths) fill up: \(live.progress(live.root) ?? 1)")
                scanner.finishAgain(live, spaces, keeping: keeping, logical: false, free: false, unknown: false)
                check(nodes.allSatisfy { $0.isAlive && live.find($0.path) === $0 }, "\(paths) stay the same items")
                let odd = Array(Set(state(live)).symmetricDifference(keeping ? state(scan(base)) : before))
                check(odd.isEmpty, "\(paths) again, kept: \(keeping): \(odd.prefix(4))")
                if paths == [base] {
                    _ = live.takeRemoved()
                    live.recompute(logical: false, free: false, unknown: false)
                    check(Array(Set(state(live)).symmetricDifference(keeping ? state(scan(base)) : before)).isEmpty, "the removed items aren't needed")
                }
                unlink(base + "/docs/later.new")
            }
        }
        let whole = tree.root.items, part = tree.part(tree.find(base + "/docs")!)
        part.remove([part.find(base + "/docs/new.zip")!])
        check(tree.root.items == whole && tree.find(base + "/docs/new.zip")?.isAlive == true, "changes in a part leave the scan alone")
        unlink(base + "/docs/new.zip")
    }

    static func cleanup(_ work: String) throws {
        let base = work + "/clean"
        for path in ["/", "/System/Library", "/usr/bin/ls", NSHomeDirectory(), "/Users", "/System/Volumes/Data/Users", NSHomeDirectory() + "/Documents", "/Applications"] {
            check(Cleanup.isProtected(path: path), "\(path) is protected")
        }
        check(!Cleanup.isProtected(path: NSHomeDirectory() + "/Documents/old") && !Cleanup.isProtected(path: "/usr/local/x") && !Cleanup.isProtected(path: "/Applications/A.app"), "user files are not protected")
        try write(base + "/one.bin", 400_000)
        try write(base + "/two.bin", 400_000)
        try write(base + "/three.bin", 400_000, 7)
        let two = base + "/two.bin"
        chmod(two, 0o640)
        var times = [timeval(tv_sec: 1_000_000_000, tv_usec: 0), timeval(tv_sec: 1_000_000_000, tv_usec: 0)]
        utimes(two, &times)
        setxattr(two, "test.tag", "x", 1, 0, 0)
        setxattr(base + "/one.bin", "test.source", "x", 1, 0, 0)
        try Cleanup.replaceWithClone(of: base + "/one.bin", at: two)
        var info = stat()
        stat(two, &info)
        check(info.st_mode & 0o777 == 0o640 && info.st_mtimespec.tv_sec == 1_000_000_000, "clones keep dates and permissions")
        check(getxattr(two, "test.tag", nil, 0, 0, 0) == 1 && getxattr(two, "test.source", nil, 0, 0, 0) < 0, "clones keep their own attributes")
        check(Duplicates.hash(two) == Duplicates.hash(base + "/one.bin"), "clones have the same contents")
        check(Duplicates.cloneID(two) != nil && Duplicates.cloneID(two) == Duplicates.cloneID(base + "/one.bin"), "clone IDs match")
        let group = Duplicates.find(in: scan(base).root, minimum: 1, progress: TaskProgress())
        check(group.count == 1 && group[0].reclaimable == 0, "existing clones free no space")
        check((try? Cleanup.replaceWithClone(of: base + "/three.bin", at: two)) == nil, "different files are never replaced")
        check(Duplicates.hash(two) == Duplicates.hash(base + "/one.bin"), "a refused replacement changes nothing")
        try FileManager.default.createDirectory(atPath: base + "/e/f/g", withIntermediateDirectories: true)
        try write(base + "/keep/file", 1)
        check(Cleanup.removeEmptyFolders(in: base) == [base + "/e/f/g", base + "/e/f", base + "/e"] && Cleanup.exists(base + "/keep/file"), "only empty folders are removed, deepest first")
        let odd = base + "/$(touch hacked) '\".txt"
        try write(odd, 10)
        let item = CustomCleanup(title: "Remove", command: "rm -- \"$1\"")
        try item.run(odd)
        check(!Cleanup.exists(odd) && !Cleanup.exists(base + "/hacked"), "custom cleanups treat names as text")
        check((try? CustomCleanup(command: "echo no >&2; exit 3").run(base)) == nil, "failed commands are reported")
        setxattr(base + "/one.bin", "com.apple.quarantine", "x", 1, 0, 0)
        check(Cleanup.removeQuarantine(base) == 1, "quarantine")
    }

    static func sharedStorage(_ work: String) throws {
        let base = work + "/clones"
        func random(_ size: Int) -> Data {
            var data = Data(count: size)
            data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, size) }
            return data
        }
        let size = 4 << 20, extra = 1 << 20
        for folder in ["/a", "/b"] { try FileManager.default.createDirectory(atPath: base + folder, withIntermediateDirectories: true) }
        try random(size).write(to: URL(fileURLWithPath: base + "/a/original"))
        for name in ["/a/copy", "/b/copy", "/b/changed"] { check(clonefile(base + "/a/original", base + name, 0) == 0, "clone") }
        // The last clone gets its own version of one quarter.
        let file = try FileHandle(forWritingTo: URL(fileURLWithPath: base + "/b/changed"))
        try file.seek(toOffset: UInt64(size - extra))
        try file.write(contentsOf: random(extra))
        try file.synchronize()
        try file.close()
        link(base + "/a/original", base + "/a/linked")
        let tree = scan(base)
        check(tree.root.physical == Int64(size + extra), "shared blocks count once: \(tree.root.physical)")
        check(tree.root.logical == Int64(size * 5), "file sizes stay complete")
        check(tree.root.children.reduce(0) { $0 + $1.physical } == tree.root.physical, "folders add up")
        for _ in 0..<3 { tree.recompute(logical: false, free: false, unknown: false) }
        check(tree.root.physical == Int64(size + extra), "totals are stable")
        tree.remove([tree.find(base + "/a")!])
        tree.recompute(logical: false, free: false, unknown: false)
        check(tree.root.physical == Int64(size + extra), "the remaining clones take over the shared blocks: \(tree.root.physical)")
        tree.remove([tree.find(base + "/b/copy")!])
        tree.recompute(logical: false, free: false, unknown: false)
        check(tree.root.physical == Int64(size), "a last clone counts fully")
        let whole = scan(base)
        _ = whole.replace(whole.find(base + "/b")!, with: scan(base + "/b"))
        whole.recompute(logical: false, free: false, unknown: false)
        check(whole.root.physical == Int64(size + extra), "a refreshed folder shares blocks with the rest")
        let groups = Duplicates.find(in: whole.root, minimum: 1, progress: TaskProgress())
        check(groups.count == 1 && groups[0].reclaimable == 0, "clones free no space")
        try Data(contentsOf: URL(fileURLWithPath: base + "/b/copy")).write(to: URL(fileURLWithPath: base + "/b/real copy"))
        let more = Duplicates.find(in: scan(base).root, minimum: 1, progress: TaskProgress())
        check(more.count == 1 && more[0].reclaimable == Int64(size), "a real copy of a clone frees its size: \(more.map(\.reclaimable))")
    }

    // Only ever deletes files that it made inside the temporary folder.
    static func deletion(_ work: String) throws {
        let base = work + "/delete", outside = work + "/outside"
        try write(outside + "/keep", 10)
        for folder in 0..<20 { for file in 0..<50 { try write(base + "/big/\(folder)/\(file)", 5) } }
        symlink(outside, base + "/big/link")
        func job(_ path: String) -> DeletionJob {
            precondition(path.hasPrefix(work + "/"))
            return DeletionJob(path, .delete, DeletionJob.Identity(path))
        }
        let big = job(base + "/big")
        check(big.run() == .done && !Cleanup.exists(base + "/big"), "a folder is deleted")
        check(big.removed == 1022, "every item is counted: \(big.removed)")
        check(Cleanup.exists(outside + "/keep"), "symbolic links are not followed")
        try write(base + "/x/one", 5)
        let cancelled = job(base + "/x")
        cancelled.cancel()
        check(cancelled.run() == .stopped && Cleanup.exists(base + "/x/one"), "a stopped deletion leaves the item")
        for file in 0..<20_000 { FileManager.default.createFile(atPath: base + "/x/\(file)", contents: nil) }
        let partial = job(base + "/x")
        DispatchQueue.global().async { while partial.removed < 100 {}; partial.cancel() }
        check(partial.run() == .stopped && Cleanup.exists(base + "/x") && partial.removed < 20_000, "a deletion stops halfway: \(partial.removed)")
        let replaced = job(base + "/x")
        rename(base + "/x", base + "/old")
        try write(base + "/x/new", 5)
        if case .failed = replaced.run() { check(Cleanup.exists(base + "/x/new"), "an item at the same path is kept") } else { check(false, "replaced items are refused") }
        check(job(base + "/old").run() == .done, "the rest is deleted")
        try write(base + "/locked/a", 5)
        try write(base + "/locked/b", 5)
        chflags(base + "/locked/a", UInt32(UF_IMMUTABLE))
        if case .failed(let message) = job(base + "/locked").run() { check(message.contains("a”") && !Cleanup.exists(base + "/locked/b"), "locked files are reported: \(message)") } else { check(false, "locked files fail") }
        chflags(base + "/locked/a", 0)
        check(job(base + "/missing").run() == .done, "missing items count as deleted")
    }

    static func history(_ work: String) throws {
        History.folder = URL(fileURLWithPath: work + "/history")
        let base = work + "/compare"
        try write(base + "/same/large", 3_000_000)
        try write(base + "/grows/deep/log", 2_000_000)
        try write(base + "/gone/old\nname\\n", 2_500_000)
        try write(base + "/small/tiny", 5000)
        let first = scan(base)
        func save(_ tree: FileTree) throws { try History.save(History.rows(tree), paths: [base], date: Date(), size: tree.root.physical, items: tree.root.items) }
        try save(first)
        let report = work + "/before.csv"
        try Reports.save(first, to: URL(fileURLWithPath: report))
        try write(base + "/grows/deep/log", 9_000_000)
        try write(base + "/new/file", 4_000_000)
        try write(base + "/small/tiny", 50_000)
        try FileManager.default.removeItem(atPath: base + "/gone")
        let second = scan(base)
        let entries = History.entries([base])
        check(entries.count == 1 && entries[0].size == first.root.physical, "a scan is kept")
        let old = try History.load(entries[0])
        check(old.root.physical == first.root.physical && old.find(base + "/gone/old\nname\\n") != nil && old.find(base + "/small") == nil, "a kept scan has its large items")
        func names(_ item: Difference) -> [String] { (item.children ?? []).map { "\($0.name) \($0.status)" } }
        let short = Comparison.run(old, second, logical: true, progress: TaskProgress())
        check(short.count == 1 && names(short[0]) == ["grows changed", "new added", "gone removed"], "large changes: \(short.map(names))")
        check(short.first?.change == second.root.logical - first.root.logical, "the change of a folder is complete")
        let full = Comparison.run(try Reports.load(URL(fileURLWithPath: report), logical: true, free: false, unknown: false), second, logical: true, progress: TaskProgress())
        check(names(full[0]) == ["grows changed", "new added", "gone removed", "small changed"], "a report also shows small changes: \(names(full[0]))")
        check(Comparison.run(second, second, logical: false, progress: TaskProgress()).isEmpty, "equal scans have no differences")
        check(Comparison.growth(short, limit: 5_000_000).map(\.path) == [base + "/grows/deep"], "growth names the deepest folder")
        check(Comparison.growth(short, limit: 50_000_000).isEmpty, "little growth is ignored")
        let day = 86_400.0, now = Date()
        let many = (0..<60).map { History.Entry(id: UUID(), date: now.addingTimeInterval(-Double($0) * day / 4), paths: ["/a"], size: 0, items: 0) }
        let kept = History.keep(many)
        check(kept.count <= History.limit && kept.count >= 15 && kept.contains(many[4]), "old scans are thinned out: \(kept.count)")
        History.clear()
        check(try History.entries().isEmpty && FileManager.default.contentsOfDirectory(atPath: work + "/history").isEmpty, "the history can be cleared")
    }

    static func unused(_ work: String) throws {
        let home = work + "/home"
        let paths = ["Movies/old.mov", "Movies/new.mov", "Movies/small.mov", "Library/Caches/old.db", "Apps/Old.app/Contents/binary"]
        for path in paths { try write(home + "/" + path, path.contains("small") ? 5000 : 2_000_000) }
        // Setting a date before the creation date also moves that date back.
        for path in paths where !path.contains("new") {
            var times = [timeval(tv_sec: 1_500_000_000, tv_usec: 0), timeval(tv_sec: 1_500_000_000, tv_usec: 0)]
            utimes(home + "/" + path, &times)
        }
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_500_000_000), .creationDate: Date(timeIntervalSince1970: 1_500_000_000)], ofItemAtPath: home + "/Apps/Old.app")
        let tree = scan(home)
        let found = Unused.find(in: tree.root, minimum: 1_000_000, before: Date(timeIntervalSince1970: 1_600_000_000), home: home, progress: TaskProgress())
        // A package is judged by its folder, which macOS just read.
        check(found.contains { $0.node.name == "old.mov" } && !found.contains { ["new.mov", "small.mov", "old.db", "binary"].contains($0.node.name) }, "only large old files: \(found.map(\.node.name))")
    }

    static func schedule() {
        let now = Date(), day = 86_400.0
        check(!Schedule.isDue(.off, last: nil) && Schedule.isDue(.daily, last: nil), "the first scheduled scan starts right away")
        check(!Schedule.isDue(.daily, last: now - day / 2, now: now) && Schedule.isDue(.daily, last: now - day, now: now), "daily scans")
        check(!Schedule.isDue(.weekly, last: now - 6 * day, now: now) && Schedule.isDue(.weekly, last: now - 7 * day, now: now), "weekly scans")
        check(!Schedule.isDue(.monthly, last: now - 29 * day, now: now) && Schedule.isDue(.monthly, last: now - 30 * day, now: now), "monthly scans")
        check(Schedule.isDue(.weekly, last: now + day, now: now), "a clock that was wrong doesn’t stop the schedule")
        func disk(_ free: Int64) -> [Disk] { [Disk(path: "/", name: "Disk", total: 100, free: free)] }
        var state = Schedule.almostFull(disk(9), percent: 10, warned: [])
        check(state.new.count == 1, "a full disk gives a warning")
        state = Schedule.almostFull(disk(8), percent: 10, warned: state.warned)
        check(state.new.isEmpty, "one warning is enough")
        state = Schedule.almostFull(disk(11), percent: 10, warned: state.warned)
        state = Schedule.almostFull(disk(9), percent: 10, warned: state.warned)
        check(state.new.isEmpty, "going around the limit doesn’t warn again")
        state = Schedule.almostFull(disk(20), percent: 10, warned: state.warned)
        check(Schedule.almostFull(disk(9), percent: 10, warned: state.warned).new.count == 1, "a disk that had space again warns again")
        check(Schedule.almostFull(disk(1), percent: 0, warned: ["/"]).new.isEmpty, "warnings can be off")
        let disks = Disk.all()
        check(disks.first?.path == "/" && disks.allSatisfy { $0.total >= $0.free && $0.free >= 0 && !$0.name.isEmpty }, "disks: \(disks)")
    }

    static func leftovers(_ work: String) throws {
        check(Leftovers.identifier("com.example.Editor.plist") == "com.example.Editor", "preferences have an identifier")
        check(Leftovers.identifier("AB12CD34EF.com.example.shared") == "com.example.shared" && Leftovers.identifier("group.com.example.x") == "com.example.x", "shared containers have an identifier")
        for name in ["com.apple.Safari", "group.com.apple.notes", "Code", "Google", "org.swift.swiftpm", "a.b"] { check(Leftovers.identifier(name) == nil, "\(name) isn’t from an app") }
        check(Leftovers.name("com.spotify.client") == "Spotify" && Leftovers.name("com.example.Editor") == "Editor", "apps get a readable name")
        let home = work + "/leftovers", library = home + "/Library/"
        try write(library + "Application Support/com.gone.Editor/data", 20_000)
        try write(library + "Application Support/Editor/more", 30_000)
        try write(library + "Preferences/com.gone.Editor.plist", 100)
        try write(library + "Containers/com.gone.Editor.Helper/x", 100)
        try write(library + "Caches/com.here.App/x", 100)
        try write(library + "Containers/com.here.App.Widget/x", 100)
        try write(library + "Group Containers/AB12CD34EF.com.here/x", 100)
        try write(library + "Caches/com.here.Other/x", 100)
        try write(library + "Application Support/Other/x", 100)
        try write(library + "Caches/com.registered.App/x", 100)
        let list = Leftovers.find(home: home, installed: ["com.here.app"], isKnown: { $0 == "com.registered.App" }, progress: TaskProgress())
        check(list.allSatisfy(\.recent), "new files may still be in use")
        let later = Leftovers.find(home: home, installed: ["com.here.app"], isKnown: { $0 == "com.registered.App" }, now: Date(timeIntervalSinceNow: 40 * 86_400), progress: TaskProgress())
        check(later.map(\.uncertain) == [false, true] && later[0].id == "com.gone.Editor", "old files of unknown developers come first")
        check(Leftovers.name("io.branch.network.cache") == "Branch", "general words aren’t the name of an app")
        check(Set(list.map(\.id)) == ["com.gone.Editor", "com.here.Other"], "leftovers: \(list.map(\.id))")
        check(list[0].items.count == 4 && !list[0].shared && list[0].size >= 50_000, "all parts of an app are together: \(list[0].items.map(\.path))")
        check(list[1].shared && list[1].items.count == 1, "files of a developer with other apps are marked")
    }

    static func reclaim(_ work: String) throws {
        let base = work + "/reclaim", size = 4 << 20
        try write(base + "/original", size)
        for name in ["one", "two", "changed"] { clonefile(base + "/original", base + "/" + name, 0) }
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: base + "/changed"))
        try handle.write(contentsOf: Data([1, 2, 3]))
        try handle.close()
        try write(base + "/linked", size, 7)
        link(base + "/linked", base + "/link")
        try write(base + "/alone", size, 8)
        sync()
        func freed(_ names: String..., outside: Reclaim.Outside = .init([])) -> Int64 { Reclaim.measure(names.map { base + "/" + $0 }, outside: outside)!.freed }
        check(freed("alone") == Int64(size), "a normal file frees its size: \(freed("alone"))")
        check(freed("one") < 100_000, "a clone frees almost nothing: \(freed("one"))")
        check(freed("one", "two") < 100_000, "clones free nothing while one is left")
        check(freed("link") == 0 && freed("link", "linked") == Int64(size), "hard links free their size together")
        let tree = scan(base)
        let changed = Reclaim.Outside([tree.blocks[ObjectIdentifier(tree.find(base + "/changed")!)]!])
        let left = freed("original", "one", "two", outside: changed)
        check(left > 0 && left < 1_000_000, "a changed copy keeps the shared part: \(left)")
        try FileManager.default.removeItem(atPath: base + "/changed")
        sync()
        check(freed("original", "one", "two") == Int64(size), "the last clone frees the storage once: \(freed("original", "one", "two"))")
        let all = Reclaim.measure([base])!
        check(all.freed == Int64(3 * size) && all.used == all.freed, "a folder frees all of its files: \(all)")
        check(Reclaim.measure([base], isCancelled: { true }) == nil, "measuring can stop")
    }

    static func wait<T>(_ work: @escaping () async throws -> T) -> Result<T, Error> {
        let done = DispatchSemaphore(value: 0), box = UncheckedResult<T>()
        Task.detached {
            do { box.value = .success(try await work()) } catch { box.value = .failure(error) }
            done.signal()
        }
        done.wait()
        return box.value!
    }

    static func cloud() throws {
        // An example from the documentation of AWS.
        let example = CloudCredentials(user: "AKIAIOSFODNN7EXAMPLE", secret: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY")
        let signed = try CloudScanner.signS3("https://examplebucket.s3.amazonaws.com", path: "/", query: "max-keys=2&prefix=J", region: "us-east-1", example, date: Date(timeIntervalSince1970: 1_369_353_600))
        check(signed.value(forHTTPHeaderField: "Authorization")!.hasSuffix("Signature=34b48302e7b5fa45bde8084f4b7868a86f0a534bc59db6670ed5711ef69dc6f7"), "the S3 signature is right")

        for host in ["localhost", "192.168.1.5", "10.0.0.1", "nas", "nas.local", "172.20.1.1"] { check(CloudTarget.isLocal(host), "\(host) is local") }
        for host in ["example.com", "8.8.8.8", "172.32.1.1", "192.168.1.5.example.com", "10.example.com"] { check(!CloudTarget.isLocal(host), "\(host) is not local") }
        check((try? CloudTarget(service: .webdav, endpoint: "http://example.com").checked()) == nil, "passwords are not sent without encryption")
        check((try? CloudTarget(service: .webdav, endpoint: "https://me:secret@example.com").checked()) == nil, "an address can’t hold a password")
        let split = try CloudTarget(service: .webdav, endpoint: "https://example.com/dav/my%20files/").checked()
        check(split.endpoint == "https://example.com" && split.prefix == "dav/my files", "a WebDAV address can include a folder: \(split)")

        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", "Tests/cloud_server.py"]
        (process.standardInput, process.standardOutput) = (input, output)
        try process.run()
        defer { try? input.fileHandleForWriting.close(); process.waitUntilExit() }
        let port = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let server = "http://127.0.0.1:" + port
        func list(_ target: CloudTarget, _ credentials: CloudCredentials, _ options: ScanOptions = ScanOptions()) throws -> FileTree {
            let target = try target.checked()
            return try wait { try await CloudScanner(target, credentials, options: options, progress: TaskProgress()).scan() }.get()
        }
        func fails(_ target: CloudTarget, _ credentials: CloudCredentials, _ text: String) {
            do { _ = try list(target, credentials); check(false, "\(text) should fail") } catch { check(error.localizedDescription.contains(text), "\(text): \(error.localizedDescription)") }
        }
        let bucket = CloudTarget(service: .s3, endpoint: server + "/", region: "eu-west-1", bucket: "bucket"), keys = CloudCredentials(user: "id", secret: "secret/+", token: "session")
        let tree = try list(bucket, keys)
        check(tree.root.files == 5 && tree.root.folders == 6 && tree.root.logical == 1326, "S3 lists all pages: \(tree.root.files) \(tree.root.folders) \(tree.root.logical)")
        check(tree.find("s3://bucket/photos/a b+c.jpg")?.logical == 1000 && tree.find("s3://bucket/photos/é/日本 & co.txt")?.modified == 1_714_979_289, "S3 names and dates are right")
        check(tree.isRemote && !tree.isLocal && !tree.isDevice, "files on a server can’t be changed")
        let part = try list(CloudTarget(service: .s3, endpoint: server, region: "eu-west-1", bucket: "bucket", prefix: "/photos/"), keys, ScanOptions(excluded: ["*.jpg"]))
        check(part.root.files == 1 && part.find("s3://bucket/photos/é/日本 & co.txt") != nil, "S3 lists one folder and follows the scan settings")
        fails(bucket, CloudCredentials(user: "id", secret: "wrong"), "SignatureDoesNotMatch")
        fails(CloudTarget(service: .s3, endpoint: server, bucket: "missing"), keys, "NoSuchBucket")

        let container = CloudTarget(service: .azure, endpoint: server, account: "account", bucket: "container")
        let blobs = try list(container, CloudCredentials(secret: Data("test key".utf8).base64EncodedString()))
        check(blobs.root.files == 5 && blobs.root.logical == 1326 && blobs.find("azure://account/container/docs/x.pdf")?.modified == 1_714_979_289, "Azure lists all pages")
        check(try list(container, CloudCredentials(secret: "?sv=1&sig=a%2Bb")).root.files == 5, "Azure takes a shared access signature")
        fails(container, CloudCredentials(secret: "d3Jvbmc="), "AuthenticationFailed")

        let folder = CloudTarget(service: .webdav, endpoint: server + "/dav")
        let files = try list(folder, CloudCredentials(user: "me", secret: "pass"))
        check(files.root.files == 3 && files.root.logical == 1025 && files.find(server + "/dav/photos/é/日本 & co.txt")?.logical == 20, "WebDAV lists all folders: \(files.root.files) \(files.root.logical)")
        check(files.incomplete && files.find(server + "/dav/docs")?.flags.contains(.unreadable) == true, "a closed WebDAV folder is marked")
        fails(folder, CloudCredentials(user: "me", secret: "wrong"), "401")
    }

    // Draws every graph for a visual check.
    static func pictures(_ path: String, _ output: String) throws {
        let tree = scan(path)
        var jobs: [(String, GraphOptions)] = TreemapStyle.allCases.map { ($0.rawValue, GraphOptions(layout: $0)) }
        jobs += GraphPreset.allCases.map { ("Preset " + $0.rawValue, GraphOptions(look: $0.look, labels: true)) }
        jobs += [("Frames", GraphOptions(look: GraphPreset.calm.look, frames: true, labels: true)), ("Sunburst", GraphOptions(style: .sunburst, look: GraphPreset.calm.look)), ("Flame", GraphOptions(style: .flame, look: GraphPreset.calm.look))]
        for (name, options) in jobs {
            let start = Date()
            let image = GraphRenderer(tree: tree, root: tree.root, options: options, width: 2400, height: 1200, scale: 2).draw().image!
            print(name, String(format: "%.0f ms", Date().timeIntervalSince(start) * 1000))
            try NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: output + "/\(name).png"))
        }
    }
}

final class UncheckedResult<T>: @unchecked Sendable { var value: Result<T, Error>? }
