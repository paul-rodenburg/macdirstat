import AppKit
import SwiftUI

// The tools that look for something to delete. They work without a scan.
enum CleanupKind: String, CaseIterable, Identifiable {
    case goal, uninstaller, leftovers, developer, installers
    var id: Self { self }
    var tool: Session.Tool { Session.Tool(rawValue: rawValue)! }

    var title: String {
        switch self {
        case .goal: "Free Up Space"
        case .uninstaller: "Uninstall Apps"
        case .leftovers: "App Leftovers"
        case .developer: "Developer Cleanup"
        case .installers: "Old Downloads"
        }
    }

    var icon: String {
        switch self {
        case .goal: "target"
        case .uninstaller: "app.badge.checkmark"
        case .leftovers: "puzzlepiece.extension"
        case .developer: "hammer"
        case .installers: "arrow.down.app"
        }
    }

    var text: String {
        switch self {
        case .goal: String(localized: "MacDirStat looks for files that you won’t miss. You choose what to delete before anything happens.")
        case .uninstaller: String(localized: "Remove an app together with its settings, caches and data in your Library folder.")
        case .leftovers: String(localized: "Deleting an app leaves its settings, caches and data in your Library folder. MacDirStat looks for files whose app isn’t on this Mac.")
        case .developer: String(localized: "Find build results, simulators, Docker images and downloaded packages that can be created again.")
        case .installers: String(localized: "Find installers of apps that you already have, archives that are already unpacked and downloads that you no longer use.")
        }
    }

    var button: String {
        switch self {
        case .goal: String(localized: "Find Files to Delete")
        case .leftovers: String(localized: "Find Leftovers")
        default: String(localized: "Search")
        }
    }

    var nothing: String {
        switch self {
        case .uninstaller: String(localized: "No apps found")
        case .leftovers: String(localized: "No leftovers")
        default: String(localized: "Nothing to clean up")
        }
    }

    var sections: [String] {
        switch self {
        case .goal: [String(localized: "Safe to delete"), String(localized: "Temporary files"), String(localized: "Not used for a long time"), String(localized: "Check first")]
        case .uninstaller: [String(localized: "Apps")]
        case .leftovers: [String(localized: "App not found"), String(localized: "Check first")]
        case .developer: [String(localized: "Can be created again"), String(localized: "Check first")]
        case .installers: [String(localized: "No longer needed"), String(localized: "Check first")]
        }
    }

    var footer: String? {
        switch self {
        case .leftovers: String(localized: "Look through the files before you delete them. Apps on disks that aren’t connected also seem deleted, and an app you install again starts without its old settings.")
        case .uninstaller: String(localized: "Open an app to choose which of its files stay. Its documents in other folders are never included.")
        case .goal: String(localized: "Some files share storage, so the space that you get can be a little less.")
        default: nil
        }
    }

    // Without options there is nothing to do before a search, so it begins when the tool opens.
    var hasOptions: Bool { self == .goal || self == .installers }

    func find(_ progress: TaskProgress) -> [CleanupItem] {
        switch self {
        case .goal: Goal.find(progress: progress)
        case .uninstaller: AppFiles.find(progress: progress)
        case .leftovers: Leftovers.find(installed: Leftovers.installed(), progress: progress).map(CleanupItem.init)
        case .developer: DeveloperFiles.find(progress: progress)
        case .installers: Installers.find(months: Steps.months[0], byAdded: true, progress: progress)
        }
    }
}

@MainActor @Observable
final class CleanupSearch {
    private static let all = Dictionary(uniqueKeysWithValues: CleanupKind.allCases.map { ($0, CleanupSearch($0)) })
    static func shared(_ kind: CleanupKind) -> CleanupSearch { all[kind]! }

    let kind: CleanupKind
    // Replaced in tests, so that those never look through the files of a person.
    static var finder: @Sendable (CleanupKind, TaskProgress) -> [CleanupItem] = { $0.find($1) }

    // Old downloads are found with both dates and the shortest time, so that the slider only has to choose from them.
    private(set) var found: [CleanupItem]?
    var items: [CleanupItem]? {
        guard kind == .installers, let found else { return found }
        let limit = Int64(Calendar.current.date(byAdding: .month, value: -max(1, UserDefaults.standard.integer(forKey: "downloadMonths")), to: Date())!.timeIntervalSince1970)
        let byAdded = UserDefaults.standard.bool(forKey: "downloadsByAdded")
        return found.compactMap { item in
            var item = item
            item.byAdded = byAdded
            // The time counts for installers and archives too. Otherwise the list shows newer dates than the slider allows.
            guard item.date < limit else { return nil }
            if item.isOld, byAdded { item.note = String(localized: "Added a long time ago") }
            return item
        }
    }
    private(set) var progress: TaskProgress?
    // Programs that are deleting something themselves.
    private(set) var working = false
    var problem: String?
    var chosen = Set<String>()
    // Files of chosen items that stay.
    var kept = Set<String>()
    var searching: Bool { progress != nil }

    init(_ kind: CleanupKind, items: [CleanupItem]? = nil) { (self.kind, found) = (kind, items) }

    func open() { if !kind.hasOptions, found == nil { run() } }

    func run() {
        guard !searching else { return }
        let progress = TaskProgress(), kind = kind, finder = Self.finder
        self.progress = progress
        (chosen, kept) = ([], [])
        Task {
            let found = await withCheckedContinuation { result in
                // Reading a home folder takes a while, so this gets a thread of its own.
                DispatchQueue.global(qos: .userInitiated).async { result.resume(returning: finder(kind, progress)) }
            }
            self.progress = nil
            guard !progress.isCancelled else { return }
            self.found = found.map { item in
                var item = item
                item.files.removeAll { Cleanup.isChosen($0.path) }
                return item
            }
            update()
            if kind == .goal { choose() }
        }
    }

    // Selects enough to reach the goal.
    func choose() {
        kept = []
        chosen = Goal.choose(items ?? [], goal: Goal.bytes(Goal.nearest(UserDefaults.standard.integer(forKey: "goal"))))
    }

    // Takes deleted items out of the list.
    func update() {
        guard let old = found else { return }
        found = old.compactMap { item in
            if item.action == .emptyTrash { return ((try? FileManager.default.contentsOfDirectory(atPath: item.id)) ?? [""]).contains { $0 != ".DS_Store" } ? item : nil }
            guard item.action == .trash else { return item }
            var item = item
            item.files.removeAll { !Cleanup.exists($0.path) }
            return item.files.isEmpty ? nil : item
        }
        chosen.formIntersection(found!.map(\.id))
    }

    var selected: [CleanupItem] {
        (items ?? []).filter { chosen.contains($0.id) }.compactMap { item in
            var item = item
            item.files.removeAll { kept.contains($0.path) }
            return item.files.isEmpty && item.action == .trash ? nil : item
        }
    }

    static func requests(_ items: [CleanupItem]) -> [DeletionQueue.Request] {
        items.filter { $0.action == .trash }.flatMap(\.files).map { .init(path: $0.path, folder: $0.folder, size: $0.size, count: $0.count + 1) }
    }

    // Items that are ready for the deletion queue or already in it.
    static func isQueued(_ item: CleanupItem) -> Bool { !item.files.isEmpty && item.files.allSatisfy { DeletionQueue.shared.isInReview($0.path) } }

    // Leaves out what something else already deleted, and tells the person when a whole item is gone.
    private func present(_ items: [CleanupItem]) -> [CleanupItem] {
        let gone = items.filter { item in item.action == .trash && !item.files.contains { Cleanup.exists($0.path) } }
        if !gone.isEmpty { DeletionQueue.shared.forget(Set(gone.flatMap(\.files).map(\.path))); update(); Missing.tell(gone.map(\.title)) }
        return items.compactMap { item in
            var item = item
            item.files.removeAll { !Cleanup.exists($0.path) }
            return item.action == .trash && item.files.isEmpty ? nil : item
        }
    }

    func addToQueue(_ items: [CleanupItem]) {
        let items = present(items).filter { $0.action == .trash }
        DeletionQueue.shared.add(Self.requests(items), .trash, review: true)
        chosen.subtract(items.map(\.id))
    }

    func ask(_ items: [CleanupItem], _ mode: DeletionJob.Mode) {
        guard !working else { return }
        let items = present(items), forever = mode == .delete
        guard !items.isEmpty else { return }
        var text = items.prefix(8).map { "• " + $0.title + " (" + Format.size($0.size) + ")" }.joined(separator: "\n") + (items.count > 8 ? "\n" + String(localized: "And \(items.count - 8) more.") : "")
        let running = kind == .uninstaller ? Self.running(items).compactMap(\.localizedName) : []
        if !running.isEmpty { text += "\n\n" + String(localized: "These apps are open and will quit first: \(running.joined(separator: ", "))") }
        let direct = items.filter { $0.action != .trash }.map(\.title)
        if forever { text += "\n\n" + String(localized: " You can’t undo this.").trimmingCharacters(in: .whitespaces) } else {
            if !direct.isEmpty { text += "\n\n" + String(localized: "Deleted immediately, which you can’t undo: \(direct.joined(separator: ", "))") }
            if direct.count < items.count { text += "\n\n" + String(localized: " The space becomes available when you empty the Trash.").trimmingCharacters(in: .whitespaces) }
        }
        let title = kind == .uninstaller ? String(localized: "Uninstall these apps and delete their files?") : forever ? String(localized: "Delete Immediately?") : direct.isEmpty ? String(localized: "Move these items to the Trash?") : String(localized: "Delete these items?")
        guard Session.confirm(title, text, kind == .uninstaller ? String(localized: "Uninstall") : direct.isEmpty && !forever ? String(localized: "Move to Trash") : String(localized: "Delete"), critical: forever) else { return }
        delete(items, mode)
    }

    // Call this after the person confirmed it.
    func delete(_ items: [CleanupItem], _ mode: DeletionJob.Mode = .trash) {
        guard !working else { return }
        working = true
        Task {
            defer { working = false }
            guard await quit(items) else { return }
            // Emptying comes first, so that it can't include what moves to the Trash now.
            if items.contains(where: { $0.action == .emptyTrash }) {
                DeletionQueue.shared.emptyTrash()
                while DeletionQueue.shared.pending.contains(where: { $0.mode == .emptyTrash }) { try? await Task.sleep(for: .milliseconds(100)) }
            }
            DeletionQueue.shared.add(Self.requests(items), mode)
            var failed = [String]()
            for item in items {
                guard case .command(let command) = item.action else { continue }
                if await Task.detached(operation: { output(of: command, limit: 600) }).value == nil { failed.append(item.title) } else { self.found?.removeAll { $0.id == item.id } }
            }
            chosen.subtract(items.map(\.id))
            if !failed.isEmpty { problem = String(localized: "These items couldn’t be deleted: \(failed.joined(separator: ", "))") }
        }
    }

    static func running(_ items: [CleanupItem]) -> [NSRunningApplication] {
        let paths = Set(items.map(\.id))
        return NSWorkspace.shared.runningApplications.filter { app in app.bundleURL.map { paths.contains($0.path) } == true }
    }

    // An app that is open would write its files again.
    private func quit(_ items: [CleanupItem]) async -> Bool {
        guard kind == .uninstaller else { return true }
        let apps = Self.running(items)
        apps.forEach { $0.terminate() }
        for _ in 0..<100 where !apps.allSatisfy(\.isTerminated) { try? await Task.sleep(for: .milliseconds(100)) }
        if let app = apps.first(where: { !$0.isTerminated }) {
            problem = String(localized: "“\(app.localizedName ?? "")” is still open. Quit it and try again.")
            return false
        }
        return true
    }
}

// How the lists of these tools are sorted.
enum CleanupOrder: String, CaseIterable, Identifiable {
    case large = "Largest First", small = "Smallest First", first = "Name A–Z", last = "Name Z–A", old = "Oldest First", new = "Newest First"
    var id: Self { self }

    func sorted(_ items: [CleanupItem]) -> [CleanupItem] {
        func by<T>(_ key: (CleanupItem) -> T, _ before: (T, T) -> Bool) -> [CleanupItem] {
            // The keys are worked out once, and equal items keep their order.
            items.map { (key($0), $0) }.enumerated().sorted { before($0.element.0, $1.element.0) || !before($1.element.0, $0.element.0) && $0.offset < $1.offset }.map(\.element.1)
        }
        // Items without a date come last either way.
        return switch self {
        case .large: by(\.size, >)
        case .small: by(\.size, <)
        case .first: by(\.title) { $0.localizedStandardCompare($1) == .orderedAscending }
        case .last: by(\.title) { $0.localizedStandardCompare($1) == .orderedDescending }
        case .old: by({ $0.date > 0 ? $0.date : .max }, <)
        case .new: by(\.date, >)
        }
    }
}

struct CleanupFilter: Equatable {
    var section: Int?
    var text = ""
    var large = false
    var unused = false
    var isOn: Bool { !text.isEmpty || large || unused }

    func apply(_ items: [CleanupItem], now: Date = Date()) -> [CleanupItem] {
        let limit = Int64(Calendar.current.date(byAdding: .month, value: -6, to: now)!.timeIntervalSince1970)
        return items.filter { item in
            (section == nil || item.section == section) && (!large || item.size > 1_000_000_000) && (!unused || item.used > 0 && item.used < limit)
                && (text.isEmpty || (item.title + "\n" + item.detail).localizedStandardContains(text))
        }
    }
}

struct CleanupView: View {
    let kind: CleanupKind
    @Bindable private var search: CleanupSearch
    @AppStorage("goal") private var goal = 20
    @AppStorage("downloadMonths") private var months = 3
    @AppStorage("downloadsByAdded") private var byAdded = false
    @AppStorage("cleanupOrder") private var order = CleanupOrder.large
    @State var filter = CleanupFilter()
    @State private var expanded = Set<String>()
    @Environment(\.layoutDirection) private var direction

    init(kind: CleanupKind, filter: CleanupFilter = CleanupFilter()) {
        self.kind = kind
        _filter = State(initialValue: filter)
        search = CleanupSearch.shared(kind)
    }

    var body: some View {
        Group {
            if let progress = search.progress {
                VStack(spacing: 12) {
                    ProgressView()
                    Text(Localization.text("Searching") + "…").foregroundStyle(.secondary)
                    Button("Cancel") { progress.cancel() }.buttonStyle(.glass).buttonBorderShape(.capsule).controlSize(.large)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let items = search.items, let found = search.found, !found.isEmpty { list(items, found) } else if kind == .goal, search.items == nil {
                GoalView(goal: $goal, text: kind.text, button: kind.button) { search.run() }
            } else {
                let empty = search.items != nil
                StartPage(icon: empty ? "checkmark" : kind.icon, title: empty ? kind.nothing : Localization.text(kind.title), text: kind.text,
                          points: kind == .installers && !empty ? [String(localized: "Installers"), String(localized: "Unpacked archives"), String(localized: "Not used for a long time")] : [],
                          button: empty ? String(localized: "Search Again") : kind.button, start: search.run) { if kind == .installers { slider } }
            }
        }
        .onChange(of: DeletionQueue.shared.revision) { search.update() }
        .onChange(of: goal) { search.choose() }
        .alert("MacDirStat", isPresented: Binding(get: { search.problem != nil }, set: { if !$0 { search.problem = nil } })) { Button("OK") {} } message: { Text(search.problem ?? "") }
    }

    @ViewBuilder private var slider: some View {
        if kind == .goal { StepSlider(title: String(localized: "Goal"), steps: Goal.steps, name: { Format.size(Goal.bytes($0)) }, value: $goal) }
        if kind == .installers {
            VStack(spacing: 18) {
                GlassSwitch(title: "Options", selection: $byAdded, items: [(false, "Last used"), (true, "Date added")], padding: 16)
                StepSlider(title: byAdded ? String(localized: "Added longer ago than") : String(localized: "Not used for"), steps: Steps.months, name: Steps.month, value: $months)
            }
        }
    }

    // MARK: List

    private func list(_ all: [CleanupItem], _ found: [CleanupItem]) -> some View {
        let sections = kind.sections.indices.filter { index in found.contains { $0.section == index } }
        var filter = filter
        // The chosen section can be empty after a deletion.
        if let section = filter.section, sections.count < 2 || !sections.contains(section) { filter.section = nil }
        let items = order.sorted(filter.apply(all))
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if let footer = kind.footer { Text(footer).font(.caption).foregroundStyle(.secondary).padding(.horizontal, 24).padding(.bottom, 8) }
                ForEach(items) { row($0) }
            }.padding(.horizontal, 16).padding(.bottom, 12)
        }
        .overlay {
            if items.isEmpty {
                if filter.text.isEmpty { ContentUnavailableView("No matching items", systemImage: "line.3.horizontal.decrease") } else { ContentUnavailableView.search(text: filter.text) }
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) { controls(all, sections, filter.section, digits: found.count.formatted().count).padding(.horizontal, 16).padding(.vertical, 10) }
        .safeAreaInset(edge: .bottom, spacing: 0) { actions(all, shown: items).padding(.horizontal, 16).padding(.bottom, 12) }
    }

    // One row when it fits, otherwise two, and a menu when the sections alone are too wide.
    private func controls(_ all: [CleanupItem], _ sections: [Int], _ section: Int?, digits: Int) -> some View {
        let counts = Dictionary(all.map { ($0.section, 1) }, uniquingKeysWith: +)
        // Room for the highest number, so that nothing moves while a slider changes the numbers.
        func number(_ count: Int) -> String { let text = count.formatted(); return "  " + String(repeating: "\u{2007}", count: max(0, digits - text.count)) + text }
        let picker = Picker("Show Only", selection: Binding(get: { section }, set: { filter.section = $0 })) {
            Text(verbatim: String(localized: "All") + number(all.count)).tag(Int?.none)
            ForEach(sections, id: \.self) { Text(verbatim: kind.sections[$0] + number(counts[$0, default: 0])).tag(Int?.some($0)) }
        }.labelsHidden()
        let field = GlassSearchField(text: $filter.text)
        let options = Group {
            if kind == .goal { OptionsButton(summary: about(Goal.nearest(goal)), all: Goal.steps.map(about)) { slider } }
            if kind == .installers { OptionsButton(summary: Steps.month(months), all: Steps.months.map(Steps.month)) { slider } }
            Button("Search Again", systemImage: "arrow.clockwise") { search.run() }.labelStyle(.iconOnly).buttonStyle(.glass).buttonBorderShape(.circle).controlSize(.large).help("Search Again")
        }
        let tools = HStack(spacing: 8) { field.frame(minWidth: 120, idealWidth: 180, maxWidth: 240); sorting.fixedSize(); options }
        // In a narrow window a long filter is cut off, instead of pushing the page aside.
        let narrow = VStack(alignment: .leading, spacing: 8) {
            field
            HStack(spacing: 8) { sorting.frame(minWidth: 0, alignment: .leading); Spacer(minLength: 0); options }
        }
        return ViewThatFits(in: .horizontal) {
            if sections.count < 2 { tools } else {
                HStack(spacing: 12) { picker.viewSwitcher().fixedSize(); Spacer(minLength: 0); tools }
                VStack(alignment: .leading, spacing: 8) { picker.viewSwitcher().fixedSize(); tools }
                VStack(alignment: .leading, spacing: 8) { picker.pickerStyle(.menu).fixedSize(); tools }
            }
            VStack(alignment: .leading, spacing: 8) { if sections.count > 1 { picker.pickerStyle(.menu).fixedSize() }; narrow }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func about(_ step: Int) -> String { String(localized: "About \(Format.size(Goal.bytes(step)))") }

    private var sorting: some View {
        var parts = [Localization.text(order.rawValue)]
        let large = String(localized: "Larger than") + " " + Format.size(1_000_000_000), unused = String(localized: "Not used for") + " " + Steps.month(6)
        if filter.large { parts.append(large) }
        if filter.unused { parts.append(unused) }
        return Menu {
            Picker("Sort By", selection: $order) { ForEach(CleanupOrder.allCases) { Text(LocalizedStringKey($0.rawValue)).tag($0) } }.pickerStyle(.inline)
            Section("Show Only") {
                Toggle(isOn: $filter.large) { Text(verbatim: large) }
                Toggle(isOn: $filter.unused) { Text(verbatim: unused) }
            }
        } label: { Label(parts.joined(separator: " · "), systemImage: "line.3.horizontal.decrease").lineLimit(1) }
            .menuIndicator(.hidden).buttonStyle(.glass).buttonBorderShape(.capsule).controlSize(.large)
    }

    private func actions(_ all: [CleanupItem], shown: [CleanupItem]) -> some View {
        let selected = search.selected, size = selected.reduce(0) { $0 + $1.size }, target = Goal.bytes(Goal.nearest(goal))
        let total = selected.isEmpty ? all.reduce(0) { $0 + $1.size } : size, none = search.chosen.isEmpty
        let select = Button(none ? String(localized: "Select All") : String(localized: "Deselect All"), systemImage: none ? "checklist.checked" : "checklist.unchecked") { search.chosen = none ? Set(shown.map(\.id)) : [] }
            .disabled(none && shown.isEmpty).help(none ? "Select All" : "Deselect All")
        let queue = Button("Add to Deletion Queue", systemImage: "text.badge.plus") { search.addToQueue(selected) }
            .disabled(!selected.contains { $0.action == .trash && !CleanupSearch.isQueued($0) }).help("Add to the deletion queue, to delete later")
        let forever = Button("Delete Immediately…", systemImage: "trash.slash") { search.ask(selected, .delete) }.disabled(selected.isEmpty || search.working).help("Delete Immediately…")
        return HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 1) {
                Text(selected.isEmpty ? Format.count(all.count, "item") : String(localized: "\(Format.count(selected.count, "item")) selected")).font(.callout).foregroundStyle(.secondary)
                Text(Format.size(total)).font(.title2.weight(.bold)).fontDesign(.rounded).monospacedDigit().contentTransition(.numericText()).rolling(total)
            }.lineLimit(1).fixedSize().accessibilityElement(children: .combine)
            if kind == .goal {
                ProgressView(value: min(1, Double(size) / Double(target))).progressViewStyle(.linear).tint(size >= target ? .green : .accentColor).frame(minWidth: 40, maxWidth: 160).accessibilityLabel("Goal").animation(.snappy, value: size)
            }
            Spacer(minLength: 0)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { select; queue; forever }.labelStyle(.titleOnly).buttonBorderShape(.capsule).fixedSize()
                HStack(spacing: 8) { select.labelStyle(.titleOnly).buttonBorderShape(.capsule); Group { queue; forever }.labelStyle(.iconOnly).buttonBorderShape(.circle) }.fixedSize()
                HStack(spacing: 8) { select; queue; forever }.labelStyle(.iconOnly).buttonBorderShape(.circle).fixedSize()
                Menu("More Options…", systemImage: "ellipsis") { select; queue; forever }.labelStyle(.iconOnly).menuIndicator(.hidden).buttonBorderShape(.circle).fixedSize()
            }.buttonStyle(.glass).controlSize(.large).layoutPriority(-1)
            Button { search.ask(selected, .trash) } label: {
                Label(kind == .uninstaller ? String(localized: "Uninstall…") : selected.contains { $0.action != .trash } ? String(localized: "Delete…") : String(localized: "Move to Trash…"), systemImage: "trash").fontWeight(.semibold)
            }.buttonStyle(.glassProminent).buttonBorderShape(.capsule).controlSize(.large).fixedSize().disabled(selected.isEmpty || search.working)
        }
        .padding(.leading, 24).padding(.trailing, 14).padding(.vertical, 10).glassEffect(.regular, in: .capsule)
    }

    @ViewBuilder private func row(_ item: CleanupItem) -> some View {
        // A single file needs no list of files.
        let more = item.files.count > 1 || item.files.first.map { $0.path != item.id } == true, open = expanded.contains(item.id)
        HStack(spacing: 4) {
            Button { if open { expanded.remove(item.id) } else { expanded.insert(item.id) } } label: {
                Image(systemName: "chevron.forward").font(.caption.weight(.semibold)).foregroundStyle(.secondary).rotationEffect(.degrees(open ? (direction == .rightToLeft ? -90 : 90) : 0)).frame(width: 16, height: 24).contentShape(.rect)
            }.buttonStyle(.plain).accessibilityLabel("Show Files").accessibilityAddTraits(open ? .isSelected : []).opacity(more ? 1 : 0).disabled(!more).accessibilityHidden(!more)
            label(item)
        }.contentShape(.rect).contextMenu { menu(item) }
        if more, open {
            ForEach(item.files) { file in
                HStack(spacing: 8) {
                    if search.chosen.contains(item.id) { check(file.path, !search.kept.contains(file.path)) { if $0 { search.kept.remove(file.path) } else { search.kept.insert(file.path) } } }
                    Image(nsImage: Icons.image(path: file.path, folder: file.folder)).resizable().frame(width: 16, height: 16)
                    Text((file.path as NSString).abbreviatingWithTildeInPath).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 8)
                    Text(Format.size(file.size)).foregroundStyle(.secondary).monospacedDigit()
                }.padding(.leading, 48).padding(.vertical, 4).help(file.path).contentShape(.rect).contextMenu { reveal(file.path) }
            }
        }
        Divider().padding(.leading, 48)
    }

    private func label(_ item: CleanupItem) -> some View {
        HStack(spacing: 10) {
            check(item.title, search.chosen.contains(item.id)) { if $0 { search.chosen.insert(item.id) } else { search.chosen.remove(item.id) } }
            if let icon = item.icon { Image(nsImage: Icons.image(path: icon, folder: item.files.first?.folder ?? true)).resizable().frame(width: 26, height: 26) }
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(item.title).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    // The last section always holds what needs a look.
                    if kind.sections.count > 1, item.section == kind.sections.count - 1 { Text(kind.sections[item.section]).font(.caption).foregroundStyle(.orange).lineLimit(1).fixedSize() }
                    if CleanupSearch.isQueued(item) { Image(systemName: "text.badge.minus").font(.caption).foregroundStyle(.secondary).help("In the deletion queue").accessibilityLabel("In the deletion queue") }
                }
                if !item.detail.isEmpty { Text(item.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
                if !item.note.isEmpty { Text(item.note).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 8)
            if item.date > 0 { Text(Format.date(item.date)).font(.caption).foregroundStyle(.secondary).help(item.byAdded ? String(localized: "Date added") : kind == .uninstaller || kind == .installers ? String(localized: "Last used") : String(localized: "Last change")) }
            Text(Format.size(item.size)).monospacedDigit().frame(minWidth: 70, alignment: .trailing)
        }.padding(.vertical, 5).contentShape(.rect).onTapGesture { toggle(item) }
            .opacity(!item.files.isEmpty && item.files.allSatisfy { DeletionQueue.shared.isDeleting($0.path) } ? 0.4 : 1)
    }

    private func toggle(_ item: CleanupItem) { if search.chosen.remove(item.id) == nil { search.chosen.insert(item.id) } }

    // Acts on the whole selection when the item is part of it, like in Finder.
    @ViewBuilder private func menu(_ item: CleanupItem) -> some View {
        let items = search.chosen.contains(item.id) ? search.selected : [item]
        if let file = item.files.first { reveal(file.path); Divider() }
        if item.action == .trash { Button("Move to Trash…") { search.ask(items, .trash) } }
        Button("Delete Immediately…") { search.ask(items, .delete) }
        if item.action == .trash { Button("Add to Deletion Queue") { search.addToQueue(items) }.disabled(items.allSatisfy(CleanupSearch.isQueued)) }
    }

    private func check(_ title: String, _ value: Bool, _ set: @escaping (Bool) -> Void) -> some View {
        Toggle(title, isOn: Binding(get: { value }, set: set)).labelsHidden().toggleStyle(.checkbox)
    }

    private func reveal(_ path: String) -> some View {
        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
    }
}

// The start of Free Up Space: a rough goal and what it means for the disk.
struct GoalView: View {
    @Binding var goal: Int
    let text: String
    let button: String
    let start: () -> Void
    @State private var space = Volumes.space("/")

    var body: some View {
        ScrollView {
            VStack(spacing: 26) {
                VStack(spacing: 6) {
                    Text("Free Up Space").font(.largeTitle.bold())
                    Text(text).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 420)
                }
                VStack(spacing: 22) {
                    VStack(spacing: 0) {
                        Text("Free up about").foregroundStyle(.secondary)
                        Text(amount).monospacedDigit().contentTransition(.numericText(value: Double(step))).rolling(step, room: 40)
                    }.accessibilityElement(children: .combine)
                    if let space, space.total > 0 { disk(space) }
                    slider
                }.padding(28).glassEffect(.regular, in: .rect(cornerRadius: 28))
                Button(action: start) {
                    Label(button, systemImage: "sparkle.magnifyingglass").font(.title3.weight(.semibold)).padding(.horizontal, 22).padding(.vertical, 5)
                }.buttonStyle(.glassProminent).buttonBorderShape(.capsule).controlSize(.extraLarge).keyboardShortcut(.defaultAction)
            }
            .frame(maxWidth: 540).padding(24).frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.center, for: .alignment).scrollBounceBehavior(.basedOnSize)
        .onChange(of: DeletionQueue.shared.revision) { space = Volumes.space("/") }
    }

    private var step: Int { Goal.nearest(goal) }

    // The number is large and its unit small, in the order of the language.
    private var amount: AttributedString {
        var result = Goal.bytes(step).formatted(Localization.shared.state.sizes.attributed)
        for run in result.runs {
            let unit = if case .unit = run.byteCount { true } else { false }
            result[run.range].font = .system(size: unit ? 27 : 64, weight: unit ? .semibold : .bold, design: .rounded)
            if unit { result[run.range].foregroundColor = .secondary }
        }
        return result
    }

    private func disk(_ space: VolumeSpace) -> some View {
        let used = space.total - space.free, part = min(Goal.bytes(step), used)
        return VStack(spacing: 8) {
            GeometryReader { area in
                let unit = max(0, area.size.width - 4) / Double(space.total)
                HStack(spacing: 2) {
                    Rectangle().fill(Color.gray).frame(width: Double(used - part) * unit)
                    Rectangle().fill(Color.accentColor.gradient).frame(width: Double(part) * unit)
                    Rectangle().fill(Color.gray.opacity(0.25))
                }.clipShape(.capsule).animation(.snappy, value: step)
            }.frame(height: 18).accessibilityHidden(true)
            HStack(spacing: 16) {
                key(.gray, "Stays")
                key(.accentColor, "Your goal")
                Spacer(minLength: 0)
                Text("\(Format.size(space.free)) free → about \(Format.size(space.free + part))").monospacedDigit().foregroundStyle(.secondary).contentTransition(.numericText(value: Double(step))).animation(.snappy, value: step)
            }.font(.callout).lineLimit(1)
        }
    }

    private func key(_ color: Color, _ title: LocalizedStringKey) -> some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 9, height: 9)
            Text(title)
        }
    }

    private var slider: some View {
        let last = Goal.steps.count - 1
        return VStack(spacing: 6) {
            Slider(value: Binding(get: { Double(Goal.steps.firstIndex(of: step)!) }, set: { goal = Goal.steps[min(max(Int($0.rounded()), 0), last)] }), in: 0...Double(last), step: 1) { Text("Goal") }
                .labelsHidden().controlSize(.large).accessibilityValue(Format.size(Goal.bytes(step)))
            GeometryReader { area in
                ForEach(Goal.marks, id: \.self) { mark in
                    Text(mark, format: .number.locale(Localization.shared.state.sizes.locale)).font(.caption).monospacedDigit().foregroundStyle(mark == step ? .primary : .secondary)
                        .position(x: 12 + (area.size.width - 24) * Double(Goal.steps.firstIndex(of: mark)!) / Double(last), y: 7)
                }
            }.frame(height: 14).accessibilityHidden(true)
        }
    }
}
