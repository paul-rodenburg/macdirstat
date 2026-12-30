import AppKit
import ServiceManagement
import SwiftUI
import UserNotifications
import WidgetKit

// Watches the free space and runs the scheduled scans. The app stays open without a window while one of these is on.
@MainActor @Observable
final class Background: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Background()
    private(set) var disks = Disk.all()
    private(set) var scanning = false
    private(set) var lastScan = UserDefaults.standard.object(forKey: "lastSchedule") as? Date
    private(set) var opensAtLogin = SMAppService.mainApp.status == .enabled
    // Notifications were refused in System Settings.
    private(set) var silenced = false
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var warned = Set(UserDefaults.standard.stringArray(forKey: "warnedDisks") ?? [])
    @ObservationIgnored private var shown: [String: Int64] = [:]

    private static var defaults: UserDefaults { .standard }
    static var interval: Schedule.Interval { Schedule.Interval(rawValue: defaults.string(forKey: "schedule") ?? "") ?? .off }
    static var folders: [String] { defaults.stringArray(forKey: "scheduleFolders") ?? [NSHomeDirectory()] }
    static var percent: Int { defaults.integer(forKey: "diskAlert") }
    // In gigabytes.
    static var growth: Int { defaults.integer(forKey: "growthAlert") }
    // Set before the app starts when macOS opened it at login.
    static var quiet = false

    var isActive: Bool { Self.defaults.bool(forKey: "menuBar") || Self.interval != .off || Self.percent > 0 }

    func start() {
        // Notifications need a bundle, which command line runs don’t always have.
        UNUserNotificationCenter.current().delegate = self
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in MainActor.assumeIsolated { Background.shared.check() } }
        timer?.tolerance = 15
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didWakeNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { _ in MainActor.assumeIsolated { Background.shared.check() } }
        }
        for name in [NSWindow.willCloseNotification, NSWindow.didBecomeKeyNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                // A closing window is still visible here.
                DispatchQueue.main.async { MainActor.assumeIsolated { Background.shared.updateDock() } }
            }
        }
        check()
    }

    // Without a window, the app only shows its menu bar item.
    private func updateDock() {
        let open = NSApp.windows.contains { ($0.isVisible || $0.isMiniaturized) && $0.canBecomeMain }
        let policy: NSApplication.ActivationPolicy = open || !isActive ? .regular : .accessory
        if NSApp.activationPolicy() != policy { NSApp.setActivationPolicy(policy) }
    }

    func check() {
        let now = Disk.all()
        if now != disks { disks = now }
        // The widget has a daily limit for updates, so only show clear changes.
        if now.contains(where: { abs($0.free - (shown[$0.path] ?? 0)) > $0.total / 200 }) || now.count != shown.count {
            shown = Dictionary(now.map { ($0.path, $0.free) }, uniquingKeysWith: { first, _ in first })
            WidgetCenter.shared.reloadAllTimelines()
        }
        let result = Schedule.almostFull(now, percent: Self.percent, warned: warned)
        if result.warned != warned {
            warned = result.warned
            Self.defaults.set(Array(warned), forKey: "warnedDisks")
        }
        for disk in result.new {
            notify("disk:" + disk.path, String(localized: "“\(disk.name)” is almost full"), String(localized: "\(Format.size(disk.free)) of \(Format.size(disk.total)) is free. Open MacDirStat to see what uses the space."), path: disk.path)
        }
        if !scanning, !ProcessInfo.processInfo.isLowPowerModeEnabled, Schedule.isDue(Self.interval, last: lastScan) { scan() }
    }

    // MARK: Scans

    func scan() {
        guard !scanning else { return }
        let paths = Self.folders.filter(Cleanup.exists), limit = Int64(Self.growth) * 1_000_000_000
        // Try again later if the disk isn’t connected.
        guard !paths.isEmpty else { return }
        let previous = Self.defaults.string(forKey: "scheduleBase").flatMap(UUID.init)
        scanning = true
        let activity = ProcessInfo.processInfo.beginActivity(options: .background, reason: "Scheduled scan")
        Task {
            let result = await Task.detached(priority: .background) { () -> (entry: History.Entry, grown: [(path: String, change: Int64)])? in
                let scanner = Scanner(paths, options: .current())
                scanner.quality = .background
                let tree = scanner.run()
                let entries = History.entries(paths)
                let base = entries.first { $0.id == previous } ?? entries.first
                var grown = [(path: String, change: Int64)]()
                if limit > 0, let base, let old = try? History.load(base) {
                    withLargeStack {
                        grown = Comparison.growth(Comparison.run(old, tree, logical: false, progress: TaskProgress()), limit: limit).map { ($0.path, $0.change) }
                    }
                }
                var rows = ""
                withLargeStack { rows = History.rows(tree) }
                guard let entry = try? History.save(rows, paths: paths, date: Date(), size: tree.used(false), items: tree.roots.reduce(0) { $0 + $1.items }) else { return nil }
                return (entry, grown)
            }.value
            ProcessInfo.processInfo.endActivity(activity)
            scanning = false
            // A failed scan also waits for the next time, so it doesn’t repeat every minute.
            lastScan = Date()
            Self.defaults.set(lastScan, forKey: "lastSchedule")
            guard let result else { return }
            Self.defaults.set(result.entry.id.uuidString, forKey: "scheduleBase")
            if let first = result.grown.first {
                let name = FileManager.default.displayName(atPath: first.path)
                let more = result.grown.count > 1 ? " " + String(localized: "And \(result.grown.count - 1) more.") : ""
                notify("growth", String(localized: "“\(name)” is growing fast"), String(localized: "It uses \(Format.size(first.change)) more than at the last scan.") + more, path: first.path)
            }
        }
    }

    // MARK: Notifications

    func allowNotifications() {
        Task {
            let allowed = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
            silenced = allowed != true
        }
    }

    func refreshStatus() {
        opensAtLogin = SMAppService.mainApp.status == .enabled
        Task { silenced = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .denied }
    }

    private func notify(_ id: String, _ title: String, _ text: String, path: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = text
        content.sound = .default
        content.userInfo = ["path": path]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions { [.banner, .list] }

    // Clicking a message scans the disk or folder that it is about.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard let path = response.notification.request.content.userInfo["path"] as? String else { return }
        await MainActor.run {
            NSApp.activate()
            Router.shared.open([URL(fileURLWithPath: path)])
        }
    }

    // MARK: Login

    func setOpensAtLogin(_ value: Bool) {
        do { if value { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } } catch {
            // macOS asks for approval in System Settings after someone turned it off there.
            SMAppService.openSystemSettingsLoginItems()
        }
        opensAtLogin = SMAppService.mainApp.status == .enabled
    }
}

struct MenuBarLabel: View {
    var body: some View {
        let disk = Background.shared.disks.first
        HStack {
            Image(systemName: disk.map { $0.freeShare < 0.1 } == true ? "externaldrive.badge.exclamationmark" : "internaldrive")
            if let disk { Text(Format.size(disk.free)) }
        }.accessibilityLabel(disk.map { String(localized: "\(Format.size($0.free)) free") } ?? "MacDirStat")
    }
}

struct MenuBarView: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(Background.shared.disks) { disk in
                HStack(spacing: 10) {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: disk.path)).resizable().frame(width: 32, height: 32)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(disk.name).fontWeight(.medium).lineLimit(1)
                            Spacer(minLength: 8)
                            Text("\(Format.size(disk.free)) free").foregroundStyle(.secondary).monospacedDigit()
                        }
                        ProgressView(value: disk.used).tint(disk.used > 0.9 ? .red : .accentColor).accessibilityLabel("Used space")
                    }
                    Button("Scan \(disk.name)", systemImage: "arrow.forward.circle.fill") { open { Router.shared.scan([disk.path], newWindow: true) } }
                        .labelStyle(.iconOnly).buttonStyle(.borderless).font(.title3).help("Scan \(disk.name)")
                }
            }
            if Background.shared.scanning {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Scheduled scan is running").foregroundStyle(.secondary) }
            }
            Divider()
            HStack {
                Button("Open MacDirStat") { open { if Router.shared.hasWindows { Router.shared.show() } else { openWindow(value: ScanRequest(paths: [])) } } }
                Spacer()
                Button("Settings", systemImage: "gearshape") { open { SettingsNavigation.shared.tab = .background; openWindow(id: "settings") } }.labelStyle(.iconOnly).help("Settings")
                Button("Quit", systemImage: "power") { NSApp.terminate(nil) }.labelStyle(.iconOnly).help("Quit MacDirStat")
            }
        }
        .padding(16).frame(width: 320)
        .onAppear { Router.shared.openWindow = { openWindow(value: $0) }; Background.shared.check() }
    }

    private func open(_ action: () -> Void) {
        dismiss()
        NSApp.setActivationPolicy(.regular)
        action()
        NSApp.activate()
    }
}

struct BackgroundSettings: View {
    private let background = Background.shared
    @AppStorage("menuBar") private var menuBar = false
    @AppStorage("diskAlert") private var percent = 0
    @AppStorage("schedule") private var interval = Schedule.Interval.off
    @AppStorage("growthAlert") private var growth = 0
    @AppStorage("keepHistory") private var history = true
    @State private var folders = Background.folders

    var body: some View {
        Section {
            Toggle("Show free space in the menu bar", isOn: $menuBar).setting("Show free space in the menu bar")
            Toggle(isOn: Binding(get: { background.opensAtLogin }, set: background.setOpensAtLogin)) {
                Text("Open at login")
                Text("Opens without a window.")
            }.setting("Open at login")
        } footer: { Text("MacDirStat keeps running after you close its windows while the menu bar item, a warning or a schedule is on.").font(.caption).foregroundStyle(.secondary) }
        Section("Warnings") {
            Picker("Warn when a disk is almost full", selection: $percent) {
                Text("Off").tag(0)
                ForEach([5, 10, 15, 20], id: \.self) { Text("Less than \($0)% free").tag($0) }
            }.setting("Warn when a disk is almost full")
            if background.silenced, percent > 0 || growth > 0 && interval != .off {
                LabeledContent("Notifications are turned off for MacDirStat.") {
                    Button("Open Settings…") { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=" + (Bundle.main.bundleIdentifier ?? ""))!) }
                }
            }
        }
        Section {
            Picker("Scan automatically", selection: $interval) { ForEach(Schedule.Interval.allCases) { Text(LocalizedStringKey($0.rawValue)).tag($0) } }.setting("Scan automatically")
            if interval != .off {
                ForEach(folders, id: \.self) { path in
                    LabeledContent {
                        Button("Remove", systemImage: "minus.circle.fill") { folders.removeAll { $0 == path } }.labelStyle(.iconOnly).buttonStyle(.borderless).disabled(folders.count == 1).help("Remove")
                    } label: { Label { Text(FileManager.default.displayName(atPath: path)) } icon: { Image(nsImage: NSWorkspace.shared.icon(forFile: path)).resizable().frame(width: 18, height: 18) } }.help(path)
                }
                Button("Add Folder…", action: add)
                Picker("Warn when a folder grows", selection: $growth) {
                    Text("Off").tag(0)
                    ForEach([1, 5, 10, 25, 50, 100], id: \.self) { Text("More than \(Format.size(Int64($0) * 1_000_000_000))").tag($0) }
                }
                LabeledContent {
                    Button("Scan Now") { background.scan() }.disabled(background.scanning)
                } label: {
                    Text("Last scan")
                    Text(background.scanning ? String(localized: "Scheduled scan is running") : background.lastScan.map { $0.formatted(Localization.shared.state.dates) } ?? String(localized: "The first scan is the starting point for later ones."))
                }
            }
        } header: { Text("Scheduled Scans") }
        Section {
            Toggle(isOn: $history) {
                Text("Keep earlier scans")
                Text("Saves the names and sizes of items over 1 MB on this Mac, so you can compare scans.")
            }.setting("Keep earlier scans")
            Button("Delete Earlier Scans…") {
                if Session.confirm(String(localized: "Delete all earlier scans?"), String(localized: "You can then only compare with new scans and saved reports. Your files stay where they are."), String(localized: "Delete"), critical: true) { History.clear() }
            }
        } header: { Text("History") }
        .onAppear { background.refreshStatus() }
        .onChange(of: folders) { UserDefaults.standard.set(folders, forKey: "scheduleFolders") }
        .onChange(of: percent) { changed(percent > 0) }
        .onChange(of: growth) { changed(growth > 0) }
        .onChange(of: interval) { changed(interval != .off) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in background.refreshStatus() }
    }

    private func changed(_ on: Bool) {
        if on { background.allowNotifications() }
        background.check()
    }

    private func add() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = String(localized: "Add")
        guard panel.runModal() == .OK else { return }
        for path in panel.urls.map(\.path) where !folders.contains(path) { folders.append(path) }
    }
}
