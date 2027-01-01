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
    // The next window that opens becomes a tab of this one.
    private weak var host: NSWindow?
    // Scans for tabs and windows that are about to open.
    private var ready: [UUID: KeptScans.Scan] = [:]

    var hasScans: Bool { sessions.contains { $0.phase == .ready && $0.tree?.isLocal == true } }

    var hasWindows: Bool { !sessions.isEmpty }

    func add(_ session: Session) {
        if !sessions.contains(where: { $0 === session }) { sessions.append(session) }
    }

    func deleted(_ paths: [String], changed: Set<String>) {
        for session in sessions { session.deleted(paths, changed: changed) }
        KeptScans.shared.deleted(paths, changed: changed)
    }

    func remove(_ session: Session) { sessions.removeAll { $0 === session } }

    private var front: Session? { sessions.first { $0.window?.isMainWindow == true } ?? sessions.last }
    // Brings a scan window to the front.
    func show() { front?.window?.makeKeyAndOrderFront(nil) }
    var undoManager: UndoManager? { front?.window?.undoManager }
    func report(_ problem: String) { front?.error = problem }

    // Parts of the disks that scanned files outside these paths share with other files.
    func sharedBlocks(outside paths: [String]) -> [BlockMap] {
        sessions.compactMap { $0.phase == .ready ? $0.tree : nil }.filter { $0.isLocal && !$0.blocks.isEmpty }.flatMap { tree -> [BlockMap] in
            var inside = Set<ObjectIdentifier>()
            for path in paths { tree.find(path)?.visit { if $0.isLeaf { inside.insert(ObjectIdentifier($0)) } } }
            return tree.blocks.compactMap { inside.contains($0.key) ? nil : $0.value }
        }
    }

    // Every tab is a scan of its own, in the tab bar of macOS.
    func openTab(_ paths: [String] = []) {
        host = front?.window
        openWindow?(ScanRequest(paths: paths))
    }

    // A tab or window for a scan that is already there.
    func show(_ scan: KeptScans.Scan, tab: Bool) {
        let request = ScanRequest(paths: scan.paths)
        ready[request.id] = scan
        host = tab ? front?.window : nil
        openWindow?(request)
    }

    func take(_ request: ScanRequest) -> KeptScans.Scan? { ready.removeValue(forKey: request.id) }

    func join(_ window: NSWindow) {
        guard let host, host !== window, host.isVisible, !host.styleMask.contains(.utilityWindow) else { return }
        self.host = nil
        host.addTabbedWindow(window, ordered: .above)
    }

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
        if !folders.isEmpty {
            // A window that is busy gets a new tab.
            if target != nil, !session.canReplace { openTab(folders) } else { scan(folders, newWindow: target == nil && !session.isBlank, in: session) }
        } else if let report = files.first, ["csv", "json"].contains(report.pathExtension.lowercased()) {
            if session.isBlank { session.openReport(report) } else { session.error = String(localized: "Choose New Scan first, then open the report.") }
        } else { session.error = String(localized: "Drop a folder, a disk or a saved scan report.") }
    }

    func scan(_ paths: [String], newWindow: Bool, in session: Session? = nil) {
        if !newWindow, let session = session ?? sessions.last { session.reopen(paths) } else { openWindow?(ScanRequest(paths: paths)) }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.servicesProvider = self
        MenuLanguage.shared.start()
        let recovery = LaunchRecovery.begin()
        Updates.shared.start()
        // macOS tells an app when it opens at login. It then starts without a window.
        if let event = NSAppleEventManager.shared().currentAppleEvent, event.eventID == kAEOpenApplication,
           event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem { Background.quiet = true }
        if Background.quiet, !recovery {
            NSApp.setActivationPolicy(.accessory)
            for window in NSApp.windows where window.canBecomeMain { window.close() }
        }
        Background.shared.start()
        AppActions.updateAppShortcutParameters()
        if recovery {
            SettingsNavigation.shared.tab = .updates
            Updates.shared.recovery = true
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) { Router.shared.open(urls) }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { !DeletionQueue.shared.running && !Background.shared.isActive }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        guard !hasVisibleWindows, !Router.shared.hasWindows else { return true }
        NSApp.setActivationPolicy(.regular)
        Router.shared.openWindow?(ScanRequest(paths: []))
        return false
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard DeletionQueue.shared.running else { return .terminateNow }
        return Session.confirm(String(localized: "Stop deleting and quit?"), String(localized: "MacDirStat is still deleting files. Items that are already gone can’t be restored."), String(localized: "Quit"), critical: true) ? .terminateNow : .terminateCancel
    }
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
        // ssh starts the app to ask for a password.
        if let status = SFTPScanner.answerQuestion() { exit(status) }
        do {
            try FreshInstall.finishIfRequested()
        } catch {
            let _ = NSApplication.shared
            NSAlert(error: error).runModal()
        }
        UserDefaults.standard.register(defaults: Preferences.defaults)
        // Later versions have opensFresh.
        if #unavailable(macOS 15) { UserDefaults.standard.set(false, forKey: "NSQuitAlwaysKeepsWindows") }
        Background.quiet = CommandLine.arguments.contains("--background")
        if !Background.quiet, let status = CommandLineTool.run(Array(CommandLine.arguments.dropFirst())) { exit(status) }
        Localization.setDirection()
        MacDirStatApp.main()
    }
}

struct MacDirStatApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @AppStorage("theme") private var theme = "System"
    @AppStorage("menuBar") private var menuBar = false
    private let updates = Updates.shared

    var body: some Scene {
        WindowGroup(id: "scan", for: ScanRequest.self) { $request in
            WorkspaceView(request: request).modifier(LanguageEnvironment()).environment(updates).modifier(RecoveryOpener())
                .onChange(of: theme, initial: true) {
                    NSApp.appearance = theme == "Light" ? NSAppearance(named: .aqua) : theme == "Dark" ? NSAppearance(named: .darkAqua) : nil
                }
        }
        // High enough for New Scan with two disks and the note about Full Disk Access.
        .defaultSize(width: 1240, height: 900)
        .opensFresh(suppressed: Background.quiet)
        // Folders from Finder go through the app delegate, so they don't open an extra window.
        .handlesExternalEvents(matching: [])
        .commands { AppCommands() }

        MenuBarExtra(isInserted: $menuBar) { MenuBarView().modifier(LanguageEnvironment()) } label: { MenuBarLabel() }
            .menuBarExtraStyle(.window)

        Window("Settings", id: "settings") { SettingsView().modifier(LanguageEnvironment()) }
            .defaultSize(width: 740, height: 620)
            .opensFresh(suppressed: true)
            .handlesExternalEvents(matching: [])
            .commandsRemoved()

        Window("About MacDirStat", id: "about") { AboutView().modifier(LanguageEnvironment()) }
            .windowResizability(.contentSize)
            .opensFresh(suppressed: true)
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
            Button("New Tab") { Router.shared.openTab() }.keyboardShortcut("t")
            Button("Open in New Tab") { if let session, let node = session.openable { session.openSeparately(node, tab: true) } }.disabled(session?.openable == nil)
            Button("Open in New Window") { if let session, let node = session.openable { session.openSeparately(node, tab: false) } }.disabled(session?.openable == nil)
            Divider()
            Button("Scan MTP Device…") { session?.sheet = .device }.disabled(session == nil || session?.phase == .scanning || session?.activity != nil)
            Button("Scan Server…") { session?.connection = nil; session?.sheet = .cloud }.disabled(session == nil || session?.phase == .scanning || session?.activity != nil)
            Button("Scan Folder…") { chooseFolder() }.keyboardShortcut("o").disabled(session == nil || session?.phase == .scanning)
            Button("Open Report…") { session?.chooseReport() }.keyboardShortcut("o", modifiers: [.command, .shift]).disabled(session == nil || session?.phase == .scanning)
        }
        CommandGroup(replacing: .saveItem) {
            Button("Save Scan Report…") { session?.save(.scan) }.keyboardShortcut("s").disabled(session?.idle != true)
            Button("Save Duplicates Report…") { session?.save(.duplicates) }.disabled(session?.duplicates?.isEmpty != false)
            Button("Save Permissions Report…") { session?.save(.permissions) }.disabled(session?.findings?.isEmpty != false)
            Divider()
            Button("Scan Again") { session?.rescan() }.keyboardShortcut("r", modifiers: [.command, .shift]).disabled(session?.canRescan != true)
            if ScanCache.isOn { Button("Scan Everything Again") { session?.rescan(everything: true) }.keyboardShortcut("r", modifiers: [.command, .shift, .option]).disabled(session?.canRescan != true) }
            Button("Scan Selection Again") { if let session { session.refresh(session.real) } }.keyboardShortcut("r").disabled(session?.canChange != true || session?.selection.isEmpty != false)
        }
        CommandGroup(after: .pasteboard) {
            Button("Copy Path") { session?.copyPaths() }.keyboardShortcut("c", modifiers: [.command, .option]).disabled(session?.real.isEmpty != false)
            Divider()
            Button("Search…") { session?.sheet = .search }.keyboardShortcut("f", modifiers: [.command, .option]).disabled(session?.idle != true)
        }
        CommandGroup(before: .sidebar) {
            Button("Command Palette…") { session?.showsPalette.toggle() }.keyboardShortcut("k").disabled(session == nil || session?.sheet != nil)
            Divider()
            Picker("Show", selection: Binding(get: { session?.pane ?? .files }, set: { session?.pane = $0 })) {
                ForEach(Array(Pane.allCases.enumerated()), id: \.element) { index, pane in
                    Text(LocalizedStringKey(pane.rawValue)).tag(pane).keyboardShortcut(KeyEquivalent(Character(String(index + 1))))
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
            // These act on what is visible, never on the selection of a scan behind another view.
            let search = session?.tool.flatMap { CleanupKind(rawValue: $0.rawValue) }.map(CleanupSearch.shared), chosen = search?.selected ?? []
            let ready = session?.tool == nil && session?.removable.isEmpty == false, deletes = ready || !chosen.isEmpty
            Button("Open") { session?.open() }.keyboardShortcut(.downArrow, modifiers: .command).disabled(session?.tool != nil || session?.canOpen != true || session?.real.isEmpty != false)
            Button("Quick Look") { session?.preview() }.keyboardShortcut("y").disabled(session?.tool != nil || session?.canOpen != true || session?.real.isEmpty != false)
            Button("Show in Finder") { session?.reveal() }.keyboardShortcut("r", modifiers: [.command, .option]).disabled(session?.tool != nil || session?.canOpen != true || session?.real.isEmpty != false)
            Button("Open in Terminal") { session?.openTerminal() }.disabled(session?.tool != nil || session?.canOpen != true || session?.real.isEmpty != false)
            Divider()
            Button("Move to Trash…") { if let search { search.ask(chosen, .trash) } else { session?.trash() } }.keyboardShortcut(.delete).disabled(!deletes)
            Button("Delete Immediately…") { if let search { search.ask(chosen, .delete) } else { session?.delete() } }.keyboardShortcut(.delete, modifiers: [.command, .option]).disabled(!deletes)
            Button("Add to Deletion Queue") { if let search { search.addToQueue(chosen) } else { session?.addToQueue() } }.keyboardShortcut(.delete, modifiers: [.command, .control]).disabled(!deletes)
            Button("Put Back Last Deletion") { DeletionQueue.shared.putBack() }.disabled(DeletionQueue.shared.batches.isEmpty || DeletionQueue.shared.restoring)
            Button("Show Deletion Queue") { session?.tool = .queue }.keyboardShortcut("9").disabled(session == nil || DeletionQueue.shared.review.isEmpty)
            Divider()
            Button("Move To…") { session?.move() }.disabled(!ready)
            Button("Empty Folder…") { session?.emptyFolder() }.disabled(session?.tool != nil || session?.removable.contains { !$0.isLeaf } != true)
            Button("Remove Empty Folders…") { session?.removeEmptyFolders() }.disabled(session?.tool != nil || session?.canChange != true || session?.real.contains { !$0.isLeaf } != true)
            Divider()
            Button("Find Duplicates") { session?.findDuplicates() }.keyboardShortcut("d").disabled(session?.canChange != true)
            Button("Find Unused Files") { session?.findUnused() }.disabled(session?.canChange != true)
            Button("Compare With Previous Scan") { if let entry = session?.earlierScans.first { session?.compare(entry) } }.disabled(session?.idle != true || session?.earlierScans.isEmpty != false)
            ForEach(CleanupKind.allCases) { kind in
                Button(LocalizedStringKey(kind.title)) { session?.tool = kind.tool }.disabled(session == nil)
            }
            Button("Check Permissions") { session?.findPermissions() }.disabled(session?.idle != true || session?.tree?.isRemote == true)
            Button("Set Dates…") { session?.sheet = .dates }.disabled(!ready)
            Button("Remove Download Warning…") { session?.removeQuarantine() }.disabled(!ready)
            Divider()
            Button("Empty Trash…") { session?.emptyTrash() }.disabled(session == nil)
            Button("Storage Settings…") { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.settings.Storage")!) }
        }
        CommandGroup(replacing: .help) {
            Button("Full Disk Access", action: DiskAccess.shared.showGuide)
            Divider()
            Link("MacDirStat on GitHub", destination: Updates.project)
            Link("WinDirStat Website", destination: URL(string: "https://windirstat.net")!)
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = String(localized: "Scan")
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
            HStack {
                Button("libmtp") { open("libmtp-LICENSE", nil) }
                Button("libusb") { open("libusb-LICENSE", nil) }
            }
        }.padding(28).frame(width: 410)
    }

    private func open(_ name: String, _ type: String?) {
        guard let url = Bundle.main.url(forResource: name, withExtension: type), let editor = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.TextEdit") else { return }
        NSWorkspace.shared.open([url], withApplicationAt: editor, configuration: NSWorkspace.OpenConfiguration())
    }
}

// The language, and the direction that it is read in. Sheets and popovers don’t take the direction from their window.
struct LanguageEnvironment: ViewModifier {
    func body(content: Content) -> some View {
        let state = Localization.shared.state
        return content.environment(\.locale, state.locale).environment(\.layoutDirection, state.rightToLeft ? .rightToLeft : .leftToRight)
    }
}
