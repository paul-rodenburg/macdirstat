import Foundation

// Writes reports without opening a window. Returns nil if the app should start normally.
enum CommandLineTool {
    private static let help = """
    MacDirStat \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")

    MacDirStat --save-to FILE PATH...        Scan the paths and save a report
    MacDirStat --save-dupes-to FILE PATH...  Find duplicates and save a report
    MacDirStat --save-perms-to FILE PATH...  Check permissions and save a report
    MacDirStat FOLDER...                     Open the app and scan the folders

    Reports use JSON if FILE ends in .json and CSV otherwise. An existing FILE is replaced.
    --exclude PATTERN    Skip matching names or paths. Can be used more than once.
    --hash ALGORITHM     Duplicate hash: SHA-256 (default), SHA-384 or SHA-512.
    --minimum BYTES      Smallest file to compare for duplicates. The default is 1.

    The exit status is 0 on success, 1 on failure and 2 if some folders could not be read.
    """

    static func run(_ arguments: [String]) -> Int32? {
        guard let first = arguments.first, first.hasPrefix("--") else { return nil }
        if first == "--help" { print(help); return 0 }
        if first == "--version" { print(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0"); return 0 }
        guard ["--save-to", "--save-dupes-to", "--save-perms-to"].contains(first) else { return fail("Unknown option \(first). Use --help for a list.") }
        var paths = [String](), options = ScanOptions(), minimum: Int64 = 1
        var algorithm = DuplicateHash.sha256
        var index = 2
        while index < arguments.count {
            let argument = arguments[index]
            if argument == "--exclude" || argument == "--minimum" || argument == "--hash" {
                guard index + 1 < arguments.count else { return fail("\(argument) needs a value.") }
                index += 1
                if argument == "--exclude" { options.excluded.append(arguments[index]) }
                else if argument == "--hash" {
                    let name = arguments[index].lowercased().replacingOccurrences(of: "-", with: "")
                    guard first == "--save-dupes-to", let hash = DuplicateHash.allCases.first(where: { $0.rawValue.lowercased().replacingOccurrences(of: "-", with: "") == name }) else {
                        return fail("Use --hash with --save-dupes-to and SHA-256, SHA-384 or SHA-512.")
                    }
                    algorithm = hash
                } else {
                    guard let value = Int64(arguments[index]), value >= 0 else { return fail("--minimum needs a number of bytes.") }
                    minimum = value
                }
            } else if argument.hasPrefix("--") { return fail("Unknown option \(argument).") }
            else { paths.append(URL(fileURLWithPath: argument).standardizedFileURL.path) }
            index += 1
        }
        guard arguments.count > 1, !paths.isEmpty else { return fail("Choose a report file and at least one folder. Use --help for examples.") }
        for path in paths {
            var isFolder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isFolder), isFolder.boolValue else { return fail("\(path) is not a folder.") }
        }
        let output = URL(fileURLWithPath: arguments[1])
        let tree = Scanner(paths, options: options).run()
        do {
            switch first {
            case "--save-to": try Reports.save(tree, to: output)
            case "--save-dupes-to": try Reports.save(Duplicates.find(in: tree.root, minimum: minimum, algorithm: algorithm, progress: TaskProgress()), to: output, algorithm: algorithm)
            default: try Reports.savePermissions(Permissions.find(in: tree.root, progress: TaskProgress()), to: output)
            }
        } catch { return fail(error.localizedDescription) }
        print("\(tree.roots.reduce(0) { $0 + Int($1.files) }) files, \(tree.used(false)) bytes on disk. Saved \(output.path)")
        if tree.unreadable > 0 {
            FileHandle.standardError.write(Data("\(tree.unreadable) items could not be read.\n".utf8))
            return 2
        }
        return 0
    }

    private static func fail(_ message: String) -> Int32 {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        return 1
    }
}
