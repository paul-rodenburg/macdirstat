import CryptoKit
import Foundation
import Security

// A place on a server. It never holds a password, so it can be saved and shown.
struct CloudTarget: Codable, Hashable, Identifiable {
    enum Service: String, Codable, CaseIterable, Identifiable {
        case sftp = "SFTP (SSH)", s3 = "S3", azure = "Azure Blob Storage", webdav = "WebDAV"
        var id: Self { self }
    }

    var service = Service.s3
    // Empty for the servers of Amazon and Microsoft.
    var endpoint = ""
    var region = ""
    // The storage account of Azure.
    var account = ""
    // The bucket or container.
    var bucket = ""
    // A folder inside it, without slashes around it.
    var prefix = ""

    var id: String { name + " " + endpoint + " " + region }

    // The name of the scan and the start of each path in it.
    var name: String {
        let place = switch service {
        case .s3: "s3://" + bucket
        case .azure: "azure://" + account + "/" + bucket
        case .webdav: endpoint
        case .sftp: "sftp://" + (account.isEmpty ? "" : account + "@") + endpoint
        }
        if service == .sftp { return prefix.isEmpty ? place : place + (prefix.hasPrefix("/") ? "" : "/~/") + prefix }
        return prefix.isEmpty ? place : place + "/" + prefix
    }

    // Removes spaces and slashes that don’t matter, and explains what is wrong.
    func checked() throws -> CloudTarget {
        var result = self
        func trim(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
        func path(_ text: String) -> String { trim(text).trimmingCharacters(in: ["/"]) }
        result.endpoint = trim(endpoint)
        while result.endpoint.hasSuffix("/") { result.endpoint.removeLast() }
        (result.region, result.account, result.bucket, result.prefix) = (trim(region), trim(account), path(bucket), path(prefix))
        if service == .sftp {
            if let match = result.endpoint.wholeMatch(of: /(?:(?:sftp|ssh):\/\/)?(?:([^@\/]+)@)?(.+)/) {
                if let user = match.output.1 { result.account = String(user) }
                result.endpoint = String(match.output.2)
            }
            guard SFTPScanner.address(result.endpoint) != nil else { throw AppError(String(localized: "Enter the name or address of the server.")) }
            guard result.account.isEmpty || result.account.wholeMatch(of: /[A-Za-z0-9_][^\s\/:]*/) != nil else { throw AppError(String(localized: "Enter the user name of the server.")) }
            // Here a slash makes a difference: folders without one are in the home folder.
            result.prefix = trim(prefix)
            while result.prefix.count > 1, result.prefix.hasSuffix("/") { result.prefix.removeLast() }
            if result.prefix.hasPrefix("~/") { result.prefix.removeFirst(2) } else if result.prefix == "~" { result.prefix = "" }
            return result
        }
        if service == .webdav, let parts = URLComponents(string: result.endpoint), parts.path.count > 1, result.prefix.isEmpty {
            // The address can include the folder.
            result.prefix = path(parts.path)
            result.endpoint = String(result.endpoint.dropLast(parts.percentEncodedPath.count))
        }
        if !result.endpoint.isEmpty || service == .webdav {
            guard let parts = URLComponents(string: result.endpoint), let host = parts.host, !host.isEmpty, ["https", "http"].contains(parts.scheme?.lowercased() ?? ""),
                  parts.user == nil, parts.query == nil, parts.fragment == nil else { throw AppError(String(localized: "Enter a server address that starts with https://.")) }
            guard parts.scheme?.lowercased() == "https" || Self.isLocal(host) else { throw AppError(String(localized: "MacDirStat only uses http:// for servers in your own network. Use https:// for this server.")) }
        }
        if service == .s3 || service == .azure {
            guard result.bucket.wholeMatch(of: /[A-Za-z0-9$][A-Za-z0-9._-]*/) != nil else { throw AppError(service == .s3 ? String(localized: "Enter the name of the bucket.") : String(localized: "Enter the name of the container.")) }
        }
        if service == .s3 {
            if result.region.isEmpty { result.region = "us-east-1" }
            guard result.region.wholeMatch(of: /[A-Za-z0-9-]+/) != nil else { throw AppError(String(localized: "The region can only have letters, numbers and hyphens.")) }
        }
        if service == .azure { guard result.account.wholeMatch(of: /[a-z0-9]{3,24}/) != nil else { throw AppError(String(localized: "Enter the name of the storage account.")) } }
        return result
    }

    static func isLocal(_ host: String) -> Bool {
        let host = host.lowercased().trimmingCharacters(in: ["[", "]"])
        if host == "localhost" || host == "::1" || host.hasSuffix(".local") || !host.contains(".") && !host.contains(":") { return true }
        let parts = host.split(separator: ".").compactMap { UInt8($0) }
        guard parts.count == 4, host.split(separator: ".").count == 4 else { return host.hasPrefix("fe80:") || host.hasPrefix("fd") && host.contains(":") }
        return parts[0] == 127 || parts[0] == 10 || parts[0] == 192 && parts[1] == 168 || parts[0] == 172 && (16...31).contains(parts[1]) || parts[0] == 169 && parts[1] == 254
    }

    var server: String {
        if !endpoint.isEmpty { return endpoint }
        return service == .s3 ? "https://s3.\(region).amazonaws.com" : "https://\(account).blob.core.windows.net"
    }

    static func load() -> [CloudTarget] { UserDefaults.standard.data(forKey: "connections").flatMap { try? JSONDecoder().decode([CloudTarget].self, from: $0) } ?? [] }
    static func save(_ items: [CloudTarget]) { UserDefaults.standard.set(try? JSONEncoder().encode(items), forKey: "connections") }
}

// The access key of S3, the account key of Azure or the name and password of a WebDAV server. Saved in the Keychain.
struct CloudCredentials: Codable, Equatable {
    var user = ""
    var secret = ""
    var token = ""

    private static func query(_ target: CloudTarget) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "MacDirStat Cloud Storage", kSecAttrAccount: target.id]
    }

    static func load(_ target: CloudTarget) -> CloudCredentials? {
        var result: CFTypeRef?
        guard SecItemCopyMatching(query(target).merging([kSecReturnData: true]) { $1 } as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(CloudCredentials.self, from: data)
    }

    func save(_ target: CloudTarget) throws {
        let data = try JSONEncoder().encode(self)
        var status = SecItemUpdate(Self.query(target) as CFDictionary, [kSecValueData: data] as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(Self.query(target).merging([kSecValueData: data, kSecAttrLabel: "MacDirStat: " + target.name]) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw AppError(String(localized: "The password could not be saved in the Keychain.") + " " + (SecCopyErrorMessageString(status, nil) as String? ?? "")) }
    }

    @discardableResult
    static func forget(_ target: CloudTarget) -> OSStatus { SecItemDelete(query(target) as CFDictionary) }
}

// Lists the files on a server. It only reads names, sizes and dates and never downloads or changes a file.
final class CloudScanner: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    struct Entry: Equatable {
        // The path inside the bucket. Folders end with a slash.
        var key: String
        var size: Int64 = 0
        var modified: Int64 = 0
        var isFolder: Bool { key.utf8.last == UInt8(ascii: "/") }
    }

    private let target: CloudTarget
    private let credentials: CloudCredentials
    private let options: ScanOptions
    private let progress: TaskProgress
    private var session: URLSession!

    init(_ target: CloudTarget, _ credentials: CloudCredentials, options: ScanOptions = ScanOptions(), progress: TaskProgress) {
        self.target = target
        self.credentials = credentials
        self.options = options
        self.progress = progress
        super.init()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCredentialStorage = nil
        configuration.httpMaximumConnectionsPerHost = 8
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }

    func scan() async throws -> FileTree {
        defer { session.invalidateAndCancel() }
        let builder = CloudTree(target, options)
        switch target.service {
        case .s3: try await listS3(builder)
        case .azure: try await listAzure(builder)
        case .webdav: try await listWebDAV(builder)
        case .sftp: throw URLError(.unsupportedURL)
        }
        return builder.finish()
    }

    // MARK: Requests

    // Passwords only go to the server that the person entered, never to one that it points to.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? { nil }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let method = challenge.protectionSpace.authenticationMethod
        if method == NSURLAuthenticationMethodServerTrust { return (.performDefaultHandling, nil) }
        guard target.service == .webdav, !credentials.user.isEmpty, challenge.previousFailureCount == 0,
              [NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest].contains(method) else { return (.rejectProtectionSpace, nil) }
        return (.useCredential, URLCredential(user: credentials.user, password: credentials.secret, persistence: .forSession))
    }

    private func send(_ make: () throws -> URLRequest, expected: Int = 200) async throws -> (Data, HTTPURLResponse) {
        for attempt in 0... {
            if progress.isCancelled { throw CancellationError() }
            do {
                let (data, response) = try await session.data(for: make())
                guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
                if response.statusCode == expected { return (data, response) }
                // A busy server often works again after a short wait.
                guard [429, 500, 502, 503, 504].contains(response.statusCode), attempt < 3 else { throw Self.failure(response, data) }
            } catch let error as URLError {
                guard [.timedOut, .networkConnectionLost].contains(error.code), attempt < 3 else { throw error }
            }
            try await Task.sleep(for: .milliseconds(400 << attempt))
        }
        throw URLError(.unknown)
    }

    private static func failure(_ response: HTTPURLResponse, _ data: Data) -> AppError {
        let parser = Response(data.prefix(64 * 1024))
        let detail = [parser.root?.child("Code")?.text, parser.root?.child("Message")?.text].compactMap { $0 }.joined(separator: ": ")
        let text = switch response.statusCode {
        case 401, 403: String(localized: "The server refused access. Check the name, the password and the permissions.")
        case 404: String(localized: "This location doesn’t exist on the server.")
        case 300..<400: String(localized: "The server uses another address. Check the server address and the region.")
        default: String(localized: "The server reported a problem.")
        }
        return AppError(text + "\n\nHTTP \(response.statusCode)" + (detail.isEmpty ? "" : " · " + detail.prefix(300)))
    }

    // Everything except letters, numbers and four signs. The signature depends on exactly this form.
    static func encode(_ text: String, slashes: Bool = false) -> String {
        var result = ""
        for byte in text.utf8 {
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "0")...UInt8(ascii: "9"),
                 UInt8(ascii: "-"), UInt8(ascii: "_"), UInt8(ascii: "."), UInt8(ascii: "~"): result.unicodeScalars.append(Unicode.Scalar(byte))
            case UInt8(ascii: "/") where slashes: result += "/"
            default: result += String(format: "%%%02X", byte)
            }
        }
        return result
    }

    private static func query(_ items: [String: String]) -> String {
        items.map { (encode($0), encode($1)) }.sorted { $0.0 < $1.0 }.map { $0 + "=" + $1 }.joined(separator: "&")
    }

    private static func hex(_ bytes: some Sequence<UInt8>) -> String { bytes.map { String(format: "%02x", $0) }.joined() }

    private static func hmac(_ text: String, _ key: some ContiguousBytes) -> SymmetricKey {
        SymmetricKey(data: Data(HMAC<SHA256>.authenticationCode(for: Data(text.utf8), using: SymmetricKey(data: key))))
    }

    private static func text(_ date: Date, _ format: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = format
        return formatter.string(from: date)
    }

    // MARK: S3

    // AWS Signature Version 4. Other services with an S3 interface use it, too.
    static func signS3(_ url: String, path: String, query: String, region: String, _ credentials: CloudCredentials, date: Date) throws -> URLRequest {
        guard let address = URL(string: url + path + "?" + query), let host = address.host(percentEncoded: true) else { throw URLError(.badURL) }
        let day = text(date, "yyyyMMdd"), time = text(date, "yyyyMMdd'T'HHmmss'Z'"), payload = hex(SHA256.hash(data: Data()))
        let base = URLComponents(string: url)?.percentEncodedPath ?? ""
        var headers = [("host", address.port.map { "\(host):\($0)" } ?? host), ("x-amz-content-sha256", payload), ("x-amz-date", time)]
        if !credentials.token.isEmpty { headers.append(("x-amz-security-token", credentials.token)) }
        let names = headers.map(\.0).joined(separator: ";")
        let canonical = ["GET", base + path, query, headers.map { $0 + ":" + $1 + "\n" }.joined(), names, payload].joined(separator: "\n")
        let scope = "\(day)/\(region)/s3/aws4_request"
        let message = ["AWS4-HMAC-SHA256", time, scope, hex(SHA256.hash(data: Data(canonical.utf8)))].joined(separator: "\n")
        var key = SymmetricKey(data: Data(("AWS4" + credentials.secret).utf8))
        for part in [day, region, "s3", "aws4_request"] { key = hmac(part, key) }
        var request = URLRequest(url: address)
        for (name, value) in headers.dropFirst() { request.setValue(value, forHTTPHeaderField: name) }
        request.setValue("AWS4-HMAC-SHA256 Credential=\(credentials.user)/\(scope), SignedHeaders=\(names), Signature=\(hex(hmac(message, key).withUnsafeBytes { Array($0) }))", forHTTPHeaderField: "Authorization")
        return request
    }

    private func listS3(_ builder: CloudTree) async throws {
        var token: String?, seen = Set<String>()
        repeat {
            var items = ["list-type": "2", "encoding-type": "url", "max-keys": "1000"]
            if !target.prefix.isEmpty { items["prefix"] = target.prefix + "/" }
            if let token { items["continuation-token"] = token }
            let query = Self.query(items), path = "/" + Self.encode(target.bucket)
            let (data, _) = try await send { try Self.signS3(target.server, path: path, query: query, region: target.region, credentials, date: Date()) }
            guard let root = Response(data).root, root.name == "ListBucketResult" else { throw AppError(String(localized: "This server didn’t answer with a list of files.")) }
            for item in root.children where item.name == "Contents" {
                guard let name = item.child("Key")?.text.replacingOccurrences(of: "+", with: " ").removingPercentEncoding, let size = item.child("Size").flatMap({ Int64($0.text) }) else { builder.incomplete(); continue }
                builder.add(Entry(key: name, size: size, modified: Self.date(item.child("LastModified")?.text)))
            }
            progress.count(builder.files)
            let next = root.child("NextContinuationToken")?.text
            guard root.child("IsTruncated")?.text == "true" else { return }
            // Coming back to an earlier page would never end.
            guard let next, seen.insert(next).inserted else { throw AppError(String(localized: "This server didn’t answer with a list of files.")) }
            token = next
        } while !progress.isCancelled
        throw CancellationError()
    }

    // MARK: Azure

    static func signAzure(_ url: String, account: String, container: String, items: [String: String], _ credentials: CloudCredentials, date: Date) throws -> URLRequest {
        let path = "/" + encode(container)
        // A shared access signature is part of the address. An account key signs each request.
        let shared = credentials.secret.contains("sig=")
        let extra = shared ? "&" + credentials.secret.trimmingCharacters(in: ["?", "&"]) : ""
        guard let address = URL(string: url + path + "?" + query(items) + extra) else { throw URLError(.badURL) }
        var request = URLRequest(url: address)
        let time = text(date, "EEE, dd MMM yyyy HH:mm:ss 'GMT'"), version = "2021-08-06"
        request.setValue(time, forHTTPHeaderField: "x-ms-date")
        request.setValue(version, forHTTPHeaderField: "x-ms-version")
        guard !shared else { return request }
        guard let key = Data(base64Encoded: credentials.secret) else { throw AppError(String(localized: "The account key isn’t complete. Copy it again from the Azure portal.")) }
        let resource = "/" + account + (URLComponents(string: url)?.percentEncodedPath ?? "") + path
        let message = "GET" + String(repeating: "\n", count: 12) + "x-ms-date:\(time)\nx-ms-version:\(version)\n" + resource + items.sorted { $0.key < $1.key }.map { "\n\($0):\($1)" }.joined()
        let code = HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: SymmetricKey(data: key))
        request.setValue("SharedKey \(account):\(Data(code).base64EncodedString())", forHTTPHeaderField: "Authorization")
        return request
    }

    private func listAzure(_ builder: CloudTree) async throws {
        var marker: String?, seen = Set<String>()
        repeat {
            var items = ["restype": "container", "comp": "list", "maxresults": "5000"]
            if !target.prefix.isEmpty { items["prefix"] = target.prefix + "/" }
            if let marker { items["marker"] = marker }
            let (data, _) = try await send { try Self.signAzure(target.server, account: target.account, container: target.bucket, items: items, credentials, date: Date()) }
            guard let root = Response(data).root, root.name == "EnumerationResults" else { throw AppError(String(localized: "This server didn’t answer with a list of files.")) }
            for item in root.child("Blobs")?.children ?? [] where item.name == "Blob" {
                guard let label = item.child("Name"), let name = label.encoded ? label.text.removingPercentEncoding : label.text, let details = item.child("Properties") else { builder.incomplete(); continue }
                let folder = details.child("ResourceType")?.text == "directory"
                builder.add(Entry(key: folder ? name + "/" : name, size: details.child("Content-Length").flatMap { Int64($0.text) } ?? 0, modified: Self.date(details.child("Last-Modified")?.text)))
            }
            progress.count(builder.files)
            let next = root.child("NextMarker")?.text ?? ""
            if next.isEmpty { return }
            guard seen.insert(next).inserted else { throw AppError(String(localized: "This server didn’t answer with a list of files.")) }
            marker = next
        } while !progress.isCancelled
        throw CancellationError()
    }

    // MARK: WebDAV

    private static let question = Data("""
    <?xml version="1.0" encoding="utf-8"?><propfind xmlns="DAV:"><prop><resourcetype/><getcontentlength/><getlastmodified/></prop></propfind>
    """.utf8)

    // Servers rarely allow listing everything at once, so ask for each folder.
    private func listWebDAV(_ builder: CloudTree) async throws {
        let base = target.prefix.isEmpty ? "" : target.prefix + "/"
        var waiting = [base], seen: Set<String> = [base]
        try await withThrowingTaskGroup(of: (String, [Entry]?).self) { group in
            var active = 0
            while !waiting.isEmpty || active > 0 {
                if progress.isCancelled { throw CancellationError() }
                while active < 6, let folder = waiting.popLast() {
                    active += 1
                    group.addTask { [self] in
                        do { return (folder, try await webDAVFolder(folder)) } catch let error as AppError where folder != base { _ = error; return (folder, nil) }
                    }
                }
                guard let (folder, entries) = try await group.next() else { break }
                active -= 1
                guard let entries else { builder.unreadable(folder); continue }
                for entry in entries {
                    builder.add(entry)
                    guard entry.isFolder, seen.insert(entry.key).inserted else { continue }
                    // A folder can contain itself through a link.
                    if entry.key.dropping(base).pathParts.count <= 100 { waiting.append(entry.key) } else { builder.unreadable(entry.key) }
                }
                progress.count(builder.files)
            }
        }
    }

    private func webDAVFolder(_ folder: String) async throws -> [Entry] {
        let (data, _) = try await send({
            guard let url = URL(string: target.server + "/" + Self.encode(folder, slashes: true)) else { throw URLError(.badURL) }
            var request = URLRequest(url: url)
            request.httpMethod = "PROPFIND"
            request.httpBody = Self.question
            request.setValue("1", forHTTPHeaderField: "Depth")
            request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
            return request
        }, expected: 207)
        guard let root = Response(data).root, root.name == "multistatus" else { throw AppError(String(localized: "This server didn’t answer with a list of files.")) }
        var result = [Entry]()
        for item in root.children where item.name == "response" {
            guard let link = item.child("href")?.text.trimmingCharacters(in: .whitespacesAndNewlines) else { continue }
            // The link is a path or a whole address.
            let encoded = link.hasPrefix("/") ? link : URLComponents(string: link)?.percentEncodedPath ?? ""
            guard let path = encoded.removingPercentEncoding?.utf8.drop(while: { $0 == UInt8(ascii: "/") }) else { continue }
            let details = item.children.filter { $0.name == "propstat" }.compactMap { $0.child("prop") }
            func value(_ name: String) -> Response.Element? { details.lazy.compactMap { $0.child(name) }.first { !$0.text.isEmpty || !$0.children.isEmpty } }
            let isFolder = value("resourcetype")?.child("collection") != nil
            var key = String(decoding: path, as: UTF8.self)
            if isFolder, key.utf8.last != UInt8(ascii: "/"), !key.isEmpty { key += "/" }
            // The folder itself is also in its list. Items from elsewhere don’t belong here.
            guard key != folder, key.startsExactly(with: folder), !key.utf8.dropFirst(folder.utf8.count).dropLast(isFolder ? 1 : 0).contains(UInt8(ascii: "/")) else { continue }
            result.append(Entry(key: key, size: isFolder ? 0 : value("getcontentlength").flatMap { Int64($0.text) } ?? 0, modified: Self.date(value("getlastmodified")?.text)))
        }
        return result
    }

    private static let dates = NSLock()
    private static let web: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter
    }()

    static func date(_ text: String?) -> Int64 {
        guard let text else { return 0 }
        var parts = tm()
        if strptime(text, "%Y-%m-%dT%H:%M:%S", &parts) != nil { return Int64(timegm(&parts)) }
        return dates.withLock { web.date(from: text) }.map { Int64($0.timeIntervalSince1970) } ?? 0
    }

    // Reads an answer into a small tree. Links to other documents are not followed.
    final class Response: NSObject, XMLParserDelegate {
        final class Element {
            let name: String
            let encoded: Bool
            var text = ""
            var children = [Element]()
            init(_ name: String, encoded: Bool) { self.name = name; self.encoded = encoded }
            func child(_ name: String) -> Element? { children.first { $0.name == name } }
        }
        private(set) var root: Element?
        private var open = [Element]()

        init(_ data: Data) {
            super.init()
            let parser = XMLParser(data: data)
            parser.delegate = self
            parser.shouldProcessNamespaces = true
            parser.shouldResolveExternalEntities = false
            if !parser.parse() { root = nil }
        }

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
            let element = Element(name, encoded: attributes["Encoded"] == "true")
            if let last = open.last { last.children.append(element) } else { root = element }
            open.append(element)
            if open.count > 64 { parser.abortParsing() }
        }
        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) { open.removeLast() }
        func parser(_ parser: XMLParser, foundCharacters text: String) { open.last?.text += text }
        func parser(_ parser: XMLParser, foundCDATA data: Data) { open.last?.text += String(decoding: data, as: UTF8.self) }
    }
}

// Turns a flat list of paths into folders.
final class CloudTree {
    private let options: ScanOptions
    private let tree: FileTree
    private let base: String
    private var folders = [String: Node]()
    private var types: [String: Int32] = ["": 0]
    private var skipped = Set<String>()
    private(set) var files = 0

    convenience init(_ target: CloudTarget, _ options: ScanOptions) { self.init(name: target.name, base: target.prefix.isEmpty ? "" : target.prefix + "/", options) }

    init(name: String, base: String, _ options: ScanOptions) {
        self.options = options
        self.base = base
        let root = Node.make(name, .volume)
        root.flags = .root
        tree = FileTree(root: root)
        folders[base] = root
    }

    func has(_ folder: String) -> Bool { folders[folder] != nil }
    func incomplete() { tree.incomplete = true }
    func unreadable(_ folder: String) {
        folders[folder]?.flags.insert(.unreadable)
        tree.incomplete = true
    }

    // Returns nil for a folder that the scan settings leave out.
    private func folder(_ key: String) -> Node? {
        if let node = folders[key] { return node }
        var node = folders[base]!, start = key.utf8.index(key.startIndex, offsetBy: base.utf8.count), depth = 1
        while let slash = key.utf8[start...].firstIndex(of: UInt8(ascii: "/")) {
            let next = key.utf8.index(after: slash), path = String(decoding: key.utf8[..<next], as: UTF8.self)
            depth += 1
            if let known = folders[path] { node = known } else {
                if skipped.contains(path) { return nil }
                guard depth < FileTree.deepest else { incomplete(); return nil }
                guard let name = accepted(String(decoding: key.utf8[start..<slash], as: UTF8.self), in: node) else { skipped.insert(path); return nil }
                let folder = Node.make(name, .folder)
                folder.parent = node
                node.children.append(folder)
                folders[path] = folder
                node = folder
            }
            start = next
        }
        return node
    }

    private func accepted(_ name: String, in parent: Node) -> String? {
        // Object names can have empty parts, as in "a//b".
        let name = name.isEmpty ? String(localized: "(No name)") : name
        if options.skipHidden && name.hasPrefix(".") || options.isExcluded(name, parent.path + "/" + name) { return nil }
        return name
    }

    func add(_ entry: CloudScanner.Entry) {
        // Some servers ignore which folder was asked for, or report sizes that can’t be right.
        guard entry.key.startsExactly(with: base) else { return }
        guard entry.size >= 0 else { return incomplete() }
        if entry.isFolder {
            folder(entry.key)?.modified = entry.modified
            // Some tools save an object for the folder itself. It rarely has a size.
            if entry.size == 0 { return }
        }
        let bytes = entry.key.utf8, cut = bytes.lastIndex(of: UInt8(ascii: "/")).map(bytes.index(after:)) ?? bytes.startIndex
        guard entry.size >= options.minimumSize, let parent = folder(String(decoding: bytes[..<cut], as: UTF8.self)), let name = accepted(String(decoding: bytes[cut...], as: UTF8.self), in: parent) else { return }
        let node = Node.make(name, .file)
        node.parent = parent
        (node.physical, node.logical, node.modified) = (entry.size, entry.size, entry.modified)
        let suffix = Node.fileExtension(name)
        if types[suffix] == nil { types[suffix] = Int32(tree.extensions.count); tree.extensions.append(suffix) }
        node.type = types[suffix]!
        parent.children.append(node)
        files += 1
    }

    func finish() -> FileTree {
        withLargeStack { [tree] in tree.recompute(logical: true, free: false, unknown: false) }
        return tree
    }
}
