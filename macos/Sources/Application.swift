import AppKit
import SwiftUI

struct ScanRequest: Codable, Hashable {
    var id = UUID()
    let paths: [String]
}

// Sends folders from Finder, the Dock and Services to a window.
@MainActor
final class Router {
    static let shared = Router()
    private var sessions: [Session] = []
    var openWindow: ((ScanRequest) -> Void)?
    private var pending: [URL] = []

    var hasScans: Bool { sessions.contains { $0.phase == .ready && $0.tree?.imported == false } }

    func add(_ session: Session) {
        if !sessions.contains(where: { $0 === session }) { sessions.append(session) }
    }

    func remove(_ session: Session) { sessions.removeAll { $0 === session } }

    func openPending(in session: Session) {
        guard !pending.isEmpty else { return }
        let urls = pending
        pending = []
        open(urls, in: session)
    }

    func open(_ urls: [URL], in target: Session? = nil) {
        let files = urls.filter(\.isFileURL)
        guard !files.isEmpty else { return }
        guard let session = target ?? sessions.first(where: { $0.window?.isKeyWindow == true }) ?? sessions.last else {
            // Without a scan window, open one that takes these files. During launch a window may already be on its way.
            pending += files
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                if self.sessions.isEmpty, !self.pending.isEmpty { self.openWindow?(ScanRequest(paths: [])) }
            }
            return
        }
        let folders = files.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }.map(\.path)
        if !folders.isEmpty { scan(folders, newWindow: !session.isBlank, in: session) }
        else if let report = files.first, ["csv", "json"].contains(report.pathExtension.lowercased()) {
            if session.isBlank { session.openReport(report) } else { session.error = "Choose New Scan first, then open the report." }
        } else { session.error = "Drop a folder, a disk or a saved scan report." }
    }

    func scan(_ paths: [String], newWindow: Bool, in session: Session? = nil) {
        if !newWindow, let session = session ?? sessions.last { session.scan(paths) } else { openWindow?(ScanRequest(paths: paths)) }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.servicesProvider = self
        let recovery = LaunchRecovery.begin()
        Updates.shared.start()
        if recovery {
            SettingsNavigation.shared.tab = .updates
            Updates.shared.recovery = true
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) { Router.shared.open(urls) }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ notification: Notification) { LaunchRecovery.finish() }

    @MainActor @objc func scanFolders(_ pasteboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        NSApp.activate()
        Router.shared.open(urls)
    }
}

@main
enum Main {
    static func main() {
        UserDefaults.standard.register(defaults: Preferences.defaults)
        if let status = CommandLineTool.run(Array(CommandLine.arguments.dropFirst())) { exit(status) }
        MacDirStatApp.main()
    }
}

struct MacDirStatApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @AppStorage("theme") private var theme = "System"
    private let updates = Updates.shared

    var body: some Scene {
        WindowGroup(for: ScanRequest.self) { $request in
            WorkspaceView(request: request).environment(updates).modifier(RecoveryOpener())
                .onChange(of: theme, initial: true) {
                    NSApp.appearance = theme == "Light" ? NSAppearance(named: .aqua) : theme == "Dark" ? NSAppearance(named: .darkAqua) : nil
                }
        }
        .defaultSize(width: 1240, height: 800)
        .restorationBehavior(.disabled)
        // Folders from Finder go through the app delegate, so they don't open an extra window.
        .handlesExternalEvents(matching: [])
        .commands { AppCommands() }

        Window("Settings", id: "settings") { SettingsView() }
            .defaultSize(width: 740, height: 620)
            .restorationBehavior(.disabled)
            .defaultLaunchBehavior(.suppressed)
            .handlesExternalEvents(matching: [])
            .commandsRemoved()

        Window("About MacDirStat", id: "about") { AboutView() }
            .windowResizability(.contentSize)
            .restorationBehavior(.disabled)
            .defaultLaunchBehavior(.suppressed)
            .handlesExternalEvents(matching: [])
            .commandsRemoved()
    }
}

// After two failed launches of an update, open the list of earlier versions.
private struct RecoveryOpener: ViewModifier {
    @Environment(\.openWindow) private var openWindow
    func body(content: Content) -> some View {
        content.onAppear { if Updates.shared.recovery { openWindow(id: "settings") } }
    }
}

struct AppCommands: Commands {
    @FocusedValue(\.session) private var session
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        // Commands exist even when no window is open.
        let _ = Router.shared.openWindow = { openWindow(value: $0) }
        CommandGroup(replacing: .appInfo) {
            Button("About MacDirStat") { openWindow(id: "about") }
            Button("Check for Updates…") {
                SettingsNavigation.shared.tab = .updates
                openWindow(id: "settings")
                Updates.shared.advance()
            }
        }
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") { openWindow(id: "settings") }.keyboardShortcut(",")
        }
        CommandGroup(after: .newItem) {
            Button("Scan Folder…") { chooseFolder() }.keyboardShortcut("o").disabled(session == nil || session?.phase == .scanning)
            Button("Open Report…") { session?.chooseReport() }.keyboardShortcut("o", modifiers: [.command, .shift]).disabled(session == nil || session?.phase == .scanning)
        }
        CommandGroup(replacing: .saveItem) {
            Button("Save Scan Report…") { session?.save(.scan) }.keyboardShortcut("s").disabled(session?.idle != true)
            Button("Save Duplicates Report…") { session?.save(.duplicates) }.disabled(session?.duplicates?.isEmpty != false)
            Button("Save Permissions Report…") { session?.save(.permissions) }.disabled(session?.findings?.isEmpty != false)
            Divider()
            Button("Scan Again") { session?.rescan() }.keyboardShortcut("r", modifiers: [.command, .shift]).disabled(session?.canChange != true)
            Button("Refresh Selection") { if let session { session.refresh(session.real) } }.keyboardShortcut("r").disabled(session?.canChange != true || session?.selection.isEmpty != false)
        }
        CommandGroup(after: .pasteboard) {
            Button("Copy Path") { session?.copyPaths() }.keyboardShortcut("c", modifiers: [.command, .option]).disabled(session?.real.isEmpty != false)
            Divider()
            Button("Search…") { session?.sheet = .search }.keyboardShortcut("f", modifiers: [.command, .option]).disabled(session?.idle != true)
        }
        CommandGroup(before: .sidebar) {
            Picker("Show", selection: Binding(get: { session?.pane ?? .files }, set: { session?.pane = $0 })) {
                ForEach(Array(Pane.allCases.enumerated()), id: \.element) { index, pane in
                    Text(pane.rawValue).tag(pane).keyboardShortcut(KeyEquivalent(Character(String(index + 1))))
                }
            }.pickerStyle(.inline).disabled(session?.phase != .ready)
            Divider()
            Button("Zoom In") { session?.zoomIn() }.keyboardShortcut("+").disabled(session?.selection.isEmpty != false)
            Button("Zoom Out") { session?.zoomOut() }.keyboardShortcut("-").disabled(session?.zoom == nil)
            Button("Show Everything") { session?.zoom = nil }.keyboardShortcut("0").disabled(session?.zoom == nil)
            Button("Select Parent") { session?.selectParent() }.keyboardShortcut(.upArrow, modifiers: [.command, .option]).disabled(session?.selection.first?.parent == nil)
            Divider()
            Menu("Graph") { GraphMenu() }
            SizeMenu()
            Divider()
        }
        CommandMenu("Clean Up") {
            let ready = session?.removable.isEmpty == false
            Button("Open") { session?.open() }.keyboardShortcut(.downArrow, modifiers: .command).disabled(session?.real.isEmpty != false)
            Button("Quick Look") { session?.preview() }.keyboardShortcut("y").disabled(session?.real.isEmpty != false)
            Button("Show in Finder") { session?.reveal() }.keyboardShortcut("r", modifiers: [.command, .option]).disabled(session?.real.isEmpty != false)
            Button("Open in Terminal") { session?.openTerminal() }.disabled(session?.real.isEmpty != false)
            Divider()
            Button("Move to Trash…") { session?.trash() }.keyboardShortcut(.delete).disabled(!ready)
            Button("Delete Immediately…") { session?.delete() }.keyboardShortcut(.delete, modifiers: [.command, .option]).disabled(!ready)
            Button("Move To…") { session?.move() }.disabled(!ready)
            Button("Empty Folder…") { session?.emptyFolder() }.disabled(session?.removable.contains { !$0.isLeaf } != true)
            Button("Remove Empty Folders…") { session?.removeEmptyFolders() }.disabled(session?.canChange != true || session?.real.contains { !$0.isLeaf } != true)
            Divider()
            Button("Find Duplicates") { session?.findDuplicates() }.keyboardShortcut("d").disabled(session?.canChange != true)
            Button("Check Permissions") { session?.findPermissions() }.disabled(session?.idle != true)
            Button("Set Dates…") { session?.sheet = .dates }.disabled(!ready)
            Button("Remove Download Warning…") { session?.removeQuarantine() }.disabled(!ready)
            Divider()
            Button("Empty Trash…") { session?.emptyTrash() }.disabled(session == nil)
            Button("Storage Settings…") { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.settings.Storage")!) }
        }
        CommandGroup(replacing: .help) {
            Link("MacDirStat on GitHub", destination: Updates.project)
            Link("WinDirStat Website", destination: URL(string: "https://windirstat.net")!)
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Scan"
        if panel.runModal() == .OK { Router.shared.open(panel.urls, in: session) }
    }
}

private struct SizeMenu: View {
    @AppStorage("logicalSize") private var logical = false
    @AppStorage("showFree") private var free = false
    @AppStorage("showUnknown") private var unknown = true
    var body: some View {
        Picker("Measure By", selection: $logical) {
            Text("Size on Disk").tag(false)
            Text("File Size").tag(true)
        }
        Toggle("Show Free Space", isOn: $free)
        Toggle("Show Unknown Space", isOn: $unknown)
    }
}

private struct AboutView: View {
    var body: some View {
        VStack(spacing: 12) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 112, height: 112)
            Text("MacDirStat").font(.title.bold())
            Text("Version \(VersionNote.current)").foregroundStyle(.secondary)
            Text("A native macOS version of WinDirStat, by Bernhard Seifert, Oliver Schneider, Bryan Berns and contributors. Free software under the GNU General Public License, version 3 or later, without any warranty.")
                .font(.callout).multilineTextAlignment(.center).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("License") { open("LICENSE", "md") }
                Button("Sparkle License") { open("Sparkle-LICENSE", nil) }
                Link("Source Code", destination: Updates.project)
            }
        }.padding(28).frame(width: 380)
    }

    private func open(_ name: String, _ type: String?) {
        guard let url = Bundle.main.url(forResource: name, withExtension: type), let editor = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.TextEdit") else { return }
        NSWorkspace.shared.open([url], withApplicationAt: editor, configuration: NSWorkspace.OpenConfiguration())
    }
}
