import AppKit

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
        let work = CommandLine.arguments[1]
        let base = work + "/scan"
        try files(base)
        let tree = scan(base)
        scanning(tree, base)
        layouts(tree)
        analysis(tree, base)
        try reports(tree, work)
        changes(base)
        try cleanup(work)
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
        let missing = scan(base + "/missing")
        check(missing.root.flags.contains(.unreadable), "missing folders")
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
        let ages = StorageAge(tree.root, days: [30, 90, 365], logical: false)
        check(ages.tiers[0].files == 10 && ages.tiers[0].bytes == tree.root.physical, "storage age")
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
        let volume = Node("/", .volume)
        volume.flags = .root
        let file = Node("a.txt", .file)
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
        check(try Cleanup.removeEmptyFolders(in: base) == 3 && Cleanup.exists(base + "/keep/file"), "only empty folders are removed")
        let odd = base + "/$(touch hacked) '\".txt"
        try write(odd, 10)
        let item = CustomCleanup(title: "Remove", command: "rm -- \"$1\"")
        try item.run(odd)
        check(!Cleanup.exists(odd) && !Cleanup.exists(base + "/hacked"), "custom cleanups treat names as text")
        check((try? CustomCleanup(command: "echo no >&2; exit 3").run(base)) == nil, "failed commands are reported")
        setxattr(base + "/one.bin", "com.apple.quarantine", "x", 1, 0, 0)
        check(Cleanup.removeQuarantine(base) == 1, "quarantine")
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
