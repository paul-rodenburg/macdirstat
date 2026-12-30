import Darwin
import Foundation

// Lists the files on a server through ssh, the program that comes with macOS. So keys, known servers and ~/.ssh/config work as in Terminal.
// It only asks for names, sizes and dates and never downloads or changes a file.
final class SFTPScanner: @unchecked Sendable {
    // Answers a question of ssh. Returns nil to stop.
    typealias Ask = @Sendable (_ question: String, _ isSecret: Bool, _ isChoice: Bool) -> String?

    private let target: CloudTarget
    private let secret: String
    private let options: ScanOptions
    private let progress: TaskProgress
    private let ask: Ask
    // Tests connect to a server of their own.
    static var extraArguments: [String] = []

    init(_ target: CloudTarget, _ credentials: CloudCredentials, options: ScanOptions, progress: TaskProgress, ask: @escaping Ask) {
        (self.target, self.secret, self.options, self.progress, self.ask) = (target, credentials.secret, options, progress, ask)
    }

    // The host and port of an address such as "example.com:2222".
    static func address(_ text: String) -> (host: String, port: Int?)? {
        let text = text.hasPrefix("sftp://") || text.hasPrefix("ssh://") ? String(text.split(separator: "/", maxSplits: 2, omittingEmptySubsequences: false)[2]) : text
        if let match = text.wholeMatch(of: /\[([0-9A-Fa-f:.]+(?:%[A-Za-z0-9]+)?)\](?::(\d{1,5}))?/) { return result(String(match.output.1), match.output.2.map(String.init)) }
        // A name can't start with a hyphen, because ssh would read it as an option.
        guard let match = text.wholeMatch(of: /([A-Za-z0-9_][A-Za-z0-9._-]*)(?::(\d{1,5}))?/) else { return nil }
        return result(String(match.output.1), match.output.2.map(String.init))

        func result(_ host: String, _ port: String?) -> (String, Int?)? {
            guard let port else { return (host, nil) }
            guard let number = Int(port), (1...65535).contains(number) else { return nil }
            return (host, number)
        }
    }

    func scan() throws -> FileTree {
        guard let (host, port) = Self.address(target.endpoint) else { throw AppError(String(localized: "Enter the name or address of the server.")) }
        let questions = try Questions { [secret, ask] question, isAgain in
            let choice = question.contains("(yes/no")
            let wantsSecret = question.lowercased().contains("password") || question.lowercased().contains("passphrase")
            if choice { return ask(question, false, true) }
            // The saved password gets one try.
            if wantsSecret, !secret.isEmpty, !isAgain { return secret }
            return ask(question, true, false)
        }
        defer { questions.stop() }

        let process = Process(), input = Pipe(), output = Pipe(), errors = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = ["-T", "-o", "ConnectTimeout=20", "-o", "ServerAliveInterval=15", "-o", "ClearAllForwardings=yes", "-o", "ForwardAgent=no", "-o", "PermitLocalCommand=no",
                             "-o", "StrictHostKeyChecking=ask", "-o", "NumberOfPasswordPrompts=2"] + Self.extraArguments
            + (port.map { ["-p", String($0)] } ?? []) + (target.account.isEmpty ? [] : ["-l", target.account]) + ["-s", "--", host, "sftp"]
        var environment = ProcessInfo.processInfo.environment
        environment.merge(questions.environment) { $1 }
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        // A closed connection must not end the app.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()
        let watch = DispatchSource.makeTimerSource(queue: .global())
        watch.schedule(deadline: .now() + 0.2, repeating: 0.2)
        watch.setEventHandler { [progress] in if progress.isCancelled || questions.isStopped { process.terminate() } }
        watch.resume()
        defer { watch.cancel() }
        // ssh waits when nobody reads what it says.
        let said = Said()
        errors.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil } else { said.add(data) }
        }
        defer {
            try? input.fileHandleForWriting.close()
            process.terminate()
            process.waitUntilExit()
        }
        do {
            return try list(Connection(input: input.fileHandleForWriting.fileDescriptor, output: output.fileHandleForReading.fileDescriptor))
        } catch is Connection.Closed {
            if progress.isCancelled || questions.isStopped { progress.cancel(); throw CancellationError() }
            process.waitUntilExit()
            usleep(100_000)
            let detail = said.text.trimmingCharacters(in: .whitespacesAndNewlines)
            throw AppError(String(localized: "The connection to the server ended.") + (detail.isEmpty ? "" : "\n\n" + String(detail.suffix(500))))
        }
    }

    private final class Said: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        func add(_ part: Data) { lock.withLock { data = (data + part).suffix(8192) } }
        var text: String { lock.withLock { String(decoding: data, as: UTF8.self) } }
    }

    // MARK: Listing

    private func list(_ connection: Connection) throws -> FileTree {
        // Version 3 is the one that every server knows.
        try connection.send(1, [0, 0, 0, 3])
        guard try connection.receive().type == 2 else { throw AppError(String(localized: "This server didn’t answer with a list of files.")) }

        let wanted = target.prefix.isEmpty ? "." : target.prefix
        try connection.send(16, id: 0, Array(wanted.utf8))
        var answer = try connection.receive()
        guard answer.type == 104, answer.number() == 0, answer.number() == 1, let start = answer.block(), start.first == UInt8(ascii: "/") else { throw AppError(String(localized: "This location doesn’t exist on the server.")) }

        let builder = CloudTree(name: target.name, base: "", options)
        // Names can have any bytes, so paths stay bytes for the server.
        struct Folder { let path: [UInt8]; let key: String; let depth: Int; var handle: [UInt8]? }
        // These folders of Linux only look like files.
        let skipped: Set<[UInt8]> = Set(["/proc", "/sys", "/dev"].map { Array($0.utf8) })
        var waiting = [Folder(path: start, key: "", depth: 0)], open = [UInt32: Folder](), next: UInt32 = 1, closing = Set<UInt32>()
        func send(_ type: UInt8, _ data: [UInt8], _ folder: Folder) throws {
            try connection.send(type, id: next, data)
            open[next] = folder
            next &+= 1
        }
        while !waiting.isEmpty || !open.isEmpty {
            if progress.isCancelled { throw CancellationError() }
            // Several questions at once, so the distance to the server matters less.
            while open.count < 32, let folder = waiting.popLast() { try send(11, folder.path, folder) }
            var answer = try connection.receive()
            guard let id = answer.number() else { throw Connection.Closed() }
            if closing.remove(id) != nil { continue }
            guard var folder = open.removeValue(forKey: id) else { continue }
            switch answer.type {
            case 102:
                guard let handle = answer.block() else { throw Connection.Closed() }
                folder.handle = handle
                try send(12, handle, folder)
            case 104:
                guard let handle = folder.handle, let count = answer.number() else { throw Connection.Closed() }
                for _ in 0..<count {
                    guard let name = answer.block(), answer.block() != nil, let details = answer.attributes() else { throw Connection.Closed() }
                    guard name != Array(".".utf8), name != Array("..".utf8), !name.isEmpty, !name.contains(UInt8(ascii: "/")) else { continue }
                    let path = (folder.path == [UInt8(ascii: "/")] ? [] : folder.path) + [UInt8(ascii: "/")] + name
                    let key = folder.key + String(decoding: name, as: UTF8.self)
                    if details.isFolder {
                        builder.add(.init(key: key + "/", modified: details.modified))
                        if skipped.contains(path) { continue }
                        // Folders that the scan leaves out don't have to be read.
                        guard builder.has(key + "/") else { continue }
                        if folder.depth < 200 { waiting.append(Folder(path: path, key: key + "/", depth: folder.depth + 1)) } else { builder.unreadable(key + "/") }
                    } else { builder.add(.init(key: key, size: details.size, modified: details.modified)) }
                }
                progress.count(builder.files)
                try send(12, handle, folder)
            case 101:
                let code = answer.number() ?? 4
                if let handle = folder.handle {
                    // The number 1 stands for the end of the list.
                    if code != 1 { builder.unreadable(folder.key) }
                    try connection.send(4, id: next, handle)
                    closing.insert(next)
                    next &+= 1
                } else {
                    if folder.depth == 0 { throw AppError(code == 3 ? String(localized: "The server refused access. Check the name, the password and the permissions.") : String(localized: "This location doesn’t exist on the server.")) }
                    builder.unreadable(folder.key)
                }
            default: throw Connection.Closed()
            }
        }
        return builder.finish()
    }

    // MARK: Messages

    struct Message {
        let type: UInt8
        var data: ArraySlice<UInt8>

        mutating func number() -> UInt32? {
            guard data.count >= 4 else { return nil }
            defer { data = data.dropFirst(4) }
            return data.prefix(4).reduce(0) { $0 << 8 | UInt32($1) }
        }
        mutating func large() -> UInt64? { number().flatMap { high in number().map { UInt64(high) << 32 | UInt64($0) } } }
        mutating func block() -> [UInt8]? {
            guard let count = number(), count <= data.count else { return nil }
            defer { data = data.dropFirst(Int(count)) }
            return Array(data.prefix(Int(count)))
        }
        mutating func attributes() -> (size: Int64, modified: Int64, isFolder: Bool)? {
            guard let flags = number() else { return nil }
            var size: Int64 = 0, modified: Int64 = 0, mode: UInt32 = 0
            if flags & 1 != 0 { guard let value = large() else { return nil }; size = Int64(clamping: value) }
            if flags & 2 != 0 { guard large() != nil else { return nil } }
            if flags & 4 != 0 { guard let value = number() else { return nil }; mode = value }
            if flags & 8 != 0 { guard number() != nil, let value = number() else { return nil }; modified = Int64(value) }
            if flags & 0x8000_0000 != 0 {
                guard let count = number(), count < 1000 else { return nil }
                for _ in 0..<count { guard block() != nil, block() != nil else { return nil } }
            }
            return (size, modified, mode & UInt32(S_IFMT) == UInt32(S_IFDIR))
        }
    }

    private final class Connection {
        struct Closed: Error {}
        private let input: Int32
        private let output: Int32
        init(input: Int32, output: Int32) { (self.input, self.output) = (input, output) }

        private static func bytes(_ value: Int) -> [UInt8] { withUnsafeBytes(of: UInt32(value).bigEndian, Array.init) }

        func send(_ type: UInt8, id: UInt32, _ data: [UInt8]) throws { try send(type, Self.bytes(Int(id)) + Self.bytes(data.count) + data) }
        func send(_ type: UInt8, _ data: [UInt8]) throws {
            let message = Self.bytes(data.count + 1) + [type] + data
            var sent = 0
            while sent < message.count {
                let count = message.withUnsafeBytes { write(input, $0.baseAddress! + sent, message.count - sent) }
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw Closed() }
                sent += count
            }
        }

        private func take(_ count: Int) throws -> [UInt8] {
            var result = [UInt8](repeating: 0, count: count), done = 0
            while done < count {
                let part = result.withUnsafeMutableBytes { read(output, $0.baseAddress! + done, count - done) }
                if part < 0, errno == EINTR { continue }
                guard part > 0 else { throw Closed() }
                done += part
            }
            return result
        }

        func receive() throws -> Message {
            let length = try take(4).reduce(0) { $0 << 8 | Int($1) }
            // A server that isn't speaking this language would ask for a huge amount of memory.
            guard (1...(1 << 22)).contains(length) else { throw AppError(String(localized: "This server didn’t answer with a list of files.")) }
            let data = try take(length)
            return Message(type: data[0], data: data.dropFirst())
        }
    }

    // MARK: Questions

    // ssh starts this app again to ask for a password. That second copy only passes the question on through a socket that nobody else can open,
    // so a password is never in a file, an argument or the environment.
    private final class Questions: @unchecked Sendable {
        private static let key = "MACDIRSTAT_ASK"
        private let folder: String
        private let socket: Int32
        private let lock = NSLock()
        private var asked = Set<String>()
        private var stopped = false
        var isStopped: Bool { lock.withLock { stopped } }
        var environment: [String: String] {
            ["SSH_ASKPASS": Bundle.main.executablePath ?? CommandLine.arguments[0], "SSH_ASKPASS_REQUIRE": "force", "DISPLAY": ":0", Self.key: folder + "/s", "LC_ALL": "C"]
        }

        init(_ answer: @escaping @Sendable (String, Bool) -> String?) throws {
            var template = Array((NSTemporaryDirectory() + "mds.XXXXXX").utf8CString)
            guard mkdtemp(&template) != nil else { throw AppError(String(cString: strerror(errno))) }
            folder = String(cString: template)
            socket = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard Self.with(folder + "/s", { bind(socket, $0, $1) }) == 0, chmod(folder + "/s", 0o600) == 0, listen(socket, 4) == 0 else { throw AppError(String(cString: strerror(errno))) }
            Thread.detachNewThread { [self, socket] in
                while true {
                    let client = accept(socket, nil, nil)
                    guard client >= 0 else { return }
                    let question = Self.receive(client)
                    let again = lock.withLock { !asked.insert(question).inserted }
                    if let text = answer(question, again) {
                        _ = Array(text.utf8).withUnsafeBytes { write(client, $0.baseAddress, $0.count) }
                    } else { lock.withLock { stopped = true } }
                    close(client)
                }
            }
        }

        func stop() {
            shutdown(socket, SHUT_RDWR)
            close(socket)
            try? FileManager.default.removeItem(atPath: folder)
        }

        private static func with(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            let bytes = Array(path.utf8)
            guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { errno = ENAMETOOLONG; return -1 }
            withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
            return withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        }

        private static func receive(_ descriptor: Int32) -> String {
            var data = [UInt8](), buffer = [UInt8](repeating: 0, count: 4096)
            while data.count < 65_536 {
                let count = read(descriptor, &buffer, buffer.count)
                guard count > 0 else { break }
                data += buffer.prefix(count)
            }
            return String(decoding: data, as: UTF8.self)
        }

        // The second copy: passes the question on, prints the answer for ssh and ends.
        static func relay() -> Int32? {
            guard let path = ProcessInfo.processInfo.environment[key] else { return nil }
            let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard with(path, { connect(descriptor, $0, $1) }) == 0 else { return 1 }
            let question = Array(CommandLine.arguments.dropFirst().joined(separator: " ").utf8)
            _ = question.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
            shutdown(descriptor, SHUT_WR)
            let text = receive(descriptor)
            guard !text.isEmpty else { return 1 }
            print(text)
            return 0
        }
    }

    static func answerQuestion() -> Int32? { Questions.relay() }
}
