import QuickLook
import SwiftUI
import UniformTypeIdentifiers

extension View {
    func floatingControls(_ radius: CGFloat = 18) -> some View { glass(in: .rect(cornerRadius: radius)) }

    // A capsule like the one in Find My. The selection turns into a Liquid Glass lens while it is dragged.
    @ViewBuilder func viewSwitcher() -> some View {
        Group { if #available(macOS 27, *) { pickerStyle(.tabs) } else { pickerStyle(.segmented) } }
            .buttonBorderShape(.capsule).controlSize(.large)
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
    @Environment(\.scenePhase) private var scenePhase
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
    @State private var highlight: Highlight?
    @State private var dismissedNotice = false
    @State private var opened = Set<CleanupKind>()

    var body: some View {
        NavigationSplitView {
            Sidebar(session: session).navigationSplitViewColumnWidth(min: 190, ideal: 220, max: 320)
        } detail: {
            // Building a page takes a moment, so the ones that were opened stay behind the current one.
            Color.clear.overlay {
                ZStack {
                    if session.phase != .start, session.tool == nil { SearchField(session: session) }
                    KeptPage(shown: session.tool == nil) { detail }
                    ForEach(CleanupKind.allCases.filter { opened.contains($0) || session.tool == $0.tool }) { kind in
                        KeptPage(shown: session.tool == kind.tool) { CleanupView(kind: kind) }
                    }
                    if session.tool == .queue { DeletionQueueView() }
                    if session.tool == .history { DeletionHistoryView() }
                }
            }
            .onChange(of: session.tool) { if let kind = session.tool.flatMap({ CleanupKind(rawValue: $0.rawValue) }) { opened.insert(kind); CleanupSearch.shared(kind).open() } }
                .safeAreaInset(edge: .bottom, spacing: 0) { DeletionBar() }
                .frame(minWidth: 420, maxWidth: .infinity, minHeight: 360, maxHeight: .infinity)
                .navigationTitle(title)
                .navigationSubtitle(subtitle)
                .toolbar { toolbar }
                .inspector(isPresented: showsInspector) {
                    InspectorView(session: session, highlight: $highlight).inspectorColumnWidth(min: 230, ideal: 270, max: 420)
                }
                // The side panel only slides when its own button is used, not with every page.
                .transaction(value: session.tool) { $0.disablesAnimations = true; $0.animation = nil }
        }
        .overlay { DropArea(targeted: { dropping = $0 }, drop: { Router.shared.open($0, in: session) }).ignoresSafeArea().accessibilityHidden(true) }
        .overlay {
            if session.showsPalette { CommandPalette(session: session) }
        }
        .overlay {
            if dropping {
                RoundedRectangle(cornerRadius: 20).strokeBorder(.tint, lineWidth: 3).padding(5).allowsHitTesting(false)
            }
        }
        .quickLookPreview($session.previewURL, in: session.previewURL == nil ? [] : session.real.prefix(100).map(\.url))
        .sheet(item: $session.sheet) { sheet in
            Group {
                switch sheet {
                case .welcome: WelcomeView(firstLaunch: true)
                case .news(let version): NewsView(since: version)
                case .device: DevicePicker(session: session)
                case .cloud: CloudSheet(session: session)
                case .search: SearchSheet(session: session)
                case .dates: DatesSheet(session: session)
                }
            }.modifier(LanguageEnvironment())
        }
        .alert("MacDirStat", isPresented: Binding(get: { session.error != nil }, set: { if !$0 { session.error = nil } })) {
            Button("OK") {}
        } message: { Text(session.error ?? "") }
        .focusedSceneValue(\.session, session)
        .background(WindowReader { session.window = $0 })
        .onChange(of: logical) { session.recompute() }
        .onChange(of: free) { session.recompute() }
        .onChange(of: unknown) { session.recompute() }
        .onChange(of: DeletionQueue.shared.review.isEmpty) { if DeletionQueue.shared.review.isEmpty, session.tool == .queue { session.tool = nil } }
        .onChange(of: session.phase) { highlight = nil; dismissedNotice = false }
        .onAppear {
            Router.shared.add(session)
            if let request, let scan = Router.shared.take(request) { session.show(scan) }
            else if let request, !request.paths.isEmpty { session.reopen(request.paths) } else { Router.shared.openPending(in: session) }
        }
        .onDisappear { Router.shared.remove(session); session.stop(); session.close() }
        .onChange(of: scenePhase, initial: true) {
            guard scenePhase == .active, !Background.quiet, !updates.recovery,
                  request?.paths.isEmpty != false, session.isBlank, session.activity == nil,
                  session.sheet == nil, session.error == nil, let introduction = Introduction.claim(VersionNote.current) else { return }
            session.sheet = introduction == .welcome ? .welcome : .news(since: introduction.since)
        }
    }

    // A window that goes behind another tab reports that its inspector closed, which would close it in every window.
    private var showsInspector: Binding<Bool> {
        Binding(get: { inspector && session.phase != .start && session.tool == nil },
                set: { if session.phase != .start, session.tool == nil, session.window?.isKeyWindow == true { inspector = $0 } })
    }

    private var title: String {
        switch session.tool {
        case .history: String(localized: "History")
        case .queue: String(localized: "Deletion Queue")
        default: session.tool.flatMap { CleanupKind(rawValue: $0.rawValue) }.map { Localization.text($0.title) } ?? session.title
        }
    }

    private var subtitle: String {
        if session.tool == .history { return String(localized: "This Session") + " · " + Format.count(DeletionQueue.shared.history.count, "item") }
        guard session.tool == nil, let tree = session.tree else { return "" }
        let _ = session.revision
        return "\(Format.size(tree.used(tree.useLogical))) · \(Format.count(tree.roots.reduce(0) { $0 + $1.items }, "item"))" + (tree.imported ? " · " + String(localized: "Report") : session.reopened ? " · " + String(localized: "Scanned at \(tree.scanned.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: Localization.shared.state.locale)))") : "")
    }

    @ViewBuilder private var detail: some View {
        switch session.phase {
        case .start:
            if session.activity == nil { StartView(session: session) } else { ActivityCard(session: session) }
        // One view for both, so open folders and the scroll position stay when the scan is done.
        case .scanning, .ready:
            VStack(spacing: 0) {
                if session.phase == .scanning { ScanBar(session: session) } else { notice }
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
        case .duplicates: session.groups != nil
        case .permissions: session.findings != nil
        case .unused: session.unused != nil
        case .changes, .compare: false
        }
    }

    @ViewBuilder private var results: some View {
        if hasList, position != .hidden {
            SplitPane(vertical: position == .below, fraction: position == .below ? $splitBelow : $splitBeside) { PaneView(session: session) } second: { graph }
        } else { PaneView(session: session) }
    }

    private var graph: some View {
        GraphView(session: session, options: GraphOptions(style: style, layout: layout, look: preset.look, frames: frames, labels: labels, dark: scheme == .dark), highlight: highlight)
            .onDisappear { session.hover = nil }
            .clipShape(.rect(cornerRadius: 10))
            .padding(10)
            .overlay(alignment: .topLeading) {
                if let zoom = session.zoom {
                    Button(zoom.displayName, systemImage: "arrow.up.left.and.arrow.down.right") { session.zoom = nil }
                        .glassButton().padding(18).help("Show everything")
                }
            }
    }

    @ViewBuilder private var notice: some View {
        if let tree = session.tree, !dismissedNotice {
            if tree.isRemote, !tree.isDevice {
                NoticeBar(icon: "cloud", text: tree.incomplete
                    ? String(localized: "Some folders on the server couldn’t be read. Totals are incomplete.")
                    : String(localized: "Read-only scan of a server. Earlier versions of files and deleted files can use more space there.")) { dismissedNotice = true }
            } else if session.isCloudFolder {
                NoticeBar(icon: "icloud", text: String(localized: "This is a cloud folder, so files that are only in the cloud count with their full size.")) { dismissedNotice = true }
            } else if tree.isRemote {
                NoticeBar(icon: "cable.connector", text: tree.incomplete
                    ? String(localized: "Some device items couldn’t be read. Totals are incomplete.")
                    : String(localized: "Read-only MTP scan. Sizes are file lengths reported by the device.")) { dismissedNotice = true }
            } else if tree.incomplete {
                NoticeBar(icon: "exclamationmark.triangle.fill", text: String(localized: "This scan was stopped early, so sizes are too low."), action: tree.imported ? nil : (String(localized: "Scan Again"), { session.rescan() })) { dismissedNotice = true }
            } else if tree.unreadable > 0, !tree.imported, !DiskAccess.shared.isGranted {
                NoticeBar(icon: "lock.fill", text: String(localized: "\(Format.count(tree.unreadable, "item")) couldn’t be read. Give MacDirStat Full Disk Access to include them."),
                          action: (String(localized: "Open Settings…"), { DiskAccess.shared.showGuide() })) { dismissedNotice = true }
            }
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        // Only what does something in the open view.
        if session.phase != .start, session.tool == nil, hasList {
            if position != .hidden { ToolbarItemGroup {
                Button("Zoom Out", systemImage: "minus.magnifyingglass") { session.zoomOut() }.disabled(session.zoom == nil).help("Zoom out in the graph")
                Button("Zoom In", systemImage: "plus.magnifyingglass") { session.zoomIn() }.disabled(session.selection.isEmpty).help("Zoom in on the selection")
            } }
            ToolbarGap()
            ToolbarItem {
                Menu("Graph", systemImage: style.icon) { GraphMenu() }.help("Choose how the graph looks")
            }
            ToolbarGap()
        }
        if session.phase != .start, session.tool == nil {
            ToolbarItemGroup {
                Button("Refresh", systemImage: "arrow.clockwise") {
                    if session.selection.isEmpty { session.rescan() } else { session.refresh(session.real) }
                }.disabled(session.selection.isEmpty ? !session.canRescan : !session.canChange).help(session.selection.isEmpty ? String(localized: "Scan again") : String(localized: "Scan the selected folders again"))
                if hasList {
                Button("Show in Finder", systemImage: Symbol.finder) { session.reveal() }.disabled(session.real.isEmpty || !session.canOpen).help("Show in Finder")
                Button("Move to Trash", systemImage: "trash") { session.trash() }.disabled(session.removable.isEmpty).help("Move the selection to the Trash")
                Button("Add to Deletion Queue", systemImage: "text.badge.plus") { session.addToQueue() }.disabled(session.removable.isEmpty).help("Add to the deletion queue, to delete later")
                }
            }
            ToolbarGap()
        }
        if session.phase != .start {
            ToolbarItem {
                Button("New Tab", systemImage: "plus") { Router.shared.openTab() }.help("Open a new tab (⌘T)")
            }
        }
        if session.phase != .start, session.tool == nil {
            ToolbarGap()
            ToolbarItem {
                Button("Inspector", systemImage: "sidebar.trailing") { inspector.toggle() }.help("Show file types and details")
            }
        }
    }
}

// A page that stays as it is while another one covers it. It keeps its size then, so resizing the window costs nothing extra.
private struct KeptPage<Content: View>: View {
    let shown: Bool
    @ViewBuilder let content: Content
    @State private var size: CGSize?

    var body: some View {
        content.frame(maxWidth: .infinity, maxHeight: .infinity)
            .onGeometryChange(for: CGSize.self) { $0.size } action: { if shown { size = $0 } }
            .frame(width: shown ? nil : size?.width, height: shown ? nil : size?.height)
            // A hidden page takes no place, or it would stretch the visible one.
            .frame(width: shown ? nil : 0, height: shown ? nil : 0)
            .opacity(shown ? 1 : 0).allowsHitTesting(shown).disabled(!shown).accessibilityHidden(!shown)
    }
}

// Puts the search field in the toolbar. It is a view of its own, so the field can leave without building the window again.
// A search during a scan starts when the scan is done.
private struct SearchField: View {
    @Bindable var session: Session

    var body: some View {
        Color.clear.allowsHitTesting(false).accessibilityHidden(true)
            .searchable(text: $session.searchText, placement: .toolbar, prompt: "Search this scan")
            .onSubmit(of: .search) {
                var query = session.query
                query.text = session.searchText
                if !query.text.isEmpty { session.search(query) }
            }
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
        Picker("Graph", selection: $style) { ForEach(GraphStyle.allCases) { Text(LocalizedStringKey($0.rawValue)).tag($0) } }.pickerStyle(.inline)
        Picker("Treemap Layout", selection: $layout) { ForEach(TreemapStyle.allCases) { Text(LocalizedStringKey($0.rawValue)).tag($0) } }.disabled(style != .treemap)
        Picker("Appearance", selection: $preset) { ForEach(GraphPreset.allCases) { Text(LocalizedStringKey($0.rawValue)).tag($0) } }
        Toggle("Show Labels", isOn: $labels).disabled(style != .treemap)
        Toggle("Show Folder Frames", isOn: $frames).disabled(style != .treemap)
        Divider()
        Picker("Position", selection: $position) { ForEach(GraphPosition.allCases) { Text(LocalizedStringKey($0.rawValue)).tag($0) } }
    }
}

struct Sidebar: View {
    @Bindable var session: Session
    @Environment(\.openWindow) private var openWindow
    @Environment(Updates.self) private var updates
    private let recents = Recents.shared
    private let saved = SavedSearches.shared
    static func tag(_ id: UUID) -> String { "saved:" + id.uuidString }
    // Rows can't be chosen during a scan. The list keeps the old row selected when that row is blocked in the same update that selects another one,
    // so this follows the start of a scan one update later.
    @State private var blocked = false
    // Closing a scan has to wait for the work on it.
    private var canStart: Bool { session.phase == .start || session.phase == .ready && session.activity == nil }
    private var selected: String { session.tool?.rawValue ?? (session.phase == .start ? "start" : session.savedSearch.map(Self.tag) ?? session.pane.rawValue) }

    var body: some View {
        // The selection always comes from the view that is open, so it can't differ from it.
        List(selection: Binding<String?>(get: { selected }, set: { value in
            guard let value, value != selected else { return }
            // Only the files are available while a scan runs.
            let tool = Session.Tool(rawValue: value)
            guard session.phase != .scanning || tool != nil || value == Pane.files.rawValue else { return }
            if let search = saved.items.first(where: { Self.tag($0.id) == value }) { return session.run(search) }
            session.tool = tool
            guard session.phase != .start else { return }
            if value == "start" { if canStart { session.close() } } else if let pane = Pane(rawValue: value) { session.pane = pane }
        })) {
            item("New Scan", "plus.circle", "start")
                .opacity(canStart ? 1 : 0.4).selectionDisabled(blocked || session.phase == .ready && !canStart)
            if session.phase != .start || !DeletionQueue.shared.history.isEmpty {
                Section("Results") {
                    if session.phase != .start { ForEach([Pane.files, .largest, .search]) { row($0) } }
                    item("History", "clock", "history", badge: DeletionQueue.shared.history.count)
                }
            }
            if session.phase != .start {
                if !saved.items.isEmpty {
                    Section("Saved Searches") {
                        ForEach(saved.items) { search in
                            item(search.name, "text.magnifyingglass", Self.tag(search.id))
                                .opacity(session.phase == .scanning ? 0.4 : 1).selectionDisabled(blocked)
                                .contextMenu {
                                    Button("Rename…") { if let name = SavedSearches.askName(search.name) { saved.rename(search.id, name) } }
                                    Button("Remove") {
                                        if session.savedSearch == search.id { session.pane = .search }
                                        saved.remove(search.id)
                                    }
                                }
                        }
                    }
                }
                Section("Tools") {
                    ForEach([Pane.duplicates, .unused, .compare, .permissions, .changes]) { row($0) }
                }
            }
            Section("Clean Up") {
                ForEach(CleanupKind.allCases) { item($0.title, $0.icon, $0.rawValue) }
                if !DeletionQueue.shared.review.isEmpty {
                    item("Deletion Queue", "trash", "queue", badge: DeletionQueue.shared.review.count)
                }
            }
            if session.phase == .start, !recents.scans.isEmpty {
                Section("Recent Scans") {
                    ForEach(recents.scans, id: \.self) { paths in
                        RecentScanRow(paths: paths, scan: { session.reopen(paths) }, remove: { recents.remove(paths) })
                            .contextMenu {
                                Button("Open in New Tab") { Router.shared.openTab(paths) }
                                Button("Open in New Window") { Router.shared.scan(paths, newWindow: true) }
                                Button("Remove from Recent Scans") { recents.remove(paths) }
                            }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .task(id: session.phase) { blocked = session.phase == .scanning }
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

    // The list doesn't always make the selected row bold when it changes together with the other rows, so each row does that itself.
    private func item(_ title: String, _ icon: String, _ tag: String, badge: Int = 0) -> some View {
        Label { Text(LocalizedStringKey(title)).fontWeight(selected == tag ? .semibold : .regular) } icon: { Image(systemName: icon) }
            .badge(badge).tag(tag)
    }

    private func row(_ pane: Pane) -> some View {
        item(pane.rawValue, pane.icon, pane.rawValue, badge: badge(pane))
            .opacity(session.phase == .scanning && pane != .files ? 0.4 : 1)
            .selectionDisabled(blocked && pane != .files)
    }

    private func badge(_ pane: Pane) -> Int {
        switch pane {
        case .duplicates: session.groups?.count ?? 0
        case .search: session.results?.count ?? 0
        case .permissions: session.findings?.count ?? 0
        case .unused: session.unused?.count ?? 0
        default: 0
        }
    }
}

private struct RecentScanRow: View {
    let paths: [String]
    let scan: () -> Void
    let remove: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 4) {
            Button(action: scan) {
                Label(paths.map { FileManager.default.displayName(atPath: $0) }.joined(separator: ", "),
                      systemImage: paths.count == 1 && Volumes.space(paths[0]) != nil ? "internaldrive" : "folder")
                    .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
            }
            .help(paths.joined(separator: "\n"))
            .accessibilityAction(named: Text("Remove from Recent Scans"), remove)

            if hovering {
                Button(action: remove) {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        .frame(width: 20, height: 20).contentShape(.rect)
                }
                .accessibilityLabel("Remove from Recent Scans").help("Remove from Recent Scans")
            }
        }
        .buttonStyle(.plain).frame(minHeight: 20).contentShape(.rect)
        .onHover { hovering = $0 }
    }
}

// Keeps its position when the content changes, which VSplitView and HSplitView don't.
struct SplitPane<First: View, Second: View>: View {
    let vertical: Bool
    @Binding var fraction: Double
    @ViewBuilder let first: First
    @ViewBuilder let second: Second
    @Environment(\.layoutDirection) private var direction

    var body: some View {
        GeometryReader { geometry in
            let sizing = SplitSizing(vertical: vertical, length: vertical ? geometry.size.height : geometry.size.width)
            let size = sizing.first(fraction)
            let layout = vertical ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
            layout {
                first.frame(width: vertical ? nil : size, height: vertical ? size : nil)
                ZStack {
                    Rectangle().fill(Color(nsColor: .separatorColor))
                        .frame(width: vertical ? nil : 1, height: vertical ? 1 : nil)
                    if vertical {
                        Capsule().fill(.secondary).frame(width: 38, height: 4)
                    }
                }
                .frame(width: vertical ? nil : sizing.handle, height: vertical ? sizing.handle : nil)
                .contentShape(.rect)
                .dividerPointer(vertical: vertical)
                .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named("split")).onChanged {
                    // The pointer is measured from the left, also when the first part is on the right.
                    let center = vertical ? $0.location.y : direction == .rightToLeft ? geometry.size.width - $0.location.x : $0.location.x
                    fraction = sizing.fraction(at: center - sizing.handle / 2)
                })
                .accessibilityElement().accessibilityLabel("Divider")
                .accessibilityValue(fraction.formatted(.percent.precision(.fractionLength(0))))
                .accessibilityAdjustableAction {
                    fraction = sizing.fraction(at: size + ($0 == .increment ? 1 : -1) * max(24, sizing.available * 0.05))
                }
                if size < sizing.available {
                    second.frame(maxWidth: .infinity, maxHeight: .infinity)
                        .frame(width: vertical ? nil : sizing.available - size, height: vertical ? sizing.available - size : nil)
                        .clipped()
                }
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
                    if index > 0 { Image(systemName: Symbol.step).foregroundStyle(.tertiary) }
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
                VStack(alignment: .leading, spacing: 2) {
                    Text(activity.title + "…").lineLimit(1).truncationMode(.middle)
                    if let detail = activity.detail { Text(detail).font(.caption).foregroundStyle(.secondary).monospacedDigit() }
                }
                if let progress = activity.progress { Button("Cancel") { progress.cancel() }.keyboardShortcut(.cancelAction) }
            }.padding(.horizontal, 18).padding(.vertical, 12).floatingControls(24)
        }
    }
}

struct WindowReader: NSViewRepresentable {
    let found: (NSWindow?) -> Void
    func makeNSView(context: Context) -> NSView {
        let view = Finder()
        DispatchQueue.main.async { found(view.window) }
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {}

    // Knows the window before it appears, so a new tab doesn't show up as a loose window first.
    private final class Finder: NSView {
        override func viewWillMove(toWindow window: NSWindow?) {
            super.viewWillMove(toWindow: window)
            if let window { Router.shared.join(window) }
        }
    }
}

extension FocusedValues {
    @Entry var session: Session?
}
