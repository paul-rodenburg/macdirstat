import AppKit
import SwiftUI

enum LaunchRecovery {
    static func begin() -> Bool {
        let defaults = UserDefaults.standard
        let version = VersionNote.current
        let count = defaults.string(forKey: "launching") == version ? defaults.integer(forKey: "attempts") : 0
        defaults.set(version, forKey: "launching")
        defaults.set(count + 1, forKey: "attempts")
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { finish() }
        return count >= 2 && defaults.string(forKey: "lastWorking") != nil && defaults.string(forKey: "lastWorking") != version
    }

    static func finish() {
        let defaults = UserDefaults.standard
        defaults.set(VersionNote.current, forKey: "lastWorking")
        defaults.removeObject(forKey: "attempts")
    }
}

// A GitHub release with the two macOS files: the disk image and the signed update feed.
struct MacRelease: Decodable, Identifiable {
    struct Asset: Decodable { let name: String }
    let tag_name: String
    let published_at: String?
    let body: String?
    let draft: Bool
    let prerelease: Bool
    let assets: [Asset]
    var id: String { tag_name }
    // Tags can be shorter than the build version, so the file name decides.
    var build: String? {
        assets.lazy.compactMap { $0.name.wholeMatch(of: /MacDirStat-(\d+\.\d+\.\d+)-macOS\.dmg/).map { String($0.1) } }.first
    }
    var files: URL { Updates.releases.appendingPathComponent("download/" + id) }
    var feed: URL { files.appendingPathComponent("appcast.xml") }

    static var current: String { Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0.0.0" }
    static func older(_ first: String, _ second: String) -> Bool { first.compare(second, options: .numeric) == .orderedAscending }

    // Versions before 1.3 need macOS 26.
    static func runs(_ build: String, on system: Int) -> Bool { system >= 26 || !older(build, "1.3.0") }

    // Newest first. Releases that only contain Windows files are left out.
    static func parse(_ data: Data, prereleases: Bool) throws -> (releases: [MacRelease], count: Int) {
        let all = try JSONDecoder().decode([MacRelease].self, from: data)
        let usable = all.filter { release in
            !release.draft && (!release.prerelease || prereleases) && release.build != nil && release.assets.contains { $0.name == "appcast.xml" }
        }
        return (usable.sorted { older($1.build!, $0.build!) }, all.count)
    }

    static func list() async throws -> [MacRelease] {
        let beta = UserDefaults.standard.bool(forKey: "prereleases")
        var result = [MacRelease]()
        var page = 1
        while true {
            var request = URLRequest(url: URL(string: "\(Updates.api)?per_page=100&page=\(page)")!, timeoutInterval: 20)
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.cachePolicy = .reloadIgnoringLocalCacheData
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw AppError(String(localized: "Could not read the public GitHub releases.")) }
            let (releases, count) = try parse(data, prereleases: beta)
            result += releases
            if count < 100 { return result.sorted { older($1.build!, $0.build!) } }
            page += 1
        }
    }

    // The notes of every release after the installed build, up to and including the newest one. Newest first.
    static func notes(_ releases: [MacRelease], after installed: String, upTo newest: String) -> [VersionNote] {
        releases.filter { release in
            guard let build = release.build else { return false }
            return older(installed, build) && !older(newest, build)
        }
        .sorted { older($1.build!, $0.build!) }
        .compactMap { release in
            // The build 1.2.0 is shown as 1.2, as in versions.md.
            let build = release.build!, version = build.hasSuffix(".0") ? String(build.dropLast(2)) : build
            var lines = (release.body ?? "").components(separatedBy: .newlines)
            // The version is shown above the notes already.
            if let first = lines.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }),
               lines[first].wholeMatch(of: /\s*#+\s*v?\d+(\.\d+)+\s*/) != nil { lines.removeSubrange(...first) }
            let text = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : VersionNote(version: version, markdown: text)
        }
    }

    var image: URL? {
        guard let build else { return nil }
        return files.appendingPathComponent("MacDirStat-\(build)-macOS.dmg")
    }

    // Opens the replaced app after this process has quit.
    @MainActor static func relaunch(_ app: URL, fresh: Bool) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        var arguments = ["-c", "while kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; shift; exec /usr/bin/open -n \"$@\"", "sh",
                         String(ProcessInfo.processInfo.processIdentifier), app.path]
        let token = UUID().uuidString
        if fresh { arguments += ["--env", FreshInstall.environmentKey + "=" + token] }
        process.arguments = arguments
        try process.run()
        if fresh { FreshInstall.authorize(token) }
        // The open sheet would block quitting.
        for window in NSApp.windows { window.preventsApplicationTerminationWhenModal = false }
        NSApp.terminate(nil)
    }
}

struct VersionBrowser: View {
    let updates: Updates
    @Environment(\.dismiss) private var dismiss
    @State private var versions = [MacRelease]()
    // A nil selection always represents the installed build, even offline.
    @State private var selection: String?
    @State private var message = ""
    @State private var loading = true
    @State private var task: Task<Void, Never>?
    @State private var confirmFresh = false

    private var earlier: [MacRelease] {
        let system = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        return versions.filter { $0.build.map { MacRelease.older($0, MacRelease.current) && MacRelease.runs($0, on: system) } == true }
    }
    private var selected: MacRelease? { versions.first { $0.id == selection } }
    private var busy: Bool { task != nil || loading }
    private var blocked: Bool { DeletionQueue.shared.running || updates.pendingInstall }
    private var warning: String {
        String(localized: "MacDirStat will restart and erase its settings, caches, scan history, schedules, saved connections and their Keychain passwords. Your files and exported reports will stay on disk.")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(String(localized: "Earlier Versions")).font(.title2.bold())
            Picker(String(localized: "Version"), selection: $selection) {
                Text(MacRelease.current + " · " + String(localized: "Current version")).tag(String?.none)
                ForEach(earlier) { item in
                    Text((item.build ?? item.id) + (item.prerelease ? " · Prerelease" : "") + " · " + (item.published_at.map { String($0.prefix(10)) } ?? "")).tag(Optional(item.id))
                }
            }.disabled(busy)
            ScrollView {
                MarkdownText(selected?.body ?? (selection == nil ? VersionNote.history().first?.markdown : nil) ?? "")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            VStack(alignment: .leading, spacing: 4) {
                if selection == nil {
                    Text(warning)
                } else {
                    if VersionInstaller.isDevelopment {
                        Text(String(localized: "This replaces the development build with the release app.")).bold()
                    }
                    Text(String(localized: "MacDirStat downloads this version and restarts. Open scans close. Automatic updates are turned off so it stays installed."))
                }
            }.font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if blocked {
                Text(String(localized: "Finish the pending update or deletion first.")).foregroundStyle(.secondary)
            } else if !message.isEmpty {
                Text(message).foregroundStyle(.secondary)
            }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button(String(localized: "Close")) { task?.cancel(); dismiss() }.keyboardShortcut(.cancelAction)
                if let selected {
                    Button(String(localized: "Restore")) { install(selected, fresh: false) }.keyboardShortcut(.defaultAction).disabled(busy || blocked)
                } else {
                    Button(String(localized: "Fresh Install…"), role: .destructive) { confirmFresh = true }.disabled(busy || blocked)
                }
            }
        }
        .padding(22).frame(width: 520, height: 440)
        .onDisappear { task?.cancel() }
        .alert(String(localized: "Reinstall MacDirStat and erase its data?"), isPresented: $confirmFresh) {
            Button(String(localized: "Cancel"), role: .cancel) {}
            Button(String(localized: "Erase and Reinstall"), role: .destructive) {
                // A development build can have the same version as a published
                // release but has a different identity and its own preferences.
                let current = VersionInstaller.isDevelopment ? nil : versions.first { $0.build == MacRelease.current }
                install(current, fresh: true)
            }
        } message: { Text(warning) }
        .task {
            defer { loading = false }
            do {
                versions = try await MacRelease.list()
                selection = earlier.first?.id
                if selection == nil { message = String(localized: "No earlier versions were found on GitHub.") }
            } catch { message = error.localizedDescription }
        }
    }

    private func install(_ release: MacRelease?, fresh: Bool) {
        guard !busy, !blocked else { return }
        message = release == nil ? String(localized: "Verifying and preparing update…") : String(localized: "Downloading update…")
        task = Task {
            defer { task = nil }
            do {
                let app = Bundle.main.bundleURL
                let installer = try VersionInstaller()
                let staged = try await installer.prepare(over: app, feed: release?.feed, image: release?.image,
                                                         build: release?.build ?? MacRelease.current)
                defer { staged.cleanUp() }
                try Task.checkCancellation()
                guard !blocked else { message = ""; return }
                try staged.replace(app)
                if !fresh { updates.disableAfterRestore() }
                try MacRelease.relaunch(app, fresh: fresh)
            } catch { message = error.localizedDescription }
        }
    }
}
