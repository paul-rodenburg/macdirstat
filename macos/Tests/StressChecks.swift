import AppKit

// Tries to break the engine with damaged files, strange names, extreme numbers, hostile servers and folders that change during a scan.
// Every case runs in its own process, so a crash is one failure and can't hide the others.
// Only change or delete items inside the temporary folder of a case. Rules for real folders are only asked, never tried.
enum StressChecks {
    static let cases: [(name: String, run: (String) throws -> Void)] = [
        ("reports: own reports with odd names", oddReports), ("reports: extreme values", extremeReports), ("reports: random damage", damagedReports),
        ("reports: many rows", manyRows), ("reports: very deep folders", deepReport),
        ("history: odd names", oddHistory), ("history: damaged copies", damagedHistory), ("history: same names", sameNames),
        ("scan: very deep folders", deepFolders), ("scan: huge sparse files", sparseFiles), ("scan: folders that change", changingFolders),
        ("scan: refresh is like a new scan", refreshing), ("scan: pause, stop and continue", interruptions), ("scan: odd names", oddNames),
        ("disks: impossible sizes", impossibleDisks),
        ("layouts: random sizes", randomLayouts), ("graphs: extreme shapes", extremeGraphs),
        ("cloud: keys outside the folder", strangeKeys), ("cloud: random keys", randomKeys), ("cloud: strange answers", strangeAnswers), ("cloud: hostile servers", hostileServers),
        ("cleanup: protected folders", protectedFolders), ("cleanup: commands", commands), ("deletion: difficult items", difficultDeletions),
        ("device: strange answers", strangeDevice), ("search: strange patterns", strangeSearches), ("numbers: plurals and sizes", numbers)
    ]

    // The same numbers in every run, so a failure can be repeated.
    struct Random: RandomNumberGenerator {
        var state: UInt64
        init(_ seed: UInt64) { state = seed }
        mutating func next() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var value = state
            value = (value ^ (value >> 30)) &* 0xBF58476D1CE4E5B9
            value = (value ^ (value >> 27)) &* 0x94D049BB133111EB
            return value ^ (value >> 31)
        }
    }

    static func check(_ condition: Bool, _ message: String, line: Int = #line) { EngineChecks.check(condition, message, line: line) }

    static func runAll(_ work: String) -> Int {
        let lock = NSLock(), queue = OperationQueue()
        queue.maxConcurrentOperationCount = 5
        var failed = 0
        let only = ProcessInfo.processInfo.environment["ONLY"]
        for (index, item) in cases.enumerated() where only.map(item.name.contains) ?? true {
            queue.addOperation {
                let folder = work + "/case\(index)", output = work + "/case\(index).txt"
                try! FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
                FileManager.default.createFile(atPath: output, contents: nil)
                let process = Process(), handle = FileHandle(forWritingAtPath: output)!
                process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
                process.arguments = ["--case", String(index), folder]
                (process.standardOutput, process.standardError) = (handle, handle)
                let done = DispatchSemaphore(value: 0)
                process.terminationHandler = { _ in done.signal() }
                try! process.run()
                var problem = ""
                if done.wait(timeout: .now() + 90) == .timedOut { kill(process.processIdentifier, SIGKILL); done.wait(); problem = "never ended" }
                else if process.terminationReason == .uncaughtSignal { problem = "crashed with signal \(process.terminationStatus)" }
                else if process.terminationStatus != 0 { problem = "failed" }
                guard !problem.isEmpty else { return }
                let text = (try? String(contentsOfFile: output, encoding: .utf8)) ?? ""
                lock.withLock { failed += 1; print("FAILED \(item.name): \(problem)\n" + text.split(separator: "\n").prefix(12).map { "    " + $0.prefix(600) }.joined(separator: "\n")) }
            }
        }
        queue.waitUntilAllOperationsAreFinished()
        return failed
    }

    static func runCase(_ index: Int, _ work: String) throws {
        setvbuf(stdout, nil, _IONBF, 0)
        try cases[index].run(work)
        exit(EngineChecks.failures == 0 ? 0 : 1)
    }

    // Threads of Swift's shared pool have this little stack.
    static func smallStack(_ body: @escaping () throws -> Void) {
        let done = DispatchSemaphore(value: 0)
        let thread = Thread {
            do { try body() } catch { check(false, "\(error)") }
            done.signal()
        }
        // Builds that check memory or threads need more room for the same work.
        thread.stackSize = (512 << 10) * (ProcessInfo.processInfo.environment["STACK"].flatMap { Int($0) } ?? 1)
        thread.start()
        done.wait()
    }

    // Totals, order and parents have to fit together after every change.
    static func consistent(_ tree: FileTree, _ text: String, line: Int = #line) {
        var wrong = [String]()
        func visit(_ node: Node) {
            if node.isLeaf { if node.physical < 0 || node.logical < 0 { wrong.append("negative \(node.path)") }; return }
            for child in node.children { if child.parent !== node { wrong.append("parent of \(child.name)") }; visit(child) }
            if node.physical != node.children.reduce(0, { $0 + $1.physical }) { wrong.append("size on disk of \(node.path)") }
            if node.logical != node.children.reduce(0, { $0 + $1.logical }) { wrong.append("size of \(node.path)") }
            if Int(node.files) != node.children.reduce(0, { $0 + ($1.isLeaf ? 1 : Int($1.files)) }) { wrong.append("files in \(node.path)") }
            if Int(node.folders) != node.children.reduce(0, { $0 + ($1.isLeaf ? 0 : Int($1.folders) + 1) }) { wrong.append("folders in \(node.path)") }
            let sizes = node.children.map { $0.size(tree.useLogical) }
            if zip(sizes, sizes.dropFirst()).contains(where: { $0 < $1 }) { wrong.append("order in \(node.path)") }
        }
        withLargeStack { visit(tree.root) }
        check(wrong.isEmpty, "\(text): \(wrong.prefix(3))", line: line)
        check(tree.types.reduce(0) { $0 + $1.files } == Int(tree.root.files), "\(text): file types", line: line)
    }

    // Names that macOS allows but that programs often get wrong.
    static let odd = ["Icon\r", "\u{301}accent first", "\u{200D}joiner", "two\r\nlines", "back\\slash\\n", "tab\there", "quote\"\",", " space ", "...", "-rf", "~", "%s%n%@", "👩‍👩‍👧‍👦.é.JPG", "a:b", "\u{202E}gpj.exe", "star*[x]?", "ends with\\", "\n", "\u{FEFF}bom"]

    // MARK: Reports

    static func names(_ tree: FileTree) -> Set<[UInt8]> { var all = Set<[UInt8]>(); tree.root.visit { all.insert(Array($0.path.utf8)) }; return all }
    static func difference(_ first: FileTree, _ second: FileTree) -> [String] { names(first).symmetricDifference(names(second)).prefix(4).map { String(decoding: $0, as: UTF8.self).debugDescription } }

    static func oddReports(_ work: String) throws {
        let base = work + "/files"
        for (index, name) in odd.enumerated() {
            try EngineChecks.write(base + "/" + name + "/inside " + name, 100 + index)
            try EngineChecks.write(base + "/f" + name, 10)
            try EngineChecks.write(base + "/deep/" + name + "/" + name, index)
        }
        let tree = EngineChecks.scan(base)
        check(tree.root.files == odd.count * 3, "\(tree.root.files) files")
        for type in ["csv", "json"] {
            let url = URL(fileURLWithPath: work + "/report." + type)
            try Reports.save(tree, to: url)
            do {
                let copy = try Reports.load(url, logical: false, free: false, unknown: false)
                check(names(copy) == names(tree), "\(type) keeps every name: \(difference(tree, copy))")
                check(copy.root.logical == tree.root.logical && copy.root.files == tree.root.files, "\(type) keeps the totals")
            } catch { check(false, "the app can’t open its own \(type): \(error.localizedDescription)") }
        }
    }

    static let header = Reports.columns.joined(separator: ",") + "\n"
    static func row(_ name: String, _ size: String = "1", bits: String = "0x00000008", mode: String = "-rw-r--r--", date: String = "2024-01-01T00:00:00Z", owner: String = "root") -> String {
        "\"\(name)\",0,0,\(size),\(size),\(mode),\(date),\(bits),0x0,\(owner)\n"
    }
    static let folder = "0x10000004", volume = "0x10000002"

    // Loading either works or throws an error that a person can read.
    @discardableResult
    static func open(_ text: String, _ work: String, type: String = "csv") throws -> FileTree? {
        let url = URL(fileURLWithPath: work + "/damaged." + type)
        try Data(text.utf8).write(to: url)
        guard let tree = try? Reports.load(url, logical: false, free: true, unknown: true) else { return nil }
        use(tree, work)
        return tree
    }

    // What the app does with a scan after opening it.
    static func use(_ tree: FileTree, _ work: String) {
        tree.recompute(logical: true, free: true, unknown: true)
        _ = (tree.used(true), tree.used(false), tree.largest(10), tree.root.path, tree.root.displayName)
        _ = Comparison.run(tree, tree, logical: false, progress: TaskProgress())
        _ = History.rows(tree)
        try? Reports.save(tree, to: URL(fileURLWithPath: work + "/again.csv"))
        _ = Permissions.find(in: tree.root, progress: TaskProgress())
        for style in GraphStyle.allCases { _ = GraphRenderer(tree: tree, root: tree.root, options: GraphOptions(style: style), width: 60, height: 40, scale: 1).draw() }
    }

    static func extremeReports(_ work: String) throws {
        let top = String(Int64.max)
        for mode in ["ééééé", "日本日x", "d🙂🙂x", "----------", "sssssssss", "-rwsrwsrwt", ""] {
            let tree = try open(header + row("/a", bits: folder) + row("/a/b", mode: mode), work)
            check(tree != nil, "permissions “\(mode)” are read")
        }
        try open(header + row("/a", bits: folder) + row("/a/b", top) + row("/a/c", top), work)
        try open(header + row("/a", bits: volume) + row("/a/<Free Space>", top, bits: "0x10") + row("/a/<Unknown>", top, bits: "0x20") + row("/a/c", top), work)
        try open(header + row("All", bits: "0x1") + row("/a", bits: volume) + row("/a/c", top) + row("/b", bits: volume) + row("/b/c", top), work)
        try open(header + row("/a", bits: folder) + row("/a/b", "-5"), work)
        for date in ["9999-12-31T23:59:59Z", "0000-00-00T00:00:00Z", "99999-01-01T00:00:00Z", "", "x"] { try open(header + row("/a", date: date), work) }
        try open(header + row("/a") + row("/a/b"), work)
        try open(header + row("/a", bits: folder) + row("/b"), work)
        try open(header + row("/a", bits: folder) + row("/a/"), work)
        try open(header + row("/", bits: volume) + row("/"), work)
        try open(header + row("\\", bits: volume) + row("\\\\", bits: folder), work)
        let windows = try open(header + row("C:\\", bits: volume) + row("C:\\x", bits: "0x4") + row("C:\\x\\y"), work)
        check(windows?.root.files == 1 && windows?.root.folders == 1, "reports from Windows open")
        for text in [header, "", "\"", "\n\n\n", ",,,\n", header + ",\n"] { try open(text, work) }
        for text in ["[]", "[{}]", "[1, null, \"x\"]", "[{\"Name\": null, \"Logical Size\": 1e300, \"Physical Size\": true, \"WinDirStat Attributes\": [1]}]", String(repeating: "[", count: 100_000)] { try open(text, work, type: "json") }

        // Dates of files on odd disks can be anything.
        let tree = FileTree(root: Node.make("/x", .folder))
        tree.root.flags = .root
        for date in [Int64.min, -1, 0, 253_402_300_800, 67_767_976_233_532_799, 67_768_036_191_676_799, .max] {
            let node = Node.make("\(date)", .file)
            (node.modified, node.parent) = (date, tree.root)
            tree.root.children.append(node)
        }
        try Reports.save(tree, to: URL(fileURLWithPath: work + "/dates.csv"))
        for node in tree.root.children { _ = Date(timeIntervalSince1970: TimeInterval(node.modified)).formatted(Localization.shared.state.dates) }
    }

    static func damagedReports(_ work: String) throws {
        let base = work + "/files"
        for index in 0..<12 { try EngineChecks.write(base + "/a\(index % 3)/b\(index).txt", 1000 * index) }
        let tree = EngineChecks.scan(base)
        var random = Random(1), opened = 0
        for type in ["csv", "json"] {
            let url = URL(fileURLWithPath: work + "/report." + type)
            try Reports.save(tree, to: url)
            let good = Array(try Data(contentsOf: url))
            for _ in 0..<1500 {
                var data = good
                for _ in 0..<Int.random(in: 1...4, using: &random) {
                    let place = Int.random(in: 0..<data.count, using: &random), length = min(data.count - place, Int.random(in: 1...40, using: &random))
                    switch Int.random(in: 0..<5, using: &random) {
                    case 0: data[place] = UInt8.random(in: 0...255, using: &random)
                    case 1: data.removeSubrange(place..<place + length)
                    case 2: data.insert(contentsOf: Array(data[place..<place + length]), at: Int.random(in: 0...data.count, using: &random))
                    case 3: data.insert(contentsOf: Array(["9223372036854775807", "-1", "é", "\"", ",", "\n", "\\", "/", "0x"].randomElement(using: &random)!.utf8), at: place)
                    default: data.removeLast(length)
                    }
                    if data.isEmpty { data = [0] }
                }
                let file = URL(fileURLWithPath: work + "/random." + type)
                try Data(data).write(to: file)
                if let copy = try? Reports.load(file, logical: false, free: true, unknown: true) {
                    opened += 1
                    _ = (copy.used(false), copy.root.path)
                    _ = GraphRenderer(tree: copy, root: copy.root, options: GraphOptions(), width: 50, height: 50, scale: 1).draw()
                }
            }
        }
        check(opened > 100, "some damaged reports still open: \(opened)")
    }

    static func manyRows(_ work: String) throws {
        var text = header + row("/a", bits: folder)
        for index in 0..<60_000 { text += row("/a/\(index)", owner: "nobody-\(index % 5)") }
        let url = URL(fileURLWithPath: work + "/many.csv")
        try Data(text.utf8).write(to: url)
        let start = Date()
        let tree = try Reports.load(url, logical: false, free: false, unknown: false)
        let time = Date().timeIntervalSince(start)
        check(tree.root.files == 60_000, "all rows are read")
        check(time < 5, "a large report opens quickly: \(time) s")
    }

    static func deepReport(_ work: String) throws {
        for depth in [400, 20_000] {
            var text = header, path = ""
            for _ in 0..<depth { path += "/d"; text += row(path, bits: "0x4") }
            text += row(path + "/file")
            smallStack { try open(text, work) }
        }
    }

    // MARK: History

    static func oddHistory(_ work: String) throws {
        History.folder = URL(fileURLWithPath: work + "/History")
        let root = Node.make("/x", .folder)
        root.flags = .root
        for name in odd {
            let folder = Node.make(name, .folder), file = Node.make("in " + name, .file)
            (folder.parent, file.parent) = (root, folder)
            (file.physical, file.logical) = (5_000_000, 5_000_000)
            folder.children = [file]
            root.children.append(folder)
        }
        let tree = FileTree(root: root)
        tree.recompute(logical: false, free: false, unknown: false)
        let entry = try History.save(History.rows(tree), paths: ["/x"], date: Date(), size: 1, items: 1)
        do {
            let copy = try History.load(entry)
            check(names(copy) == names(tree), "names in the history: \(difference(tree, copy))")
            check(Comparison.run(copy, tree, logical: false, progress: TaskProgress()).isEmpty, "a scan is the same as its copy")
        } catch { check(false, "the app can’t open its own copy: \(error.localizedDescription)") }
    }

    static func damagedHistory(_ work: String) throws {
        History.folder = URL(fileURLWithPath: work + "/History")
        func load(_ text: String) throws {
            guard let old = try? History.load(try History.save(text, paths: ["/x"], date: Date(), size: 1, items: 1)) else { return }
            _ = Comparison.run(old, old, logical: false, progress: TaskProgress())
            let empty = FileTree(root: Node.make("/x", .folder))
            _ = Comparison.run(old, empty, logical: false, progress: TaskProgress()).reduce(0) { $0 + $1.change }
            _ = Comparison.run(empty, old, logical: true, progress: TaskProgress())
        }
        let top = Int64.max, root = "0\t1\t5000000\t5000000\t0\t1\t1\t/x\n"
        for bad in ["", "\n", "x", "-1\t1\t1\t1\t1\t1\t1\t/x\n", root + "-1\t0\t1\t1\t1\t1\t1\ta\n", root + "9\t0\t1\t1\t1\t1\t1\ta\n", root + root, root + "1\t200\t1\t1\t1\t1\t1\ta\n",
                    root + "1\t0\t\(Int64.min)\t\(Int64.min)\t\(Int64.min)\t-5\t-5\ta\n", root + "1\t0\t5000000\t5000000\t0\t0\t0\tfile\n2\t0\t5000000\t5000000\t0\t0\t0\tinside a file\n",
                    root + "1\t4\t\(top)\t\(top)\t0\t0\t0\tf\n1\t5\t\(top)\t\(top)\t0\t0\t0\tu\n", "0\t3\t\(top)\t1\t1\t1\t1\t\n1\t1\t\(top)\t1\t1\t1\t1\t/x\n1\t1\t\(top)\t1\t1\t1\t1\t/y\n"] { try load(bad) }
        var random = Random(2)
        let good = Array((root + (1...6).map { "\($0)\t1\t5000000\t5000000\t0\t1\t1\tfolder \($0)\n" }.joined()).utf8)
        for _ in 0..<1500 {
            var data = good
            for _ in 0..<3 { data[Int.random(in: 0..<data.count, using: &random)] = Array("0123456789-\t\n\\".utf8).randomElement(using: &random)! }
            try load(String(decoding: data, as: UTF8.self))
        }
        smallStack { try load(root + (1...20_000).map { "\($0)\t1\t5000000\t5000000\t0\t1\t1\td\n" }.joined()) }
        for file in try FileManager.default.contentsOfDirectory(atPath: work + "/History") { try Data([1, 2, 3]).write(to: URL(fileURLWithPath: work + "/History/" + file)) }
        check(History.entries().isEmpty, "a damaged index counts as empty")
        try load(root)
        check(History.entries().count == 1, "the history works again after damage")
    }

    // Servers can have a file and a folder with the same name.
    static func sameNames(_ work: String) throws {
        func make(_ sizes: [Int64], folder: Int64) -> FileTree {
            let root = Node.make("s3://b", .volume)
            root.flags = .root
            for size in sizes { let node = Node.make("same", .file); (node.physical, node.logical, node.parent) = (size, size, root); root.children.append(node) }
            let inside = Node.make("same", .folder), file = Node.make("x", .file)
            (inside.parent, file.parent, file.physical, file.logical) = (root, inside, folder, folder)
            inside.children = [file]
            root.children.append(inside)
            let tree = FileTree(root: root)
            tree.recompute(logical: true, free: false, unknown: false)
            return tree
        }
        let same = Comparison.run(make([5, 7], folder: 6), make([5, 7], folder: 6), logical: true, progress: TaskProgress())
        check(same.isEmpty, "equal scans have no differences: \(same.first?.children?.map { "\($0.status) \($0.change)" } ?? [])")
        let grown = Comparison.run(make([5], folder: 6), make([5], folder: 60), logical: true, progress: TaskProgress())
        check(grown.first?.children?.count == 1 && grown.first?.children?.first?.folder == true && grown.first?.change == 54, "only the folder grew")
        var random = Random(3)
        for _ in 0..<300 {
            let old = make((0..<Int.random(in: 0...4, using: &random)).map { _ in Int64.random(in: 1...9, using: &random) }, folder: 3)
            let new = make((0..<Int.random(in: 0...4, using: &random)).map { _ in Int64.random(in: 1...9, using: &random) }, folder: 3)
            let inside = Comparison.run(old, new, logical: true, progress: TaskProgress()).first?.children?.reduce(0) { $0 + $1.change } ?? 0
            check(inside == new.root.logical - old.root.logical, "the changes add up to the total: \(inside) \(new.root.logical - old.root.logical)")
        }
    }

    // MARK: Scanning

    static func deepFolders(_ work: String) throws {
        // As deep as macOS can open with a normal path, and a few levels more.
        let path = work + "/deep"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        let start = FileManager.default.currentDirectoryPath
        check(chdir(path) == 0, "folder")
        let levels = (1024 - path.utf8.count) / 2 + 20
        for _ in 0..<levels { guard mkdir("d", 0o755) == 0, chdir("d") == 0 else { check(false, "deep folder"); break } }
        FileManager.default.createFile(atPath: "file", contents: Data(count: 10))
        check(chdir(start) == 0, "back")
        smallStack {
            let tree = EngineChecks.scan(path)
            check(Int(tree.root.folders) > levels - 30 && tree.unreadable == 1, "folders that are too deep are reported: \(tree.root.folders) of \(levels), \(tree.unreadable)")
            use(tree, work)
            _ = try SearchQuery(text: "file").run(in: tree.root, logical: false, progress: TaskProgress())
            _ = Duplicates.find(in: tree.root, minimum: 1, progress: TaskProgress())
            _ = Unused.find(in: tree.root, minimum: 0, before: .distantFuture, progress: TaskProgress())
            for type in ["csv", "json"] {
                let url = URL(fileURLWithPath: work + "/deep." + type)
                try Reports.save(tree, to: url)
                let copy = try Reports.load(url, logical: false, free: false, unknown: false)
                check(copy.root.folders == tree.root.folders, "a deep report opens again")
            }
            History.folder = URL(fileURLWithPath: work + "/History")
            _ = try History.load(try History.save(History.rows(tree), paths: [path], date: Date(), size: 1, items: 1))
        }
        let outcome = DeletionJob(path, .delete, DeletionJob.Identity(path)).run()
        // macOS can't delete paths this long, so it is enough that the message says why.
        if case .failed(let text) = outcome { check(text.contains("too long"), "the reason is clear: \(text)") } else { check(outcome == .done, "deep folders: \(outcome)") }
    }

    static func sparseFiles(_ work: String) throws {
        let base = work + "/files"
        for name in ["a", "b", "c"] {
            try EngineChecks.write(base + "/" + name + "/sparse", 1)
            // About the largest file that APFS allows.
            check(truncate(base + "/" + name + "/sparse", off_t(1) << 54) == 0, "sparse file")
        }
        let tree = Scanner([base]).run(logical: true)
        check(tree.root.files == 3 && tree.root.logical == 3 << 54 && tree.root.physical < 1_000_000, "huge sparse files: \(tree.root.logical)")
        use(tree, work)
        let scanner = Scanner([base]), live = scanner.start(logical: true)
        let spaces = scanner.wait()
        scanner.advance(live, logical: true)
        scanner.finish(live, spaces, logical: true, free: true, unknown: true)
        check(live.root.logical == tree.root.logical, "a running scan has the same total")
        for style in TreemapStyle.allCases { _ = GraphRenderer(tree: tree, root: tree.root, options: GraphOptions(layout: style), width: 300, height: 200, scale: 1).draw() }
    }

    static func changingFolders(_ work: String) throws {
        let base = work + "/files"
        for index in 0..<60 { try EngineChecks.write(base + "/\(index % 6)/\(index % 20)/\(index)", 5000) }
        let stop = NSLock()
        var ended = false
        let group = DispatchGroup()
        for worker in 0..<3 {
            group.enter()
            Thread.detachNewThread {
                var random = Random(UInt64(worker) + 10)
                while !stop.withLock({ ended }) {
                    let folder = base + "/\(Int.random(in: 0..<6, using: &random))/\(Int.random(in: 0..<20, using: &random))"
                    switch Int.random(in: 0..<4, using: &random) {
                    case 0: try? FileManager.default.removeItem(atPath: folder)
                    case 1: rename(folder, folder + "-moved")
                    case 2: symlink("/missing", folder)
                    default: try? EngineChecks.write(folder + "/\(Int.random(in: 0..<50, using: &random))/x", 3000)
                    }
                }
                group.leave()
            }
        }
        let start = Date()
        var rounds = 0
        while Date().timeIntervalSince(start) < 6 {
            let scanner = Scanner([base]), tree = scanner.start(logical: false)
            for _ in 0..<rounds % 4 { scanner.advance(tree, logical: false); consistentWhileRunning(tree) }
            let spaces = scanner.wait()
            scanner.finish(tree, spaces, logical: false, free: false, unknown: false)
            consistent(tree, "a folder that changes")
            _ = Duplicates.find(in: tree.root, minimum: 1, progress: TaskProgress())
            _ = Reclaim.measure([base])
            rounds += 1
        }
        stop.withLock { ended = true }
        group.wait()
        check(rounds > 3, "\(rounds) scans")
    }

    static func consistentWhileRunning(_ tree: FileTree) {
        check(tree.root.physical == tree.root.children.reduce(0) { $0 + $1.physical }, "sizes during a scan")
        let value = tree.progress(tree.root)
        check(value == nil || (0...1).contains(value!), "progress \(value ?? 0)")
    }

    static func refreshing(_ work: String) throws {
        var random = Random(5)
        for round in 0..<25 {
            let base = work + "/files\(round)"
            var files = [String](), folders = [base]
            func change() throws {
                let folder = folders.randomElement(using: &random)!
                try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
                let path = folder + "/" + ["", "."].randomElement(using: &random)! + "n\(Int.random(in: 0..<30, using: &random))" + ["", ".txt", ".jpg", ".e\(Int.random(in: 0..<9, using: &random))"].randomElement(using: &random)!
                let known = files.randomElement(using: &random), action = Int.random(in: 0..<7, using: &random), size = Int.random(in: 0..<40_000, using: &random)
                if action < 6, Cleanup.exists(path) { return }
                switch action {
                case 0, 1: try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true); folders.append(path)
                case 2, 3: try EngineChecks.write(path, size); files.append(path)
                case 4: if let known { link(known, path) }
                case 5: if let known { clonefile(known, path, 0) }
                default: if let known { unlink(known) }
                }
            }
            for _ in 0..<40 { try change() }
            sync()
            let tree = EngineChecks.scan(base)
            for _ in 0..<5 {
                for _ in 0..<8 { try change() }
                sync()
                let wanted = EngineChecks.scan(base)
                for folder in tree.root.children.filter({ $0.kind == .folder }) {
                    if Cleanup.exists(folder.path) { _ = tree.replace(folder, with: EngineChecks.scan(folder.path)) } else { tree.remove([folder]) }
                }
                tree.recompute(logical: false, free: false, unknown: false)
                consistent(tree, "after a refresh")
                // Which of several links or clones counts in full depends on the order, so leave those out.
                let shared: Flags = [.hardlink, .sharedLink, .sharedBlocks]
                func lines(_ tree: FileTree, _ node: Node) -> Set<String> {
                    var result = Set<String>()
                    node.visit { result.insert("\($0.path) \($0.kind) \($0.logical) \($0.files) \($0.folders) \($0.modified) \($0.mode) \($0.owner) \($0.flags.subtracting(shared).rawValue) \($0.isLeaf ? tree.extensions[Int($0.type)] : "")") }
                    return result
                }
                for child in tree.root.children where child.kind == .folder {
                    guard let other = wanted.find(child.path) else { check(false, "a folder is gone"); continue }
                    let difference = lines(tree, child).symmetricDifference(lines(wanted, other))
                    check(difference.isEmpty, "a refreshed folder is like a new scan: \(difference.sorted().prefix(2))")
                    if !difference.isEmpty { return }
                }
            }
        }
    }

    static func interruptions(_ work: String) throws {
        let base = work + "/files"
        for index in 0..<400 { try EngineChecks.write(base + "/\(index % 7)/\(index % 40)/\(index)", 100) }
        for round in 0..<150 {
            let scanner = Scanner([base]), tree = scanner.start(logical: false)
            let group = DispatchGroup()
            for _ in 0..<3 {
                DispatchQueue.global().async(group: group) {
                    for _ in 0..<5 { scanner.setPaused(Bool.random()); _ = scanner.progress; usleep(UInt32.random(in: 0..<200)) }
                    if round % 3 == 0 { scanner.stop() }
                }
            }
            for _ in 0..<4 { scanner.advance(tree, logical: false); consistentWhileRunning(tree) }
            group.wait()
            scanner.setPaused(false)
            let spaces = scanner.wait()
            scanner.finish(tree, spaces, logical: false, free: false, unknown: false)
            consistent(tree, "an interrupted scan")
            check(tree.incomplete == (round % 3 == 0) && (tree.incomplete || tree.root.files == 400), "the scan is complete")
        }
    }

    static func oddNames(_ work: String) throws {
        let base = work + "/files"
        for name in odd { try EngineChecks.write(base + "/" + name + "/" + name, 10) }
        let tree = EngineChecks.scan(base)
        check(tree.root.files == odd.count, "\(tree.root.files) files")
        tree.root.visit { node in
            check(Cleanup.exists(node.path), "path of \(node.name.debugDescription)")
            check(tree.find(node.path) === node, "\(node.name.debugDescription) is found again")
        }
        check(Scanner([base, base + "/" + odd[1]]).run().root.kind == .folder, "a folder inside another one is scanned once")
    }

    static func impossibleDisks(_ work: String) throws {
        // Network and cloud disks sometimes report free space that can't be right.
        for (blocks, free) in [(UInt64.max, UInt64.max), (UInt64.max, 0), (0, UInt64.max), (UInt64(Int64.max), 5), (10, 100), (1 << 60, 1 << 60)] {
            var info = statfs()
            (info.f_blocks, info.f_bavail, info.f_bsize) = (blocks, free, 4096)
            let space = VolumeSpace(total: info.totalBytes, free: info.freeBytes)
            check(space.total >= 0 && space.free >= 0 && space.free <= space.total, "\(blocks) blocks: \(space)")
            let root = Node.make("/Volumes/x", .volume), file = Node.make("a", .file)
            (file.physical, file.logical, file.parent) = (.max, .max, root)
            root.children = [file]
            use(FileTree(root: root, spaces: [ObjectIdentifier(root): space]), work)
            check((0...1).contains(Disk(path: "/x", name: "x", total: space.total, free: space.free).used), "used part of \(space)")
        }
    }

    // MARK: Drawing

    static func randomLayouts(_ work: String) throws {
        var random = Random(6)
        for round in 0..<6000 {
            let count = Int.random(in: 0...[1, 5, 30, 300][round % 4], using: &random)
            let limit: Int64 = [3, 1000, 1 << 40, .max][Int.random(in: 0..<4, using: &random)]
            let weights = (0..<count).map { _ in Int64.random(in: 0...limit, using: &random) >> Int64.random(in: 0...50, using: &random) }.sorted(by: >)
            let left = Int.random(in: 0..<50, using: &random), top = Int.random(in: 0..<50, using: &random)
            let bounds = PixelRect(left: left, top: top, right: left + Int.random(in: 0...[2, 60, 3000][round % 3], using: &random), bottom: top + Int.random(in: 0...[2, 60, 1500][round / 3 % 3], using: &random))
            for style in TreemapStyle.allCases {
                let regions = TreemapLayout.arrange(weights, in: bounds, style: style, state: Orientation(rotation: round % 4, clockwise: round % 2 == 0))
                check(regions.count == count, "one area for each item")
                let shown = regions.map(\.rect).filter { !$0.isEmpty }
                check(shown.allSatisfy { $0.left >= bounds.left && $0.top >= bounds.top && $0.right <= bounds.right && $0.bottom <= bounds.bottom }, "\(style) stays inside, round \(round)")
                let area = shown.reduce(0) { $0 + $1.width * $1.height }, whole = bounds.width * bounds.height
                check(area <= whole, "\(style) has no overlap, round \(round)")
                if count > 0, weights[0] > 0, !bounds.isEmpty { check(area == whole, "\(style) fills the area, round \(round): \(area) of \(whole)") }
                if EngineChecks.failures > 5 { return }
            }
        }
    }

    static func extremeGraphs(_ work: String) throws {
        var random = Random(7)
        for round in 0..<40 {
            let root = Node.make("/x", .folder)
            root.flags = .root
            var folders = [root]
            for index in 0..<200 {
                let parent = folders.randomElement(using: &random)!, node = Node.make("n\(index).e\(index % 30)", index % 3 == 0 ? .folder : .file)
                node.parent = parent
                parent.children.append(node)
                if node.kind == .folder { folders.append(node) } else { node.physical = Int64.random(in: 0...(.max / 300), using: &random) >> Int64.random(in: 0...60, using: &random); node.logical = node.physical }
            }
            let tree = FileTree(root: root)
            tree.recompute(logical: false, free: false, unknown: false)
            for style in GraphStyle.allCases { for layout in TreemapStyle.allCases { for (width, height) in [(0, 0), (1, 1), (1, 900), (900, 1), (45, 45), (400, 300)] {
                let options = GraphOptions(style: style, layout: layout, look: GraphPreset.allCases[round % 5].look, frames: round % 2 == 0, labels: true, dark: round % 3 == 0)
                let picture = GraphRenderer(tree: tree, root: round % 4 == 3 ? folders.last! : root, options: options, width: width, height: height, scale: CGFloat(1 + round % 3)).draw()
                for _ in 0..<20 {
                    guard let node = picture.node(atX: .random(in: -5...CGFloat(width + 5), using: &random), y: .random(in: -5...CGFloat(height + 5), using: &random)) else { continue }
                    _ = picture.outline(of: node)
                }
            } } }
        }
    }

    // MARK: Cloud

    static func strangeKeys(_ work: String) throws {
        var target = CloudTarget(service: .s3, bucket: "b", prefix: "wanted")
        for key in ["", "/", "other/file", "wanted", "file", "wanted/file", "wanted//", "//", "wanted/a/../b", "WANTED/x", "wanted/\u{301}x/y"] {
            let builder = CloudTree(target, ScanOptions())
            for size in [Int64.max, .max, 0, -1, .min] { builder.add(.init(key: key, size: size, modified: .max)) }
            let tree = builder.finish()
            check(tree.root.files == 0 || key.utf8.starts(with: "wanted/".utf8), "“\(key)” isn’t in this folder")
            use(tree, work)
        }
        target.prefix = ""
        smallStack {
            let builder = CloudTree(target, ScanOptions())
            builder.add(.init(key: String(repeating: "/", count: 1024), size: 0))
            builder.add(.init(key: String(repeating: "a/", count: 511) + "b", size: 5))
            builder.add(.init(key: String(repeating: "c/", count: 20_000) + "b", size: 5))
            use(builder.finish(), work)
        }
    }

    static func randomKeys(_ work: String) throws {
        var random = Random(8)
        let parts = ["a", "b", ".h", "", "é", "e\u{301}", "\u{301}", "x.txt", "/", "🙂", "..", "."]
        for _ in 0..<800 {
            let builder = CloudTree(CloudTarget(service: .webdav, endpoint: "https://x", prefix: Bool.random(using: &random) ? "a" : ""), ScanOptions(skipHidden: Bool.random(using: &random)))
            for _ in 0..<20 {
                let key = (0..<Int.random(in: 1...5, using: &random)).map { _ in parts.randomElement(using: &random)! }.joined(separator: "/") + (Bool.random(using: &random) ? "/" : "")
                builder.add(.init(key: key, size: 3))
            }
            let tree = builder.finish()
            consistent(tree, "random keys")
            check(tree.root.logical == Int64(builder.files) * 3, "sizes on a server")
        }
    }

    static func strangeAnswers(_ work: String) throws {
        let good = #"<?xml version="1.0"?><ListBucketResult xmlns="x"><IsTruncated>false</IsTruncated><Contents><Key>a</Key><Size>5</Size></Contents></ListBucketResult>"#
        let bomb = "<!DOCTYPE a [<!ENTITY b \"xxxxxxxxxx\">" + (0..<12).map { "<!ENTITY b\($0) \"" + String(repeating: $0 == 0 ? "&b;" : "&b\($0 - 1);", count: 10) + "\">" }.joined() + "]><a>&b11;</a>"
        for text in ["", "<", "<a>", "</a>", "<a/><b/>", "<a></b>", "\u{0}", String(repeating: "<a>", count: 100_000), String(repeating: "<a>", count: 100) + String(repeating: "</a>", count: 100),
                     #"<!DOCTYPE a [<!ENTITY b SYSTEM "file:///etc/passwd">]><a>&b;</a>"#, bomb] {
            let answer = CloudScanner.Response(Data(text.utf8))
            check(!(answer.root?.text.contains("root:") ?? false), "other files are never read")
        }
        var random = Random(9)
        for _ in 0..<5000 {
            var data = Array(good.utf8)
            for _ in 0..<Int.random(in: 1...3, using: &random) { data[Int.random(in: 0..<data.count, using: &random)] = UInt8.random(in: 0...255, using: &random) }
            _ = CloudScanner.Response(Data(data.prefix(Int.random(in: 1...data.count, using: &random)))).root
        }
        for date in ["", "x", "9999-99-99T99:99:99", "2024-05-06T07:08:09.000Z", "Mon, 99 May 99999999 07:08:09 GMT", "0000-01-01T00:00:00Z", "🙂"] { _ = CloudScanner.date(date) }
        for address in ["", "https://", "http://[::1", "https://a b", "https://x/%zz", "https://é.example/ü", "HTTPS://X/", "https://x:99999", "ftp://x", "//x", String(repeating: "x", count: 100_000)] {
            for service in CloudTarget.Service.allCases {
                guard let target = try? CloudTarget(service: service, endpoint: address, region: "é", account: "abc", bucket: "b", prefix: "//p//").checked() else { continue }
                _ = try? CloudScanner.signS3(target.server, path: "/b", query: "", region: target.region, CloudCredentials(), date: Date())
                _ = try? CloudScanner.signAzure(target.server, account: "a", container: "b", items: [:], CloudCredentials(secret: "x"), date: Date())
            }
        }
    }

    // Servers that answer with endless lists, items from other folders, impossible sizes or nothing useful.
    static func hostileServers(_ work: String) throws {
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", "Tests/hostile_server.py"]
        (process.standardInput, process.standardOutput) = (input, output)
        try process.run()
        defer { try? input.fileHandleForWriting.close(); process.waitUntilExit() }
        let server = "http://127.0.0.1:" + String(decoding: output.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        func list(_ service: CloudTarget.Service, _ name: String, prefix: String = "") -> Result<FileTree, Error> {
            let target = CloudTarget(service: service, endpoint: server, region: "r", account: "account", bucket: name, prefix: prefix)
            let limit = TaskProgress(), start = Date()
            DispatchQueue.global().asyncAfter(deadline: .now() + 12) { limit.cancel() }
            let result = EngineChecks.wait { try await CloudScanner(target, CloudCredentials(user: "u", secret: "c2VjcmV0"), progress: limit).scan() }
            check(Date().timeIntervalSince(start) < 11, "\(service) “\(name)\(prefix)” ends by itself")
            if case .success(let tree) = result { use(tree, work) }
            return result
        }
        for service in [CloudTarget.Service.s3, .azure] {
            for name in ["loop", "garbage", "empty", "short"] { if case .success = list(service, name) { check(false, "\(service) “\(name)” is an error") } }
            if case .success(let tree) = list(service, "outside", prefix: "in") { check(tree.root.files == 1, "only items in this folder count: \(tree.root.files)") } else { check(false, "\(service) outside") }
            if case .success(let tree) = list(service, "sizes") { check(tree.root.files >= 2 && tree.root.logical > 0, "impossible sizes: \(tree.root.logical)") } else { check(false, "\(service) sizes") }
        }
        if case .success(let tree) = list(.webdav, "", prefix: "cycle") { check(tree.incomplete, "a folder that contains itself ends") } else { check(false, "WebDAV cycle") }
        if case .success(let tree) = list(.webdav, "", prefix: "odd") { check(tree.root.files == 2, "odd WebDAV names: \(tree.root.children.map(\.name))") } else { check(false, "WebDAV names") }
    }

    // MARK: Cleanup

    // This only asks the rules. It never starts a deletion, because these are the real folders of this Mac.
    static func protectedFolders(_ work: String) throws {
        let home = NSHomeDirectory()
        for path in ["/", "/Users", "/Users/Shared", home, home + "/Library", home + "/Documents", "/System/Library", "/usr/bin", "/private/var", "/private/etc", "/private/tmp", "/Applications",
                     home + "/", home.uppercased(), home.lowercased() + "/library", home + "/./Documents", home + "/Documents/../Library", home + "//Library", "/System/Volumes/Data" + home, "/System/Volumes/Data" + home + "/Library",
                     "/usr", "/usr/lib", "/bin/ls", "/SYSTEM/Library", "/Library", "/private/var/db", "/private/var/folders", "/var/db"] {
            check(Cleanup.isProtected(path: path), "\(path) is protected")
        }
        // A folder that was scanned through a link leads to the same items.
        check(symlink("/usr", work + "/link") == 0, "link")
        check(Cleanup.isProtected(path: work + "/link/lib"), "protected folders behind a link")
        for path in [work + "/link", work + "/file", home + "/Documents/file", home + "/Library/Caches/x", "/Applications/Some.app", "/usr/local/bin/x", home + "/Library2", "/private/tmp/x", "/Library/Caches/x"] {
            check(!Cleanup.isProtected(path: path), "\(path) can be deleted")
        }
    }

    static func commands(_ work: String) throws {
        func run(_ command: String, _ path: String) -> String? {
            do { try CustomCleanup(title: "Test", command: command).run(path); return nil } catch { return error.localizedDescription }
        }
        let start = Date()
        check(run("sleep 20 &", work) == nil && Date().timeIntervalSince(start) < 5, "a command can leave something running: \(Date().timeIntervalSince(start)) s")
        check(run("yes problem | head -c 3000000 >&2; exit 3", work)?.count ?? 9999 <= 600, "long messages are cut")
        check(run("exit 7", work)?.contains("7") == true, "the code of a failed command")
        check(run("kill -9 $$", work) != nil, "a killed command failed")
        for name in odd {
            let path = work + "/files/" + name
            try EngineChecks.write(path, 1)
            check(run("test -f \"$1\" && mv -- \"$1\" ../moved", path) == nil && !Cleanup.exists(path), "commands get the exact name \(name.debugDescription)")
        }
        check(run("true", work + "/missing") != nil, "a missing item")
    }

    static func difficultDeletions(_ work: String) throws {
        func delete(_ path: String, _ before: ((DeletionJob) -> Void)? = nil) -> DeletionJob.Outcome {
            precondition(path.hasPrefix(work + "/"), "only temporary files")
            let item = DeletionJob(path, .delete, DeletionJob.Identity(path))
            before?(item)
            return item.run()
        }
        for name in odd {
            try EngineChecks.write(work + "/odd/" + name + "/" + name, 1)
            check(delete(work + "/odd/" + name) == .done && !Cleanup.exists(work + "/odd/" + name), "\(name.debugDescription) can be deleted")
        }
        try EngineChecks.write(work + "/target/keep", 5)
        try EngineChecks.write(work + "/links/file", 5)
        check(symlink(work + "/target", work + "/links/link") == 0 && symlink(work + "/links", work + "/links/loop") == 0 && symlink("/missing", work + "/links/broken") == 0, "links")
        check(mkfifo(work + "/links/pipe", 0o600) == 0, "pipe")
        check(EngineChecks.scan(work + "/links").root.files == 5, "pipes and links are listed")
        _ = Duplicates.hash(work + "/links/pipe")
        check(delete(work + "/links") == .done && Cleanup.exists(work + "/target/keep"), "links are not followed")

        for index in 0..<50 { try EngineChecks.write(work + "/locked/\(index)", 1) }
        check(chflags(work + "/locked/7", UInt32(UF_IMMUTABLE)) == 0, "locked file")
        if case .failed(let text) = delete(work + "/locked") { check(text.contains("“7”"), "the locked file is named: \(text)") } else { check(false, "a locked file stops the deletion") }
        check(Cleanup.exists(work + "/locked/7"), "locked files stay")
        chflags(work + "/locked/7", 0)

        for index in 0..<2000 { try EngineChecks.write(work + "/many/\(index % 20)/\(index)", 1) }
        let jobs = (0..<3).map { _ in DeletionJob(work + "/many", .delete, DeletionJob.Identity(work + "/many")) }
        DispatchQueue.concurrentPerform(iterations: 3) { _ = jobs[$0].run() }
        check(!Cleanup.exists(work + "/many"), "deleting the same folder several times at once")
        for index in 0..<3000 { try EngineChecks.write(work + "/stop/\(index % 20)/\(index)", 1) }
        let outcome = delete(work + "/stop") { job in DispatchQueue.global().async { while job.removed < 50 { usleep(50) }; job.cancel() } }
        check(outcome == .stopped || !Cleanup.exists(work + "/stop"), "a deletion stops: \(outcome)")
        check(delete(work + "/target") { $0.cancel() } == .stopped && Cleanup.exists(work + "/target"), "cancelled before the start")
        check(delete(work + "/never") == .done, "already gone")
    }

    // MARK: Others

    static func strangeDevice(_ work: String) throws {
        let device = MTPDevice(id: "x", name: "a/b\\c")
        func build(_ children: @escaping (UInt32, UInt32) throws -> [UInt32], _ item: @escaping (UInt32) -> MTPItem?) -> FileTree? {
            try? device.build([MTPStorage(id: 1, name: ""), MTPStorage(id: 2, name: ""), MTPStorage(id: 2, name: "/")], options: ScanOptions(), progress: TaskProgress(), children: children, metadata: item)
        }
        let endless = build({ _, handle in [handle &+ 2] }, { MTPItem(name: "f\($0)", folder: true) })
        check(endless?.incomplete == true, "folders without end")
        let same = build({ _, _ in [1, 1, 2, 3] }, { MTPItem(name: "x", folder: $0 == 3, size: $0 == 1 ? .max : UInt64(Int64.max), modified: .min) })
        if let same { use(same, work) }
        var random = Random(11)
        for _ in 0..<300 {
            let seed = random.next()
            let tree = build({ store, handle in
                var random = Random(seed ^ UInt64(store) << 32 ^ UInt64(handle))
                if Int.random(in: 0..<9, using: &random) == 0 { throw AppError("x") }
                return (0..<Int.random(in: 0..<5, using: &random)).map { _ in UInt32.random(in: 0..<60, using: &random) }
            }, { id in
                var random = Random(seed ^ UInt64(id))
                return Int.random(in: 0..<9, using: &random) == 0 ? nil : MTPItem(name: odd.randomElement(using: &random)!, folder: Bool.random(using: &random), size: UInt64.random(in: 0...9_000, using: &random), modified: Int64(id))
            })
            if let tree { consistent(tree, "random device") }
        }
    }

    static func strangeSearches(_ work: String) throws {
        let base = work + "/files"
        for name in odd { try EngineChecks.write(base + "/" + name + "/" + name, 10) }
        try EngineChecks.write(base + "/" + String(repeating: "a", count: 250), 1)
        let tree = EngineChecks.scan(base)
        for text in ["", "*", "[", "[!", "\\", "(", "a********b", "\u{0}", "é", "🙂", "(?<=x)", ".*", "\u{301}", "^$", String(repeating: "x", count: 100_000)] {
            for mode in SearchQuery.Mode.allCases { for path in [true, false] {
                _ = try? SearchQuery(text: text, mode: mode, wholePath: path, minimum: .min, maximum: .max, owner: "🙂").run(in: tree.root, logical: true, progress: TaskProgress())
                _ = try? SearchQuery(text: text, mode: mode, wholePath: path).run(in: tree.root, logical: true, progress: TaskProgress())
            } }
        }
        let all = try SearchQuery(text: "*", mode: .wildcard).run(in: tree.root, logical: true, progress: TaskProgress())
        check(all.count == odd.count * 2 + 1, "every item matches *: \(all.count)")
        for pattern in ["[", "\\", "", "*/[", "/**/x", "\u{0}"] { _ = Scanner([base], options: ScanOptions(excluded: [pattern])).run() }
        for size in [Int.max, .min, -5] {
            let defaults = UserDefaults(suiteName: "MacDirStat.StressChecks")!
            defaults.set(size, forKey: "minimumSize")
            _ = Scanner([base], options: .current(defaults)).run()
            defaults.removePersistentDomain(forName: "MacDirStat.StressChecks")
        }
    }

    static func numbers(_ work: String) throws {
        for code in ["en", "ar", "pl", "ru", "sl", "cs", "fr", "ja"] { for value in [0, 1, 2, 3, 5, 11, 12, 21, 100, 101, 111, -1, Int.max, Int.min] { _ = Localization.plural(value, code) } }
        for value in [Int64.min, -1, 0, 1, .max] { _ = value.formatted(Localization.shared.state.sizes) }
        for color in [(0, 0, 1), (255, 255, 255), (1, 0, 0)] { _ = Palette.bright(color.0, color.1, color.2) }
        for name in ["", ".", "..", "...", "a.", ".\u{301}", "a.\u{301}b", "x." + String(repeating: "y", count: 25), "🙂.🙂"] { _ = Node.fileExtension(name) }
        for name in ["com.x", "group.", "groups.a.b.c", "ABCDEFGHIJ.", "ABCDEFGHIJ.com.a.b", "com.a.b.plist", ".plist", "a.b.c.savedState.plist", "🙂.a.b"] { if let id = Leftovers.identifier(name) { _ = Leftovers.name(id) } }
    }
}
