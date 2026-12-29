import SwiftUI

enum SettingsTab: String, CaseIterable, Identifiable {
    case general = "General", updates = "Updates", appearance = "Appearance", scanning = "Scanning", cleanups = "Cleanups"
    var id: Self { self }

    var icon: String {
        switch self {
        case .general: "gear"
        case .updates: "arrow.triangle.2.circlepath"
        case .appearance: "paintpalette.fill"
        case .scanning: "internaldrive.fill"
        case .cleanups: "terminal.fill"
        }
    }

    var color: Color {
        switch self {
        case .general: .gray
        case .updates: .blue
        case .appearance: .purple
        case .scanning: .orange
        case .cleanups: .green
        }
    }

    var summary: String {
        switch self {
        case .general: "Choose how sizes are shown and what needs a confirmation."
        case .updates: "Get new versions, read release notes or go back to an earlier version."
        case .appearance: "Choose how the graphs look."
        case .scanning: "Choose what a scan includes. Changes apply to the next scan."
        case .cleanups: "Add commands to the More Cleanups menu."
        }
    }
}

@MainActor @Observable
final class SettingsNavigation {
    static let shared = SettingsNavigation()
    var tab = SettingsTab.general
}

private struct SettingsIcon: View {
    let tab: SettingsTab
    var size = 20.0
    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.25, style: .continuous).fill(tab.color.gradient)
            .overlay { Image(systemName: tab.icon).font(.system(size: size * 0.55, weight: .medium)).foregroundStyle(.white) }
            .frame(width: size, height: size).accessibilityHidden(true)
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
    @AppStorage("prereleases") private var prereleases = false
    @State private var cleanups = CustomCleanup.load()
    @State private var notes = false
    @State private var versions = false
    @State private var fullAccess = DiskAccess.isGranted

    var body: some View {
        NavigationSplitView(columnVisibility: .constant(.all)) {
            List(SettingsTab.allCases, selection: Binding<SettingsTab?>(get: { navigation.tab }, set: { if let value = $0 { navigation.tab = value } })) { tab in
                Label { Text(tab.rawValue) } icon: { SettingsIcon(tab: tab) }.tag(tab)
            }
            .toolbar(removing: .sidebarToggle)
            .navigationSplitViewColumnWidth(200)
        } detail: {
            Form {
                Section {
                    VStack(spacing: 6) {
                        SettingsIcon(tab: navigation.tab, size: 52)
                        Text(navigation.tab.rawValue).font(.title2.bold())
                        Text(navigation.tab.summary).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }.frame(maxWidth: .infinity).padding(.vertical, 6).accessibilityElement(children: .combine)
                }
                page
            }
            .formStyle(.grouped).id(navigation.tab).navigationTitle(navigation.tab.rawValue)
        }
        .frame(minWidth: 700, minHeight: 480)
        .sheet(isPresented: $notes) { ReleaseNotes(update: updates.note) }
        .sheet(isPresented: $versions, onDismiss: { updates.recovery = false }) { VersionBrowser(updates: updates) }
        .onChange(of: updates.recovery, initial: true) { if updates.recovery { versions = true } }
        .onChange(of: cleanups) { CustomCleanup.save(cleanups) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in fullAccess = DiskAccess.isGranted }
    }

    @ViewBuilder private var page: some View {
        switch navigation.tab {
        case .general:
            Section("Sizes") {
                Picker("Measure by", selection: $logical) {
                    Text("Size on disk").tag(false)
                    Text("File size").tag(true)
                }
                Toggle("Show free space", isOn: $free)
                Toggle(isOn: $unknown) {
                    Text("Show unknown space")
                    Text("Snapshots, other volumes in the same container and items that can’t be read.")
                }
            }
            Section("Files") {
                Toggle("Ask before moving items to the Trash", isOn: $confirmTrash)
                MinimumSizePicker(title: "Smallest file to check for duplicates")
            }
            Section {
                LabeledContent {
                    if fullAccess { Label("Allowed", systemImage: "checkmark.circle.fill").foregroundStyle(.green) } else { Button("Open Settings…", action: DiskAccess.openSettings) }
                } label: {
                    Text("Full Disk Access")
                    Text("Lets scans include Mail, Photos and other protected folders.")
                }
            }
        case .updates:
            Section {
                LabeledContent {
                    if updates.cancellable { Button("Cancel") { updates.cancel() } } else { Button(updates.button) { updates.advance() }.disabled(updates.working) }
                } label: {
                    Text("MacDirStat \(VersionNote.current)")
                    Text(updates.status)
                }
                if updates.working { ProgressView(value: updates.fraction).progressViewStyle(.linear) }
                Toggle("Install updates automatically", isOn: Binding(get: { updates.automatic }, set: updates.setAutomatic)).disabled(!updates.supportsInstallation)
                Toggle("Include prereleases", isOn: $prereleases)
            }
            Section {
                LabeledContent("Release notes") { Button("View…") { notes = true } }
                LabeledContent("Earlier versions") { Button("Choose Version…") { versions = true } }
                Link("GitHub Releases", destination: Updates.releases)
            }
        case .appearance:
            Section {
                Picker("App theme", selection: $theme) { ForEach(["System", "Light", "Dark"], id: \.self) { Text($0).tag($0) } }
            }
            Section("Graph") {
                Picker("Style", selection: $style) { ForEach(GraphStyle.allCases) { Text($0.rawValue).tag($0) } }
                Picker("Treemap layout", selection: $layout) { ForEach(TreemapStyle.allCases) { Text($0.rawValue).tag($0) } }
                Picker(selection: $preset) { ForEach(GraphPreset.allCases) { Text($0.rawValue).tag($0) } } label: {
                    Text("Appearance")
                    Text("Classic has the original WinDirStat cushions.")
                }
                Toggle("Show labels", isOn: $labels)
                Toggle("Show folder frames", isOn: $frames)
            }
            Section("Preview") { PresetPreview(options: GraphOptions(style: style, layout: layout, look: preset.look, frames: frames, labels: labels)).frame(height: 170) }
        case .scanning:
            Section {
                Toggle(isOn: $followMounts) {
                    Text("Include mounted volumes")
                    Text("Scan other disks and network volumes that are mounted inside a folder.")
                }
                Toggle("Skip hidden items", isOn: $skipHidden)
                Picker("Skip files smaller than", selection: $minimumSize) {
                    Text("Include all").tag(0)
                    Text("100 KB").tag(100)
                    Text("1 MB").tag(1000)
                    Text("10 MB").tag(10_000)
                }
            }
            Section {
                TextEditor(text: $excluded).font(.body.monospaced()).frame(minHeight: 110).scrollContentBackground(.hidden)
            } header: { Text("Excluded items") } footer: {
                Text("One name or path on each line, such as node_modules, *.tmp or /Users/me/Archive. A line with a slash matches the whole path.").font(.caption).foregroundStyle(.secondary)
            }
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
                Button("Add Cleanup") { cleanups.append(CustomCleanup()) }
            } footer: {
                Text("Commands run in zsh once for each selected item. \"$1\" is its path. Keep the quotes, so names with spaces work.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

// A small made-up scan that shows the current graph settings.
private struct PresetPreview: View {
    let options: GraphOptions
    @Environment(\.colorScheme) private var scheme
    @Environment(\.displayScale) private var scale

    private static let tree: FileTree = {
        let root = Node("Example", .folder)
        root.flags = .root
        let types = ["", "mov", "jpg", "zip", "pdf", "swift", "mp3"]
        var seed: UInt64 = 42
        func random(_ limit: UInt64) -> UInt64 { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return (seed >> 33) % limit }
        for folder in ["Movies", "Pictures", "Projects", "Music", "Documents"] {
            let parent = Node(folder, .folder)
            parent.parent = root
            root.children.append(parent)
            for index in 0..<Int(5 + random(16)) {
                let type = Int32(1 + random(6)), file = Node("File \(index).\(types[Int(type)])", .file)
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
    let update: VersionNote?
    @Environment(\.dismiss) private var dismiss
    @State private var selection = ""
    private let history = VersionNote.history()

    var body: some View {
        let all = (update.map { new in history.contains { $0.version == new.version } ? [] : [new] } ?? []) + history
        VStack(alignment: .leading, spacing: 14) {
            Picker("Version", selection: $selection) {
                ForEach(all) { Text($0.version + ($0.version == update?.version && $0.version != VersionNote.current ? " (Available)" : "")).tag($0.version) }
            }.fixedSize()
            ScrollView { MarkdownText(all.first { $0.version == selection }?.markdown ?? "").frame(maxWidth: .infinity, alignment: .leading) }
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
        }
        .padding(22).frame(width: 500, height: 440)
        .onAppear { selection = all.first?.version ?? "" }
    }
}
