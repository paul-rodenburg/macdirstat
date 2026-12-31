import FinderSync
import SwiftUI

enum SettingsTab: String, CaseIterable, Identifiable {
    case general = "General", updates = "Updates", appearance = "Appearance", scanning = "Scanning", background = "Background", cleanups = "Cleanups"
    var id: Self { self }

    var icon: String {
        switch self {
        case .general: "gear"
        case .updates: "arrow.triangle.2.circlepath"
        case .appearance: "paintpalette.fill"
        case .scanning: "internaldrive.fill"
        case .background: "clock.fill"
        case .cleanups: "terminal.fill"
        }
    }

    // The part of the square that the icon fills. Round icons can be larger than wide ones, as in System Settings.
    var fill: Double { self == .general ? 0.75 : self == .updates || self == .background ? 0.68 : 0.65 }

    var color: Color {
        switch self {
        case .general: .gray
        case .updates: .blue
        case .appearance: .purple
        case .scanning: .orange
        case .background: .teal
        case .cleanups: .green
        }
    }

    var summary: String {
        switch self {
        case .general: String(localized: "Choose how sizes are shown and what needs a confirmation.")
        case .updates: String(localized: "Get new versions, read release notes or go back to an earlier version.")
        case .appearance: String(localized: "Choose how the graphs look.")
        case .scanning: String(localized: "Choose what a scan includes. Changes apply to the next scan.")
        case .background: String(localized: "Watch your free space and scan on a schedule.")
        case .cleanups: String(localized: "Add commands to the More Cleanups menu.")
        }
    }
}

// A setting that the search field can find. The title is also the ID of its row.
struct SettingsItem: Identifiable, Hashable {
    let tab: SettingsTab
    let title: String
    // Other texts in the same row.
    var more: [String] = []
    var id: String { title }

    static let all: [SettingsItem] = [
        .init(tab: .general, title: "Language"),
        .init(tab: .general, title: "Welcome to MacDirStat", more: ["Onboarding", "Get Started"]),
        .init(tab: .general, title: "Measure by", more: ["Sizes", "Size on disk", "File size", "Size on disk is the space files really take up, and about what you get back by deleting them. File size is how much data they contain."]),
        .init(tab: .general, title: "Show free space"),
        .init(tab: .general, title: "Show unknown space", more: ["Snapshots, other volumes in the same container and items that can’t be read."]),
        .init(tab: .general, title: "Ask before moving items to the Trash"),
        .init(tab: .general, title: "Smallest file to check for duplicates"),
        .init(tab: .general, title: "Duplicate hash", more: DuplicateHash.allCases.map(\.rawValue)),
        .init(tab: .general, title: "Full Disk Access", more: ["Lets scans include Mail, Photos and other protected folders."]),
        .init(tab: .general, title: "Scan with MacDirStat in Finder", more: ["Adds the command to the menu that opens when you right-click a folder or a disk."]),
        .init(tab: .updates, title: "Software update", more: ["Updates"]),
        .init(tab: .updates, title: "Install updates automatically"),
        .init(tab: .updates, title: "Include prereleases"),
        .init(tab: .updates, title: "Release notes"),
        .init(tab: .updates, title: "Earlier versions", more: ["GitHub Releases"]),
        .init(tab: .appearance, title: "App theme", more: ["Light", "Dark"]),
        .init(tab: .appearance, title: "Style", more: ["Graph"] + GraphStyle.allCases.map(\.rawValue)),
        .init(tab: .appearance, title: "Treemap layout", more: TreemapStyle.allCases.map(\.rawValue)),
        .init(tab: .appearance, title: "Appearance", more: ["Classic has the original WinDirStat cushions."] + GraphPreset.allCases.map(\.rawValue)),
        .init(tab: .appearance, title: "Show labels"),
        .init(tab: .appearance, title: "Show folder frames"),
        .init(tab: .scanning, title: "Include mounted volumes", more: ["Scan other disks and network volumes that are mounted inside a folder."]),
        .init(tab: .scanning, title: "Skip hidden items"),
        .init(tab: .scanning, title: "Skip files smaller than"),
        .init(tab: .scanning, title: "Excluded items"),
        .init(tab: .scanning, title: "Quick rescans", more: ["Only reads the folders that changed since the last scan. For this, the last scans are kept on this Mac."]),
        .init(tab: .scanning, title: "Protected folders", more: ["Hide their contents in scans", "Add Folder…"]),
        .init(tab: .background, title: "Show free space in the menu bar"),
        .init(tab: .background, title: "Open at login"),
        .init(tab: .background, title: "Warn when a disk is almost full", more: ["Warnings"]),
        .init(tab: .background, title: "Scan automatically", more: ["Scheduled Scans", "Warn when a folder grows"]),
        .init(tab: .background, title: "Keep earlier scans", more: ["History", "Delete Earlier Scans…"]),
        .init(tab: .cleanups, title: "Add Cleanup", more: ["Cleanups", "Command"])
    ]

    // Every word has to be somewhere in the texts of the setting or in the name of its page.
    static func find(_ text: String) -> [SettingsItem] {
        let words = text.split(separator: " ")
        return all.filter { item in
            // The English names also work in other languages.
            let names = [item.title, item.tab.rawValue] + item.more, texts = names + names.map(Localization.text)
            return words.allSatisfy { word in texts.contains { $0.localizedStandardContains(word) } }
        }
    }
}

@MainActor @Observable
final class SettingsNavigation {
    static let shared = SettingsNavigation()
    // Each new page goes into the history, like in System Settings.
    var tab: SettingsTab {
        get { current }
        set {
            found = nil
            guard newValue != current else { return }
            earlier.append(current)
            later = []
            current = newValue
        }
    }
    // The search result that is pointed out on its page.
    private(set) var found: String?
    private var current = SettingsTab.general
    private var earlier: [SettingsTab] = []
    private var later: [SettingsTab] = []
    var canGoBack: Bool { !earlier.isEmpty }
    var canGoForward: Bool { !later.isEmpty }

    func back() {
        guard let page = earlier.popLast() else { return }
        later.append(current)
        (current, found) = (page, nil)
    }

    func forward() {
        guard let page = later.popLast() else { return }
        earlier.append(current)
        (current, found) = (page, nil)
    }

    func show(_ item: SettingsItem) {
        tab = item.tab
        found = item.id
    }
}

extension View {
    // Lets the search scroll to this row and point it out.
    func setting(_ title: String) -> some View { modifier(SettingRow(title: title)) }
}

private struct SettingRow: ViewModifier {
    let title: String
    @State private var lit = false

    func body(content: Content) -> some View {
        content
            .background { RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(lit ? 0.3 : 0)).padding(.horizontal, -6).padding(.vertical, -4) }
            .id(title)
            .task(id: SettingsNavigation.shared.found) {
                guard SettingsNavigation.shared.found == title else { return lit = false }
                withAnimation(.easeIn(duration: 0.2)) { lit = true }
                try? await Task.sleep(for: .seconds(1.6))
                withAnimation(.easeOut(duration: 0.6)) { lit = false }
            }
    }
}

private struct SettingsIcon: View {
    let tab: SettingsTab
    var size = 20.0
    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.25, style: .continuous).fill(LinearGradient(colors: [tab.color.mix(with: .white, by: 0.1), tab.color], startPoint: .top, endPoint: .bottom))
            .overlay { Image(systemName: tab.icon).resizable().fontWeight(.medium).scaledToFit().frame(width: size * tab.fill, height: size * tab.fill).foregroundStyle(.white) }
            .frame(width: size, height: size)
            .shadow(color: .black.opacity(0.22), radius: size * 0.03, y: size * 0.02)
            .accessibilityHidden(true)
    }
}

struct SettingsView: View {
    @Bindable var navigation = SettingsNavigation.shared
    @Bindable var updates = Updates.shared
    @AppStorage("theme") private var theme = "System"
    @AppStorage("logicalSize") private var logical = false
    @AppStorage("showFree") private var free = false
    @AppStorage("showUnknown") private var unknown = true
    @AppStorage("confirmTrash") private var confirmTrash = true
    @AppStorage("graphStyle") private var style = GraphStyle.treemap
    @AppStorage("treemapStyle") private var layout = TreemapStyle.rows
    @AppStorage("graphPreset") private var preset = GraphPreset.calm
    @AppStorage("graphLabels") private var labels = true
    @AppStorage("graphFrames") private var frames = false
    @AppStorage("followMounts") private var followMounts = false
    @AppStorage("skipHidden") private var skipHidden = false
    @AppStorage("minimumSize") private var minimumSize = 0
    @AppStorage("excluded") private var excluded = ""
    @AppStorage("instantRescan") private var instantRescan = true
    @AppStorage("hideProtected") private var hideProtected = false
    @AppStorage("prereleases") private var prereleases = false
    @State private var cleanups = CustomCleanup.load()
    @State private var protected = ProtectedFolders.list()
    @State private var search = ""
    @State private var scrolled = false
    @State private var notes = false
    @State private var welcome = false
    @State private var news = false
    @State private var option = false
    @State private var versions = false
    @State private var finderMenu = FIFinderSyncController.isExtensionEnabled

    private var back: some View {
        Button("Back", systemImage: "chevron.backward") { navigation.back() }.disabled(!navigation.canGoBack).keyboardShortcut("[").help("Back")
    }

    private var forward: some View {
        Button("Forward", systemImage: "chevron.forward") { navigation.forward() }.disabled(!navigation.canGoForward).keyboardShortcut("]").help("Forward")
    }

    var body: some View {
        NavigationSplitView(columnVisibility: .constant(.all)) {
            sidebar
                .searchable(text: $search, placement: .sidebar, prompt: Text("Search"))
                .toolbar(removing: .sidebarToggle)
                .navigationSplitViewColumnWidth(220)
        } detail: {
            ScrollViewReader { scroll in
                Form {
                    Section {
                        VStack(spacing: 2) {
                            SettingsIcon(tab: navigation.tab, size: 48).padding(.bottom, 10)
                            Text(LocalizedStringKey(navigation.tab.rawValue)).font(.title.bold())
                                // The toolbar takes over the title once this one is behind it.
                                .onGeometryChange(for: Bool.self) { $0.frame(in: .global).maxY < 52 } action: { scrolled = $0 }
                            Text(navigation.tab.summary).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        }.frame(maxWidth: .infinity).padding(.top, 16).padding(.bottom, 10).accessibilityElement(children: .combine)
                    }
                    page
                }
                .formStyle(.grouped).id(navigation.tab)
                .task(id: navigation.found) {
                    guard let found = navigation.found else { return }
                    // A new page needs a moment before it can scroll.
                    try? await Task.sleep(for: .milliseconds(100))
                    withAnimation { scroll.scrollTo(found, anchor: .center) }
                }
            }
            .navigationTitle(Localization.text(navigation.tab.rawValue))
            .toolbar(removing: scrolled ? nil : .title)
            .toolbar {
                ToolbarItemGroup(placement: .navigation) {
                    // The toolbar keeps the direction that the app started with.
                    if Localization.shared.state.rightToLeft == (NSApp.userInterfaceLayoutDirection == .rightToLeft) {
                        back
                        forward
                    } else {
                        forward
                        back
                    }
                }
            }
            .onChange(of: navigation.tab) { scrolled = false }
        }
        .frame(minWidth: 700, minHeight: 480)
        .sheet(isPresented: $notes) { ReleaseNotes(updates: updates.notes).modifier(LanguageEnvironment()) }
        .sheet(isPresented: $welcome) { WelcomeView().modifier(LanguageEnvironment()) }
        .sheet(isPresented: $news) { NewsView().modifier(LanguageEnvironment()) }
        .sheet(isPresented: $versions, onDismiss: { updates.recovery = false }) { VersionBrowser(updates: updates).modifier(LanguageEnvironment()) }
        .onChange(of: updates.recovery, initial: true) { if updates.recovery { versions = true } }
        .onChange(of: cleanups) { CustomCleanup.save(cleanups) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            finderMenu = FIFinderSyncController.isExtensionEnabled
        }
    }

    @ViewBuilder private var sidebar: some View {
        let text = search.trimmingCharacters(in: .whitespaces)
        if text.isEmpty {
            List(SettingsTab.allCases, selection: Binding<SettingsTab?>(get: { navigation.tab }, set: { if let value = $0 { navigation.tab = value } })) { row($0).tag($0) }
        } else {
            let items = SettingsItem.find(text)
            List(selection: Binding<String?>(get: { navigation.found }, set: { id in if let item = items.first(where: { $0.id == id }) { navigation.show(item) } })) {
                ForEach(SettingsTab.allCases.filter { tab in items.contains { $0.tab == tab } }) { tab in
                    row(tab).selectionDisabled()
                    ForEach(items.filter { $0.tab == tab }) { Text(LocalizedStringKey($0.title)).lineLimit(2).padding(.leading, 28).tag($0.id) }
                }
            }
            .overlay { if items.isEmpty { Text("No Results for “\(text)”").foregroundStyle(.secondary).multilineTextAlignment(.center).padding() } }
        }
    }

    // The list doesn't always make the selected row bold when another part of the app opens a page.
    private func row(_ tab: SettingsTab) -> some View { Label { Text(LocalizedStringKey(tab.rawValue)).fontWeight(navigation.tab == tab ? .semibold : .regular) } icon: { SettingsIcon(tab: tab) } }

    @ViewBuilder private var page: some View {
        switch navigation.tab {
        case .general:
            Section {
                LanguagePicker().setting("Language")
                // With the Option key it shows the introduction of the last large update.
                LabeledContent {
                    Button("Show") { if option || NSEvent.modifierFlags.contains(.option) { news = true } else { welcome = true } }
                } label: {
                    if option { Text("What’s New in MacDirStat \(News.all.last!.version)") } else { Text("Welcome to MacDirStat") }
                }
                .onModifierKeysChanged(mask: .option) { option = $1.contains(.option) }
                .setting("Welcome to MacDirStat")
            }
            Section("Sizes") {
                Picker(selection: $logical) {
                    Text("Size on disk").tag(false)
                    Text("File size").tag(true)
                } label: {
                    Text("Measure by")
                    Text("Size on disk is the space files really take up, and about what you get back by deleting them. File size is how much data they contain.")
                }.setting("Measure by")
                Toggle("Show free space", isOn: $free).setting("Show free space")
                Toggle(isOn: $unknown) {
                    Text("Show unknown space")
                    Text("Snapshots, other volumes in the same container and items that can’t be read.")
                }.setting("Show unknown space")
            }
            Section("Files") {
                Toggle("Ask before moving items to the Trash", isOn: $confirmTrash).setting("Ask before moving items to the Trash")
                MinimumSizePicker(title: String(localized: "Smallest file to check for duplicates")).setting("Smallest file to check for duplicates")
                HashPicker().setting("Duplicate hash")
            }
            Section {
                LabeledContent {
                    if DiskAccess.shared.isGranted { Label("Allowed", systemImage: "checkmark.circle.fill").foregroundStyle(.green) } else { Button("Open Settings…", action: DiskAccess.shared.showGuide) }
                } label: {
                    Text("Full Disk Access")
                    Text("Lets scans include Mail, Photos and other protected folders.")
                }.setting("Full Disk Access")
                LabeledContent {
                    if finderMenu { Label("Turned on", systemImage: "checkmark.circle.fill").foregroundStyle(.green) } else { Button("Open Settings…") { FIFinderSyncController.showExtensionManagementInterface() } }
                } label: {
                    Text("Scan with MacDirStat in Finder")
                    Text("Adds the command to the menu that opens when you right-click a folder or a disk.")
                }.setting("Scan with MacDirStat in Finder")
            }
        case .updates:
            Section {
                LabeledContent {
                    if updates.cancellable { Button("Cancel") { updates.cancel() } } else { Button(updates.button) { updates.advance() }.disabled(updates.working) }
                } label: {
                    Text("MacDirStat \(VersionNote.current)")
                    Text(updates.status)
                }.setting("Software update")
                if updates.working { ProgressView(value: updates.fraction).progressViewStyle(.linear) }
                Toggle("Install updates automatically", isOn: Binding(get: { updates.automatic }, set: updates.setAutomatic)).disabled(!updates.supportsInstallation).setting("Install updates automatically")
                Toggle("Include prereleases", isOn: $prereleases).setting("Include prereleases")
            }
            if !updates.notes.isEmpty {
                Section("Release notes") {
                    ForEach(updates.notes) { note in
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Version \(note.version)").font(.title3.bold())
                            MarkdownText(note.markdown)
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 4)
                    }
                }
            }
            Section {
                LabeledContent("Release notes") { Button("View…") { notes = true } }.setting("Release notes")
                LabeledContent("Earlier versions") { Button("Choose Version…") { versions = true } }.setting("Earlier versions")
                Link("GitHub Releases", destination: Updates.releases)
            }
        case .appearance:
            Section {
                Picker("App theme", selection: $theme) { ForEach(["System", "Light", "Dark"], id: \.self) { Text(LocalizedStringKey($0)).tag($0) } }.setting("App theme")
            }
            Section("Graph") {
                Picker("Style", selection: $style) { ForEach(GraphStyle.allCases) { Text(LocalizedStringKey($0.rawValue)).tag($0) } }.setting("Style")
                Picker("Treemap layout", selection: $layout) { ForEach(TreemapStyle.allCases) { Text(LocalizedStringKey($0.rawValue)).tag($0) } }.setting("Treemap layout")
                Picker(selection: $preset) { ForEach(GraphPreset.allCases) { Text(LocalizedStringKey($0.rawValue)).tag($0) } } label: {
                    Text("Appearance")
                    Text("Classic has the original WinDirStat cushions.")
                }.setting("Appearance")
                Toggle("Show labels", isOn: $labels).setting("Show labels")
                Toggle("Show folder frames", isOn: $frames).setting("Show folder frames")
            }
            Section("Preview") { PresetPreview(options: GraphOptions(style: style, layout: layout, look: preset.look, frames: frames, labels: labels)).frame(height: 170) }
        case .scanning:
            Section {
                Toggle(isOn: $followMounts) {
                    Text("Include mounted volumes")
                    Text("Scan other disks and network volumes that are mounted inside a folder.")
                }.setting("Include mounted volumes")
                Toggle("Skip hidden items", isOn: $skipHidden).setting("Skip hidden items")
                Picker("Skip files smaller than", selection: $minimumSize) {
                    Text("Include all").tag(0)
                    Text("100 KB").tag(100)
                    Text("1 MB").tag(1000)
                    Text("10 MB").tag(10_000)
                }.setting("Skip files smaller than")
                Toggle(isOn: $instantRescan) {
                    Text("Quick rescans")
                    Text("Only reads the folders that changed since the last scan. For this, the last scans are kept on this Mac.")
                }.setting("Quick rescans").onChange(of: instantRescan) { if !instantRescan { ScanCache.clear() } }
            }
            Section {
                ForEach(protected, id: \.self) { path in
                    HStack {
                        Image(nsImage: Icons.image(path: path, folder: true)).resizable().frame(width: 18, height: 18)
                        Text((path as NSString).abbreviatingWithTildeInPath).lineLimit(1).truncationMode(.middle).help(path)
                        Spacer()
                        Button("Remove", systemImage: "minus.circle") { ProtectedFolders.remove([path]); protected = ProtectedFolders.list() }.labelStyle(.iconOnly).buttonStyle(.borderless)
                    }
                }
                Button("Add Folder…") {
                    let panel = NSOpenPanel()
                    (panel.canChooseFiles, panel.canChooseDirectories, panel.allowsMultipleSelection) = (false, true, true)
                    panel.prompt = String(localized: "Protect Folder")
                    if panel.runModal() == .OK { ProtectedFolders.add(panel.urls.map(\.path)); protected = ProtectedFolders.list() }
                }.setting("Protected folders")
                Toggle(isOn: $hideProtected) {
                    Text("Hide their contents in scans")
                    Text("The folders still show their size, so the totals of your disk stay right.")
                }
            } header: { Text("Protected folders") } footer: {
                Text("MacDirStat never deletes, moves or changes anything in these folders.").font(.caption).foregroundStyle(.secondary)
            }
            .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in if protected != ProtectedFolders.list() { protected = ProtectedFolders.list() } }
            Section {
                TextEditor(text: $excluded).font(.body.monospaced()).frame(minHeight: 110).scrollContentBackground(.hidden).setting("Excluded items")
            } header: { Text("Excluded items") } footer: {
                Text("One name or path on each line, such as node_modules, *.tmp or /Users/me/Archive. A line with a slash matches the whole path.").font(.caption).foregroundStyle(.secondary)
            }
        case .background: BackgroundSettings()
        case .cleanups:
            ForEach($cleanups) { $item in
                Section {
                    TextField("Title", text: $item.title)
                    TextField("Command", text: $item.command, prompt: Text(verbatim: "gzip -k \"$1\""), axis: .vertical).font(.body.monospaced())
                    Toggle("Use for files", isOn: $item.files)
                    Toggle("Use for folders", isOn: $item.folders)
                    Toggle("Ask before running", isOn: $item.confirm)
                    Toggle("Refresh the folder afterward", isOn: $item.refresh)
                    Button("Remove Cleanup", role: .destructive) { cleanups.removeAll { $0.id == item.id } }
                }
            }
            Section {
                Button("Add Cleanup") { cleanups.append(CustomCleanup()) }.setting("Add Cleanup")
            } footer: {
                Text("Commands run in zsh once for each selected item. \"$1\" is its path. Keep the quotes, so names with spaces work.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

// Use macOS’s per-app language preference so AppKit, SwiftUI and the system menus agree on relaunch.
private struct LanguagePicker: View {
    @State private var language = Localization.chosen

    var body: some View {
        Picker("Language", selection: $language) {
            Text("System").tag("")
            Divider()
            ForEach(Localization.names, id: \.code) { Text(verbatim: $0.name).tag($0.code) }
        }
        .onChange(of: language) { Localization.shared.choose(language) }
    }
}

// A small made-up scan that shows the current graph settings.
private struct PresetPreview: View {
    let options: GraphOptions
    @Environment(\.colorScheme) private var scheme
    @Environment(\.displayScale) private var scale

    private static let tree: FileTree = {
        let root = Node.make("Example", .folder)
        root.flags = .root
        let types = ["", "mov", "jpg", "zip", "pdf", "swift", "mp3"]
        var seed: UInt64 = 42
        func random(_ limit: UInt64) -> UInt64 { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return (seed >> 33) % limit }
        for folder in ["Movies", "Pictures", "Projects", "Music", "Documents"] {
            let parent = Node.make(folder, .folder)
            parent.parent = root
            root.children.append(parent)
            for index in 0..<Int(5 + random(16)) {
                let type = Int32(1 + random(6)), file = Node.make("File \(index).\(types[Int(type)])", .file)
                file.parent = parent
                file.type = type
                file.physical = Int64(1_000_000 + random(60_000_000) * (1 + random(4)))
                file.logical = file.physical
                parent.children.append(file)
            }
        }
        let tree = FileTree(root: root, extensions: types)
        tree.recompute(logical: false, free: false, unknown: false)
        return tree
    }()

    var body: some View {
        GeometryReader { box in
            var options = options
            let _ = options.dark = scheme == .dark
            if let image = GraphRenderer(tree: Self.tree, root: Self.tree.root, options: options, width: Int(box.size.width * scale), height: Int(box.size.height * scale), scale: scale).draw().image {
                Image(decorative: image, scale: scale).clipShape(.rect(cornerRadius: 10))
            }
        }
    }
}

// Shows headings, lists and inline formatting from versions.md or a GitHub release.
struct MarkdownText: View {
    private let lines: [String]
    init(_ text: String) { lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                if line.hasPrefix("#") {
                    Text(inline(line.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces))).font(.headline).padding(.top, 6)
                } else if line.hasPrefix("- ") || line.hasPrefix("* ") {
                    HStack(alignment: .firstTextBaseline, spacing: 8) { Text("•").foregroundStyle(.secondary); Text(inline(String(line.dropFirst(2)))) }
                } else { Text(inline(line)) }
            }
        }.textSelection(.enabled)
    }

    private func inline(_ text: String) -> AttributedString { (try? AttributedString(markdown: text)) ?? AttributedString(text) }
}

struct ReleaseNotes: View {
    let updates: [VersionNote]
    @Environment(\.dismiss) private var dismiss
    @State private var selection = ""
    private let history = VersionNote.history()

    var body: some View {
        let new = updates.filter { update in !history.contains { $0.version == update.version } }, all = new + history
        VStack(alignment: .leading, spacing: 14) {
            Picker("Version", selection: $selection) {
                ForEach(Array(all.enumerated()), id: \.element.id) { index, item in Text(item.version + (index < new.count ? " (Available)" : "")).tag(item.version) }
            }.fixedSize()
            ScrollView { MarkdownText(all.first { $0.version == selection }?.markdown ?? "").frame(maxWidth: .infinity, alignment: .leading) }
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
        }
        .padding(22).frame(width: 500, height: 440)
        .onAppear { selection = all.first?.version ?? "" }
    }
}
