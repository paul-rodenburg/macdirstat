import QuickLook
import SwiftUI
import UniformTypeIdentifiers

extension View {
    func floatingControls(_ radius: CGFloat = 18) -> some View { glassEffect(.regular, in: .rect(cornerRadius: radius)) }

    // macOS 27 draws a picker that switches between views differently from one that sets a value.
    @ViewBuilder func viewSwitcher() -> some View {
        if #available(macOS 27, *) { pickerStyle(.tabs) } else { pickerStyle(.segmented) }
    }
}

enum GraphPosition: String, CaseIterable, Identifiable {
    case below = "Below the List", beside = "Beside the List", hidden = "Hidden"
    var id: Self { self }
}

struct WorkspaceView: View {
    @State private var session = Session()
    let request: ScanRequest?
    @Environment(\.colorScheme) private var scheme
    @Environment(Updates.self) private var updates
    @AppStorage("inspector") private var inspector = true
    @AppStorage("graphPosition") private var position = GraphPosition.below
    @AppStorage("graphStyle") private var style = GraphStyle.treemap
    @AppStorage("treemapStyle") private var layout = TreemapStyle.rows
    @AppStorage("graphPreset") private var preset = GraphPreset.calm
    @AppStorage("graphLabels") private var labels = true
    @AppStorage("graphFrames") private var frames = false
    @AppStorage("logicalSize") private var logical = false
    @AppStorage("showFree") private var free = false
    @AppStorage("showUnknown") private var unknown = true
    @AppStorage("splitBelow") private var splitBelow = 0.48
    @AppStorage("splitBeside") private var splitBeside = 0.5
    @State private var dropping = false
    @State private var highlight: Int32?
    @State private var dismissedNotice = false

    var body: some View {
        NavigationSplitView {
            Sidebar(session: session).navigationSplitViewColumnWidth(min: 190, ideal: 220, max: 320)
        } detail: {
            detail
                .frame(minWidth: 420, maxWidth: .infinity, minHeight: 360, maxHeight: .infinity)
                .navigationTitle(session.title)
                .navigationSubtitle(subtitle)
                .toolbar { toolbar }
                .inspector(isPresented: Binding(get: { inspector && session.phase == .ready }, set: { inspector = $0 })) {
                    InspectorView(session: session, highlight: $highlight).inspectorColumnWidth(min: 230, ideal: 270, max: 420)
                }
        }
        .modifier(SearchField(session: session))
        .dropDestination(for: URL.self) { urls, _ in
            Router.shared.open(urls, in: session)
            return true
        } isTargeted: { dropping = $0 }
        .overlay {
            if dropping {
                RoundedRectangle(cornerRadius: 20).strokeBorder(.tint, lineWidth: 3).padding(5).allowsHitTesting(false)
            }
        }
        .quickLookPreview($session.previewURL, in: session.previewURL == nil ? [] : session.real.prefix(100).map(\.url))
        .sheet(item: $session.sheet) { sheet in
            switch sheet {
            case .search: SearchSheet(session: session)
            case .dates: DatesSheet(session: session)
            }
        }
        .alert("MacDirStat", isPresented: Binding(get: { session.error != nil }, set: { if !$0 { session.error = nil } })) {
            Button("OK") {}
        } message: { Text(session.error ?? "") }
        .focusedSceneValue(\.session, session)
        .background(WindowReader { session.window = $0 })
        .onChange(of: logical) { session.recompute() }
        .onChange(of: free) { session.recompute() }
        .onChange(of: unknown) { session.recompute() }
        .onChange(of: session.phase) { highlight = nil; dismissedNotice = false }
        .onAppear {
            Router.shared.add(session)
            if let request, !request.paths.isEmpty { session.scan(request.paths) } else { Router.shared.openPending(in: session) }
        }
        .onDisappear { Router.shared.remove(session); session.discard() }
    }

    private var subtitle: String {
        guard let tree = session.tree, session.phase == .ready else { return "" }
        return "\(Format.size(tree.used(logical))) · \(Format.count(tree.roots.reduce(0) { $0 + $1.items }, "item"))" + (tree.imported ? " · Report" : "")
    }

    @ViewBuilder private var detail: some View {
        switch session.phase {
        case .start:
            if session.activity == nil { StartView(session: session) } else { ActivityCard(session: session) }
        case .scanning: ScanView(session: session)
        case .ready:
            VStack(spacing: 0) {
                notice
                results.frame(maxWidth: .infinity, maxHeight: .infinity)
                PathBar(session: session)
            }
            .overlay(alignment: .bottom) {
                if session.activity != nil { ActivityCard(session: session).padding(.bottom, 44) }
            }
        }
    }

    // Panes without a list of files get all the space.
    private var hasList: Bool {
        switch session.pane {
        case .files, .largest: true
        case .search: session.results != nil
        case .duplicates: session.duplicates != nil
        case .permissions: session.findings != nil
        case .changes, .age: false
        }
    }

    @ViewBuilder private var results: some View {
        if hasList, position != .hidden {
            SplitPane(vertical: position == .below, fraction: position == .below ? $splitBelow : $splitBeside) { PaneView(session: session) } second: { graph }
        } else { PaneView(session: session) }
    }

    private var graph: some View {
        GraphView(session: session, options: GraphOptions(style: style, layout: layout, look: preset.look, frames: frames, labels: labels, dark: scheme == .dark), highlight: highlight)
            .clipShape(.rect(cornerRadius: 10))
            .padding(10)
            .overlay(alignment: .topLeading) {
                if let zoom = session.zoom {
                    Button(zoom.displayName, systemImage: "arrow.up.left.and.arrow.down.right") { session.zoom = nil }
                        .buttonStyle(.glass).padding(18).help("Show everything")
                }
            }
    }

    @ViewBuilder private var notice: some View {
        if let tree = session.tree, !dismissedNotice {
            if tree.incomplete {
                NoticeBar(icon: "exclamationmark.triangle.fill", text: "This scan was stopped early, so sizes are too low.", action: tree.imported ? nil : ("Scan Again", { session.rescan() })) { dismissedNotice = true }
            } else if tree.unreadable > 0, !tree.imported, !DiskAccess.isGranted {
                NoticeBar(icon: "lock.fill", text: "\(Format.count(tree.unreadable, "item")) couldn’t be read. Give MacDirStat Full Disk Access to include them.",
                          action: ("Open Settings…", { DiskAccess.openSettings() })) { dismissedNotice = true }
            }
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        if session.phase == .ready {
            ToolbarItemGroup {
                Button("Zoom Out", systemImage: "minus.magnifyingglass") { session.zoomOut() }.disabled(session.zoom == nil).help("Zoom out in the graph")
                Button("Zoom In", systemImage: "plus.magnifyingglass") { session.zoomIn() }.disabled(session.selection.isEmpty).help("Zoom in on the selection")
            }
            ToolbarSpacer(.fixed)
            ToolbarItem {
                Menu("Graph", systemImage: style.icon) { GraphMenu() }.help("Choose how the graph looks")
            }
            ToolbarSpacer(.fixed)
            ToolbarItemGroup {
                Button("Refresh", systemImage: "arrow.clockwise") {
                    if session.selection.isEmpty { session.rescan() } else { session.refresh(session.real) }
                }.disabled(!session.canChange).help(session.selection.isEmpty ? "Scan again" : "Scan the selected folders again")
                Button("Show in Finder", systemImage: "finder") { session.reveal() }.disabled(session.real.isEmpty || !session.canChange).help("Show in Finder")
                Button("Move to Trash", systemImage: "trash") { session.trash() }.disabled(session.removable.isEmpty).help("Move the selection to the Trash")
            }
            ToolbarSpacer(.fixed)
            ToolbarItem {
                Button("Inspector", systemImage: "sidebar.trailing") { inspector.toggle() }.help("Show file types and details")
            }
        }
    }
}

// The search field only makes sense with a finished scan.
private struct SearchField: ViewModifier {
    @Bindable var session: Session
    func body(content: Content) -> some View {
        if session.phase == .ready {
            content.searchable(text: $session.searchText, placement: .toolbar, prompt: "Search this scan")
                .onSubmit(of: .search) {
                    var query = session.query
                    query.text = session.searchText
                    if !query.text.isEmpty { session.search(query) }
                }
        } else { content }
    }
}

// Menu items shared by the toolbar and the View menu.
struct GraphMenu: View {
    @AppStorage("graphPosition") private var position = GraphPosition.below
    @AppStorage("graphStyle") private var style = GraphStyle.treemap
    @AppStorage("treemapStyle") private var layout = TreemapStyle.rows
    @AppStorage("graphPreset") private var preset = GraphPreset.calm
    @AppStorage("graphLabels") private var labels = true
    @AppStorage("graphFrames") private var frames = false

    var body: some View {
        Picker("Graph", selection: $style) { ForEach(GraphStyle.allCases) { Text($0.rawValue).tag($0) } }.pickerStyle(.inline)
        Picker("Treemap Layout", selection: $layout) { ForEach(TreemapStyle.allCases) { Text($0.rawValue).tag($0) } }.disabled(style != .treemap)
        Picker("Appearance", selection: $preset) { ForEach(GraphPreset.allCases) { Text($0.rawValue).tag($0) } }
        Toggle("Show Labels", isOn: $labels).disabled(style != .treemap)
        Toggle("Show Folder Frames", isOn: $frames).disabled(style != .treemap)
        Divider()
        Picker("Position", selection: $position) { ForEach(GraphPosition.allCases) { Text($0.rawValue).tag($0) } }
    }
}

struct Sidebar: View {
    @Bindable var session: Session
    @Environment(\.openWindow) private var openWindow
    @Environment(Updates.self) private var updates
    @State private var recents = Recents.load()

    var body: some View {
        List(selection: Binding<String?>(get: { session.phase == .ready ? session.pane.rawValue : "start" }, set: { value in
            guard let value, session.phase == .ready, session.activity == nil else { return }
            if value == "start" { session.close() } else if let pane = Pane(rawValue: value) { session.pane = pane }
        })) {
            Label("New Scan", systemImage: "plus.circle").tag("start")
            if session.phase == .ready {
                Section("Results") {
                    ForEach([Pane.files, .largest, .search]) { row($0) }
                }
                Section("Tools") {
                    ForEach([Pane.duplicates, .permissions, .age, .changes]) { row($0) }
                }
            } else if !recents.isEmpty {
                Section("Recent Scans") {
                    ForEach(recents, id: \.self) { paths in
                        Button { session.scan(paths) } label: {
                            Label(paths.map(Self.name).joined(separator: ", "), systemImage: paths.count == 1 && Volumes.space(paths[0]) != nil ? "internaldrive" : "folder").lineLimit(1)
                        }
                        .buttonStyle(.plain).disabled(session.phase == .scanning).help(paths.joined(separator: "\n"))
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .onChange(of: session.phase) { recents = Recents.load() }
        .safeAreaInset(edge: .bottom) {
            VStack(alignment: .leading, spacing: 12) {
                if updates.found {
                    Button("Update Available", systemImage: "arrow.down.circle.fill") { SettingsNavigation.shared.tab = .updates; openWindow(id: "settings") }
                        .buttonStyle(.plain).foregroundStyle(.tint)
                }
                Button("Settings", systemImage: "gearshape") { openWindow(id: "settings") }.buttonStyle(.plain)
            }.padding().frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    static func name(_ path: String) -> String { FileManager.default.displayName(atPath: path) }

    private func row(_ pane: Pane) -> some View {
        Label(pane.rawValue, systemImage: pane.icon).badge(badge(pane)).tag(pane.rawValue)
    }

    private func badge(_ pane: Pane) -> Int {
        switch pane {
        case .duplicates: session.duplicates?.count ?? 0
        case .search: session.results?.count ?? 0
        case .permissions: session.findings?.count ?? 0
        default: 0
        }
    }
}

// Keeps its position when the content changes, which VSplitView and HSplitView don't.
struct SplitPane<First: View, Second: View>: View {
    let vertical: Bool
    @Binding var fraction: Double
    @ViewBuilder let first: First
    @ViewBuilder let second: Second

    var body: some View {
        GeometryReader { geometry in
            let total = max(1, vertical ? geometry.size.height : geometry.size.width)
            let least = min(vertical ? 130 : 220, total / 2)
            let size = min(max(total * fraction, least), total - least)
            let layout = vertical ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
            layout {
                first.frame(width: vertical ? nil : size, height: vertical ? size : nil)
                Divider().overlay {
                    Color.clear.contentShape(.rect)
                        .frame(width: vertical ? nil : 9, height: vertical ? 9 : nil)
                        .pointerStyle(vertical ? .rowResize : .columnResize)
                        .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named("split")).onChanged {
                            fraction = min(max((vertical ? $0.location.y : $0.location.x), least), total - least) / total
                        })
                        .accessibilityElement().accessibilityLabel("Divider").accessibilityValue(fraction.formatted(.percent.precision(.fractionLength(0))))
                        .accessibilityAdjustableAction { fraction = min(max(fraction + ($0 == .increment ? 0.05 : -0.05), least / total), 1 - least / total) }
                }.zIndex(1)
                second.frame(maxWidth: .infinity, maxHeight: .infinity)
            }.coordinateSpace(.named("split"))
        }
    }
}

struct NoticeBar: View {
    let icon: String
    let text: String
    var action: (String, () -> Void)?
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon).foregroundStyle(.orange)
            Text(text).lineLimit(2)
            Spacer()
            if let action { Button(action.0, action: action.1) }
            Button("Dismiss", systemImage: "xmark", action: dismiss).labelStyle(.iconOnly).buttonStyle(.borderless)
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(.orange.opacity(0.1), in: .rect(cornerRadius: 12))
        .padding(.horizontal, 10).padding(.top, 8)
    }
}

// Shows where the pointer or the selection is. Each folder in the path can be selected.
struct PathBar: View {
    let session: Session

    var body: some View {
        // Reading the revision keeps the bar current after a refresh.
        let _ = session.revision
        let node = session.hover ?? session.selection.last ?? session.graphRoot
        HStack(spacing: 4) {
            if let node {
                let parts = chain(node)
                ForEach(Array(parts.enumerated()), id: \.offset) { index, part in
                    if index > 0 { Image(systemName: "chevron.compact.right").foregroundStyle(.tertiary) }
                    Button { session.select(part) } label: {
                        HStack(spacing: 4) {
                            Image(nsImage: Icons.image(part)).resizable().frame(width: 14, height: 14)
                            Text(part.displayName).lineLimit(1).truncationMode(.middle)
                        }
                    }
                    .buttonStyle(.plain).layoutPriority(index == parts.count - 1 ? 1 : 0)
                }
                Spacer(minLength: 12)
                if session.hover == nil, session.selection.count > 1 {
                    Text("\(session.selection.count.formatted()) selected · \(Format.size(Cleanup.outermost(session.selection.count < 5000 ? session.selection : []).reduce(0) { $0 + $1.physical }))").layoutPriority(2)
                } else {
                    Text(Format.size(node.size(session.tree?.useLogical ?? false)) + (node.isLeaf ? "" : " · " + Format.count(node.items, "item"))).monospacedDigit().layoutPriority(2)
                }
            }
        }
        .font(.callout).foregroundStyle(.secondary)
        .padding(.horizontal, 16).frame(height: 30)
        .accessibilityElement(children: .contain).accessibilityLabel("Path")
    }

    private func chain(_ node: Node) -> [Node] {
        var result = [node]
        while let parent = result[0].parent, parent.kind != .computer { result.insert(parent, at: 0) }
        // Long paths keep the start and the end.
        return result.count > 7 ? [result[0]] + result.suffix(6) : result
    }
}

struct ActivityCard: View {
    let session: Session
    var body: some View {
        if let activity = session.activity {
            HStack(spacing: 14) {
                if let fraction = activity.fraction { ProgressView(value: fraction).frame(width: 160) } else { ProgressView().controlSize(.small) }
                Text(activity.title + "…")
                if let progress = activity.progress { Button("Cancel") { progress.cancel() }.keyboardShortcut(.cancelAction) }
            }.padding(.horizontal, 18).padding(.vertical, 12).floatingControls(24)
        }
    }
}

struct WindowReader: NSViewRepresentable {
    let found: (NSWindow?) -> Void
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { found(view.window) }
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {}
}

extension FocusedValues {
    @Entry var session: Session?
}
