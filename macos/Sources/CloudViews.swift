import SwiftUI

// Adds, changes or opens a connection to a server.
struct CloudSheet: View {
    let session: Session
    @Environment(\.dismiss) private var dismiss
    @State private var target = CloudTarget(service: .sftp)
    @State private var credentials = CloudCredentials()
    @State private var remember = true
    @State private var usesToken = false
    @State private var error: String?
    @State private var original: CloudTarget?

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Picker("Service", selection: $target.service) { ForEach(CloudTarget.Service.allCases) { Text(LocalizedStringKey($0.rawValue)).tag($0) } }
                    switch target.service {
                    case .s3:
                        TextField("Bucket", text: $target.bucket)
                        TextField("Region", text: $target.region, prompt: Text(verbatim: "us-east-1"))
                        TextField("Server", text: $target.endpoint, prompt: Text(verbatim: "Amazon S3"))
                    case .azure:
                        TextField("Storage account", text: $target.account)
                        TextField("Container", text: $target.bucket)
                        TextField("Server", text: $target.endpoint, prompt: Text(verbatim: "Microsoft Azure"))
                    case .sftp:
                        TextField("Server", text: $target.endpoint, prompt: Text(verbatim: "server.example.com"))
                    case .webdav:
                        TextField("Server", text: $target.endpoint, prompt: Text(verbatim: "https://cloud.example.com/dav"))
                    }
                    TextField("Folder", text: $target.prefix, prompt: target.service == .sftp ? Text("Home folder") : Text("Everything"))
                } footer: { Text(hint).font(.caption).foregroundStyle(.secondary) }
                Section {
                    switch target.service {
                    case .s3:
                        TextField("Access key", text: $credentials.user)
                        SecureField("Secret key", text: $credentials.secret)
                        Toggle("Use a session token", isOn: $usesToken)
                        if usesToken { SecureField("Session token", text: $credentials.token) }
                    case .azure: SecureField("Account key or shared access signature", text: $credentials.secret)
                    case .sftp:
                        TextField("User name", text: $target.account)
                        SecureField("Password", text: $credentials.secret, prompt: Text("Not needed with an SSH key"))
                    case .webdav:
                        TextField("User name", text: $credentials.user)
                        SecureField("Password", text: $credentials.secret)
                    }
                    Toggle("Save in the Keychain", isOn: $remember)
                }
                if let error { Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
            }.formStyle(.grouped)
            HStack {
                Text("Read-only. Files are never downloaded.").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Scan", action: scan).keyboardShortcut(.defaultAction).disabled(!complete)
            }.padding(20)
        }
        .frame(width: 520, height: 520)
        .onAppear {
            guard let saved = session.connection else { return }
            target = saved
            original = saved
            if let known = CloudCredentials.load(saved) { credentials = known; usesToken = !known.token.isEmpty }
        }
        .onChange(of: target.service) { error = nil }
    }

    private var hint: String {
        switch target.service {
        case .s3: String(localized: "Also works with services that use the S3 interface, such as Google Cloud Storage, Cloudflare R2, Backblaze B2 and MinIO. Enter their address under Server.")
        case .sftp: String(localized: "For servers and storage devices that you can reach with SSH. Your keys and settings from ~/.ssh also work. Start the folder with a slash to begin at the top of the server.")
        case .azure: String(localized: "Leave the server empty unless your account has an address of its own.")
        case .webdav: String(localized: "For Nextcloud, ownCloud and other WebDAV servers. Use an app password if your account has two-step verification.")
        }
    }

    private var complete: Bool {
        switch target.service {
        case .s3: !target.bucket.isEmpty && !credentials.user.isEmpty && !credentials.secret.isEmpty
        case .azure: !target.account.isEmpty && !target.bucket.isEmpty && !credentials.secret.isEmpty
        case .webdav, .sftp: !target.endpoint.isEmpty
        }
    }

    private func scan() {
        do {
            let place = try target.checked()
            var secret = credentials
            // Only keep what this service uses.
            if target.service == .azure || target.service == .sftp { secret.user = "" }
            if target.service != .s3 || !usesToken { secret.token = "" }
            if let original, original != place { CloudCredentials.forget(original) }
            if remember { try secret.save(place) } else { CloudCredentials.forget(place) }
            CloudTarget.save([place] + CloudTarget.load().filter { $0 != original && $0 != place })
            dismiss()
            session.scan(place, secret)
        } catch { self.error = error.localizedDescription }
    }
}

// Folders of cloud services on this Mac and saved connections to servers.
struct CloudSection: View {
    let session: Session
    @State private var connections = CloudTarget.load()

    static var folders: [Location] {
        let home = NSHomeDirectory(), drive = home + "/Library/Mobile Documents/com~apple~CloudDocs", storage = home + "/Library/CloudStorage"
        var result = [Location]()
        if Cleanup.exists(drive) { result.append(Location(path: drive, name: "iCloud Drive", icon: NSWorkspace.shared.icon(forFile: drive))) }
        for name in ((try? FileManager.default.contentsOfDirectory(atPath: storage)) ?? []).sorted() where !name.hasPrefix(".") {
            result.append(Location(path: storage + "/" + name, name: FileManager.default.displayName(atPath: storage + "/" + name), icon: NSWorkspace.shared.icon(forFile: storage + "/" + name)))
        }
        return result
    }

    var body: some View {
        VStack(spacing: 0) {
            ForEach(connections) { target in
                HStack(spacing: 12) {
                    Image(systemName: target.service == .sftp ? "server.rack" : "cloud").font(.title3).foregroundStyle(.secondary).frame(width: 38)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(target.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                        Text(LocalizedStringKey(target.service.rawValue)).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Menu("More", systemImage: "ellipsis.circle") {
                        Button("Edit…") { edit(target) }
                        Button("Remove Connection", role: .destructive) {
                            CloudCredentials.forget(target)
                            connections.removeAll { $0 == target }
                            CloudTarget.save(connections)
                        }
                    }.labelStyle(.iconOnly).menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    Button("Scan", systemImage: "arrow.forward.circle.fill") {
                        if let secret = CloudCredentials.load(target) { session.scan(target, secret) } else { edit(target) }
                    }.labelStyle(.iconOnly).buttonStyle(.borderless).font(.title3).help("Scan \(target.name)")
                }.padding(.leading, 42).padding(.trailing, 14).padding(.vertical, 7)
                Divider().padding(.leading, 82)
            }
            Button { edit(nil) } label: {
                HStack(spacing: 12) {
                    Image(systemName: "plus").font(.title3).frame(width: 38)
                    Text("Add Server…")
                    Spacer()
                }.padding(.leading, 42).padding(.trailing, 14).padding(.vertical, 9).contentShape(.rect)
            }.buttonStyle(.plain).foregroundStyle(.tint)
        }
        .onChange(of: session.sheet == nil) { connections = CloudTarget.load() }
    }

    private func edit(_ target: CloudTarget?) {
        session.connection = target
        session.sheet = .cloud
    }
}
