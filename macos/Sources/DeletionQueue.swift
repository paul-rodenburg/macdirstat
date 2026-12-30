import AppKit
import SwiftUI

// Deletes items one after another in the background, with progress in DeletionBar.
// Items for review are apart from that, in the sidebar's Deletion Queue, until the person starts them.
@MainActor @Observable
final class DeletionQueue {
    static let shared = DeletionQueue()

    enum State: Equatable { case review, waiting, running, done, stopped, failed(String) }

    struct Item: Identifiable {
        let id: Int
        let path: String
        let name: String
        let folder: Bool
        let size: Int64
        // Files and folders, to show how far the deletion is.
        let count: Int
        let identity: DeletionJob.Identity?
        // Came from the review list, and returns there when the deletion is stopped.
        let reviewed: Bool
        var mode: DeletionJob.Mode
        var state: State
        // Moving to the Trash is a single step, however much is inside.
        var steps: Int { mode == .delete ? count : 1 }
    }

    struct Request {
        let path: String
        let folder: Bool
        let size: Int64
        let count: Int
    }

    private(set) var items: [Item] = []
    private(set) var current: Item?
    // Files and folders removed from the current item, and from everything since the queue last was empty.
    private(set) var removed = 0
    private(set) var finished = 0
    private(set) var total = 0
    // Lists refresh their marks when this changes.
    private(set) var revision = 0
    // Failures that nobody has looked at yet.
    var unseen = 0

    // What deleting everything in the review list frees, or nil while that is being measured.
    private(set) var reclaim: Reclaim.Result?
    @ObservationIgnored private var measured: [String] = []
    @ObservationIgnored private var measuring: Task<Void, Never>?

    @ObservationIgnored private var active = Set<String>()
    @ObservationIgnored private var held = Set<String>()
    @ObservationIgnored private var parents = Set<String>()
    @ObservationIgnored private var job: DeletionJob?
    @ObservationIgnored private var next = 0
    @ObservationIgnored private var gone = [String]()
    @ObservationIgnored private var changed = Set<String>()
    @ObservationIgnored private var delivered = Date.distantPast
    @ObservationIgnored private var pause = 1.0
    @ObservationIgnored private var activity: NSObjectProtocol?

    var running: Bool { current != nil }
    var review: [Item] { items.filter { $0.state == .review } }
    var pending: [Item] { items.filter { $0.state == .waiting || $0.state == .running } }
    var results: [Item] { items.filter { ![.review, .waiting, .running].contains($0.state) } }
    var fraction: Double? {
        // Moving to the Trash is one step, so only a longer list has progress to show.
        guard let current, total > 0, current.mode == .delete || total > 1 else { return nil }
        return min(1, Double(finished + min(removed, current.steps)) / Double(total))
    }

    // MARK: Lookup

    private static func covered(_ path: String, by paths: Set<String>) -> Bool {
        guard !paths.isEmpty else { return false }
        var path = path
        while path.count > 1 {
            if paths.contains(path) { return true }
            path = (path as NSString).deletingLastPathComponent
        }
        return false
    }

    // True for an item that is waiting or being deleted, and for everything inside it.
    func isDeleting(_ path: String) -> Bool { Self.covered(path, by: active) }
    func isInReview(_ path: String) -> Bool { Self.covered(path, by: held) }
    // Moving or changing a folder would disturb a deletion inside it.
    func containsDeletion(_ path: String) -> Bool { parents.contains(path) }

    private func updated() {
        // The Trash folder itself stays, so it isn't marked as being deleted.
        active = Set(pending.filter { $0.mode != .emptyTrash }.map(\.path))
        held = Set(review.map(\.path))
        parents = []
        for path in active {
            var parent = (path as NSString).deletingLastPathComponent
            while parent.count > 1, parents.insert(parent).inserted { parent = (parent as NSString).deletingLastPathComponent }
        }
        revision += 1
        measure()
    }

    // Files can share storage with each other and with files outside the list, so the sizes don’t simply add up.
    private func measure() {
        let paths = review.map(\.path)
        guard paths != measured else { return }
        measured = paths
        measuring?.cancel()
        reclaim = nil
        guard !paths.isEmpty else { return }
        let maps = Router.shared.sharedBlocks(outside: paths)
        measuring = Task {
            let work = Task.detached(priority: .userInitiated) { Reclaim.measure(paths, outside: Reclaim.Outside(maps), isCancelled: { Task.isCancelled }) }
            let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            if !Task.isCancelled { reclaim = result }
        }
    }

    // MARK: Changes

    func add(_ requests: [Request], _ mode: DeletionJob.Mode, review: Bool = false) {
        let fresh = requests.filter { !isDeleting($0.path) && !(review && isInReview($0.path)) }
        guard !fresh.isEmpty else { return }
        // A folder replaces the items inside it that were waiting for review.
        let paths = Set(fresh.map(\.path))
        items.removeAll { $0.state == .review && Self.covered($0.path, by: paths) }
        for request in fresh {
            next += 1
            items.append(Item(id: next, path: request.path, name: (request.path as NSString).lastPathComponent, folder: request.folder, size: request.size,
                              count: request.count, identity: DeletionJob.Identity(request.path), reviewed: review, mode: mode, state: review ? .review : .waiting))
            if !review { total += items.last!.steps }
        }
        updated()
        start()
    }

    func emptyTrash() {
        guard !items.contains(where: { $0.mode == .emptyTrash && ($0.state == .waiting || $0.state == .running) }) else { return }
        next += 1
        items.append(Item(id: next, path: NSHomeDirectory() + "/.Trash", name: String(localized: "Trash"), folder: true, size: 0, count: 1, identity: nil, reviewed: false, mode: .emptyTrash, state: .waiting))
        total += 1
        updated()
        start()
    }

    // Starts the reviewed items after a last confirmation in the queue.
    func startReview(_ mode: DeletionJob.Mode) {
        for index in items.indices where items[index].state == .review {
            items[index].mode = mode
            items[index].state = .waiting
            total += items[index].steps
        }
        updated()
        start()
    }

    // Takes an item that hasn't started out of the list. Nothing happens to the file.
    func remove(_ ids: Set<Int>) {
        for item in items where ids.contains(item.id) && item.state == .waiting { total -= item.steps }
        items.removeAll { ids.contains($0.id) && $0.state != .running }
        updated()
    }

    func clearResults() {
        items.removeAll { ![.review, .waiting, .running].contains($0.state) }
        unseen = 0
    }

    // Ends the current deletion and leaves the others alone.
    func stop() {
        for index in items.indices where items[index].state == .waiting {
            total -= items[index].steps
            items[index].state = items[index].reviewed ? .review : .stopped
        }
        job?.cancel()
        updated()
    }

    // MARK: Work

    private func start() {
        // The activity lasts from here until the last item, so there is never a second worker.
        guard activity == nil, items.contains(where: { $0.state == .waiting }) else { return }
        activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Deleting files")
        Task {
            while let index = items.firstIndex(where: { $0.state == .waiting }) {
                items[index].state = .running
                await run(items[index])
            }
            current = nil
            (removed, finished, total) = (0, 0, 0)
            // Failures stay until somebody has seen them.
            if unseen == 0 { clearResults() }
            deliver()
            activity.map(ProcessInfo.processInfo.endActivity)
            activity = nil
            // The last window was closed while the deletion went on.
            if !NSApp.isHidden, !Router.shared.hasWindows, !NSApp.windows.contains(where: { $0.isVisible && $0.canBecomeMain }) { NSApp.terminate(nil) }
        }
    }

    private func run(_ item: Item) async {
        let job = DeletionJob(item.path, item.mode, item.identity)
        self.job = job
        removed = 0
        current = item
        let poll = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(120))
                let value = job.removed
                if !Task.isCancelled, value != removed { removed = value }
            }
        }
        // A deletion can take minutes, so it gets a thread outside Swift's shared pool.
        let outcome = await withCheckedContinuation { result in
            DispatchQueue.global(qos: .userInitiated).async { result.resume(returning: job.run()) }
        }
        poll.cancel()
        self.job = nil
        finished += item.steps
        removed = 0
        if let index = items.firstIndex(where: { $0.id == item.id }) {
            switch outcome {
            case .done: items[index].state = .done
            case .stopped: items[index].state = .stopped
            case .failed(let message): items[index].state = .failed(message); unseen += 1
            }
        }
        if item.mode != .emptyTrash { if Cleanup.exists(item.path) { changed.insert(item.path) } else { gone.append(item.path) } }
        if item.mode != .delete { changed.insert(NSHomeDirectory() + "/.Trash") }
        if Date().timeIntervalSince(delivered) > pause { deliver(last: false) }
    }

    // Recalculating a scan of a whole disk takes a moment, so many small deletions are combined.
    private func deliver(last: Bool = true) {
        updated()
        let start = Date(), paths = last ? changed : []
        Router.shared.deleted(gone, changed: paths)
        gone = []
        if last { changed = [] }
        pause = max(1, Date().timeIntervalSince(start) * 10)
        delivered = Date()
    }
}

// Stays visible in every view while something is being deleted.
struct DeletionBar: View {
    private let queue = DeletionQueue.shared
    @State private var details = false

    var body: some View {
        if queue.running || queue.unseen > 0 {
            HStack(spacing: 12) {
                if let item = queue.current {
                    Image(systemName: "trash").foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text(DeletionText.title(item)).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text(DeletionText.progress(queue)).foregroundStyle(.secondary).monospacedDigit().lineLimit(1).layoutPriority(1)
                        }
                        ProgressView(value: queue.fraction).progressViewStyle(.linear)
                    }
                    if queue.pending.count + queue.results.count > 1 { detailsButton }
                    if item.mode == .delete || queue.pending.count > 1 { Button("Stop") { queue.stop() } }
                } else {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text("Some items couldn’t be deleted.")
                    Spacer()
                    detailsButton
                    Button("Dismiss", systemImage: "xmark") { queue.clearResults() }.labelStyle(.iconOnly).buttonStyle(.borderless)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .floatingControls()
            .padding(.horizontal, 10).padding(.bottom, 10)
        }
    }

    private var detailsButton: some View {
        Button("Show Details") { details.toggle() }.popover(isPresented: $details, arrowEdge: .top) {
            List {
                ForEach(queue.pending) { DeletionRow(item: $0) }
                ForEach(queue.results.reversed()) { DeletionRow(item: $0) }
            }.scrollContentBackground(.hidden).frame(width: 420, height: min(320, CGFloat(queue.pending.count + queue.results.count) * 56 + 24))
                .modifier(LanguageEnvironment())
        }
    }
}

@MainActor
enum DeletionText {
    static func title(_ item: DeletionQueue.Item) -> String {
        switch item.mode {
        case .trash: String(localized: "Moving “\(item.name)” to the Trash")
        case .delete: String(localized: "Deleting “\(item.name)”")
        case .emptyTrash: String(localized: "Emptying the Trash")
        }
    }

    static func progress(_ queue: DeletionQueue) -> String {
        guard let item = queue.current else { return "" }
        var parts = [String]()
        if item.mode == .delete, item.count > 1 { parts.append(String(localized: "\(min(queue.removed, item.count).formatted()) of \(item.count.formatted()) items")) }
        let waiting = queue.pending.count - 1
        if waiting > 0 { parts.append(String(localized: "\(waiting.formatted()) waiting")) }
        return parts.joined(separator: " · ")
    }
}

// Items that are only deleted after the person starts them.
struct DeletionQueueView: View {
    private let queue = DeletionQueue.shared
    @AppStorage("queueDeletes") private var deletes = false
    @State private var selection = Set<Int>()

    var body: some View {
        let review = queue.review
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(Format.count(review.count, "item") + " · " + Format.size(review.reduce(0) { $0 + $1.size })).foregroundStyle(.secondary)
                    if let result = queue.reclaim {
                        Text("Frees \(Format.size(result.freed))").fontWeight(.medium)
                            .help(shared(result) ?? String(localized: "These items don’t share storage with other files."))
                    } else { Text("Measuring what this frees…").foregroundStyle(.secondary) }
                }.monospacedDigit()
                Spacer()
                Picker("When started", selection: $deletes) {
                    Text("Move to Trash").tag(false)
                    Text("Delete Immediately").tag(true)
                }.fixedSize()
                Button("Remove from Queue") { queue.remove(selection); selection = [] }
                    .disabled(!review.contains { selection.contains($0.id) })
                Button("Start Deletion…") { start(review) }.buttonStyle(.glassProminent)
            }.padding(.horizontal, 16).padding(.vertical, 8)
            if let result = queue.reclaim, let text = shared(result) {
                Label(text, systemImage: "square.on.square").font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.bottom, 8)
            }
            List(review, selection: $selection) { DeletionRow(item: $0) }
                .scrollContentBackground(.hidden)
                .contextMenu(forSelectionType: Int.self) { ids in
                    Button("Show in Finder") { reveal(ids) }
                    Button("Remove from Queue") { queue.remove(ids) }
                }
                .onDeleteCommand { queue.remove(selection); selection = [] }
        }
    }

    // Explains a clear difference between the size and the space that comes free.
    private func shared(_ result: Reclaim.Result) -> String? {
        guard result.kept > max(1_000_000, result.used / 100) else { return nil }
        return String(localized: "\(Format.size(result.kept)) stays in use, because copies outside this queue or snapshots need the same storage.")
    }

    private func reveal(_ ids: Set<Int>) {
        NSWorkspace.shared.activateFileViewerSelecting(queue.items.filter { ids.contains($0.id) && Cleanup.exists($0.path) }.map { URL(fileURLWithPath: $0.path) })
    }

    private func start(_ items: [DeletionQueue.Item]) {
        let size = Format.size(items.reduce(0) { $0 + $1.size })
        let names = items.prefix(5).map { "• " + $0.name }.joined(separator: "\n") + (items.count > 5 ? "\n" + String(localized: "And \(items.count - 5) more.") : "")
        let summary = String(localized: "Total: \(Format.count(items.count, "item")), \(size).") + (queue.reclaim.map { " " + String(localized: "Frees \(Format.size($0.freed)).") } ?? "")
            + (deletes ? "" : String(localized: " The space becomes available when you empty the Trash."))
        guard Session.confirm(deletes ? String(localized: "Delete Immediately?") : String(localized: "Move to Trash?"),
                              summary + (deletes ? String(localized: " You can’t undo this.") : "") + "\n\n" + names,
                              deletes ? String(localized: "Delete") : String(localized: "Move to Trash"), critical: deletes) else { return }
        queue.startReview(deletes ? .delete : .trash)
    }
}

struct DeletionRow: View {
    let item: DeletionQueue.Item
    private var queue: DeletionQueue { .shared }

    var body: some View {
        HStack(spacing: 10) {
            Image(nsImage: item.mode == .emptyTrash ? NSImage(systemSymbolName: "trash", accessibilityDescription: nil)! : Icons.image(path: item.path, folder: item.folder)).resizable().scaledToFit().frame(width: 20, height: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name).lineLimit(1).truncationMode(.middle)
                switch item.state {
                case .running:
                    ProgressView(value: item.mode == .delete && item.count > 1 ? min(1, Double(queue.removed) / Double(item.count)) : nil).progressViewStyle(.linear)
                    Text(DeletionText.progress(queue)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                case .failed(let message): Text(message).font(.caption).foregroundStyle(.red).lineLimit(3).textSelection(.enabled)
                default: Text((item.path as NSString).deletingLastPathComponent).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
            }
            Spacer(minLength: 8)
            if item.size > 0 { Text(Format.size(item.size)).monospacedDigit().foregroundStyle(.secondary) }
            switch item.state {
            case .review, .waiting: Button("Remove from Queue", systemImage: "xmark.circle.fill") { queue.remove([item.id]) }.labelStyle(.iconOnly).buttonStyle(.borderless).help("Remove from Queue")
            case .running: EmptyView()
            case .done: Label(item.mode == .delete ? String(localized: "Deleted") : item.mode == .trash ? String(localized: "Moved to Trash") : String(localized: "Emptied"), systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            case .stopped: Label("Stopped", systemImage: "stop.circle").foregroundStyle(.secondary)
            case .failed: Label("Failed", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
        }.padding(.vertical, 3).tag(item.id)
    }
}
