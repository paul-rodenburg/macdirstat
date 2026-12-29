import SwiftUI

struct Location: Identifiable {
    let path: String
    let name: String
    let icon: NSImage
    var space: VolumeSpace?
    var id: String { path }

    @MainActor static func volumes() -> [Location] {
        let keys: [URLResourceKey] = [.volumeNameKey, .volumeIsBrowsableKey]
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
        return urls.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.volumeIsBrowsable == true, let space = Volumes.space(url.path), space.total > 0 else { return nil }
            return Location(path: url.path, name: values.volumeName ?? url.lastPathComponent, icon: NSWorkspace.shared.icon(forFile: url.path), space: space)
        }
    }

    @MainActor static func folders() -> [Location] {
        let home = NSHomeDirectory()
        return [home, home + "/Downloads", home + "/Documents", home + "/Library", "/Applications"].filter(Cleanup.exists).map {
            Location(path: $0, name: $0 == home ? "Home" : FileManager.default.displayName(atPath: $0), icon: NSWorkspace.shared.icon(forFile: $0))
        }
    }
}

struct StartView: View {
    let session: Session
    @State private var volumes = Location.volumes()
    @State private var folders = Location.folders()
    @State private var chosen: Set<String> = []
    @State private var added: [Location] = []
    private let mounts = NSWorkspace.shared.notificationCenter

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                VStack(spacing: 6) {
                    Text("What’s using your storage?").font(.largeTitle.bold())
                    Text("Choose disks or folders to scan. You can also drop a folder here.").foregroundStyle(.secondary)
                }
                section("Disks", volumes)
                section("Folders", folders + added)
                HStack(spacing: 12) {
                    Button("Choose Folder…", action: choose)
                    Button("Open Report…") { session.chooseReport() }
                    Spacer()
                    Button(chosen.count > 1 ? "Scan \(chosen.count) Locations" : "Scan") { start() }
                        .buttonStyle(.glassProminent).keyboardShortcut(.defaultAction).disabled(chosen.isEmpty)
                }.controlSize(.large)
                if !DiskAccess.isGranted {
                    HStack(spacing: 10) {
                        Image(systemName: "lock.fill").foregroundStyle(.secondary)
                        Text("Without Full Disk Access, macOS hides some folders and may ask for permission during a scan.").font(.callout).foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        Button("Open Settings…", action: DiskAccess.openSettings)
                    }
                }
            }
            .frame(maxWidth: 600).padding(.vertical, 36).padding(.horizontal, 24).frame(maxWidth: .infinity)
        }
        .onAppear { if chosen.isEmpty, let first = volumes.first { chosen = [first.path] } }
        .onReceive(mounts.publisher(for: NSWorkspace.didMountNotification)) { _ in volumes = Location.volumes() }
        .onReceive(mounts.publisher(for: NSWorkspace.didUnmountNotification)) { _ in
            volumes = Location.volumes()
            chosen.formIntersection((volumes + folders + added).map(\.path))
        }
    }

    private func section(_ title: String, _ items: [Location]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline).padding(.leading, 6)
            VStack(spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    if index > 0 { Divider().padding(.leading, 82) }
                    LocationRow(item: item, chosen: Binding(get: { chosen.contains(item.path) }, set: { if $0 { chosen.insert(item.path) } else { chosen.remove(item.path) } })) {
                        session.scan([item.path])
                    }
                }
            }
            .background(.quinary, in: .rect(cornerRadius: 16))
        }
    }

    private func start() {
        // Keep the order of the list.
        session.scan((volumes + folders + added).map(\.path).filter(chosen.contains))
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.showsHiddenFiles = true
        panel.prompt = "Add"
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            let path = url.path
            if !(volumes + folders + added).contains(where: { $0.path == path }) {
                added.append(Location(path: path, name: FileManager.default.displayName(atPath: path), icon: NSWorkspace.shared.icon(forFile: path)))
            }
        }
        chosen = Set(panel.urls.map(\.path))
    }
}

private struct LocationRow: View {
    let item: Location
    @Binding var chosen: Bool
    let scan: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 12) {
            Toggle(item.name, isOn: $chosen).toggleStyle(.checkbox).labelsHidden()
            Image(nsImage: item.icon).resizable().frame(width: item.space == nil ? 26 : 38, height: item.space == nil ? 26 : 38).frame(width: 38)
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(item.name).fontWeight(.medium)
                    Spacer()
                    if let space = item.space {
                        Text("\(Format.size(space.free)) free of \(Format.size(space.total))").font(.callout).foregroundStyle(.secondary).monospacedDigit()
                    }
                }
                if let space = item.space {
                    let used = Double(space.total - space.free) / Double(space.total)
                    ProgressView(value: used).tint(used > 0.9 ? .red : .accentColor).accessibilityLabel("Used space")
                }
            }
            Button("Scan", systemImage: "arrow.right.circle.fill", action: scan).labelStyle(.iconOnly).buttonStyle(.borderless).font(.title3)
                .opacity(hovering ? 1 : 0).help("Scan \(item.name)")
        }
        .padding(.horizontal, 14).padding(.vertical, item.space == nil ? 7 : 11)
        .contentShape(.rect)
        .onTapGesture { chosen.toggle() }
        .onHover { hovering = $0 }
        .help(item.path)
    }
}

struct ScanView: View {
    let session: Session

    var body: some View {
        let progress = session.progress
        VStack(spacing: 20) {
            VStack(spacing: 4) {
                Text(Format.size(progress.bytes)).font(.system(size: 44, weight: .semibold, design: .rounded)).monospacedDigit().contentTransition(.numericText())
                Text("\(Format.count(progress.files, "file")) in \(Format.count(progress.folders, "folder"))").foregroundStyle(.secondary).monospacedDigit()
            }
            if let expected = session.expected, expected > 0 {
                ProgressView(value: min(1, Double(progress.bytes) / Double(expected)))
            } else { ProgressView().progressViewStyle(.linear) }
            Text(session.paused ? "Paused" : progress.path).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            let branches = progress.branches.filter { $0.bytes > 0 }.sorted { $0.bytes > $1.bytes }.prefix(7)
            if let largest = branches.first?.bytes {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 9) {
                    ForEach(Array(branches)) { branch in
                        GridRow {
                            Text(branch.name).lineLimit(1).truncationMode(.middle).frame(width: 150, alignment: .leading)
                            GeometryReader { box in
                                Capsule().fill(branch.pending > 0 ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                                    .frame(width: max(6, box.size.width * Double(branch.bytes) / Double(largest)))
                            }.frame(height: 8)
                            Text(Format.size(branch.bytes)).monospacedDigit().foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                        }
                    }
                }.animation(.smooth, value: branches.map(\.bytes))
            }
            HStack(spacing: 12) {
                Button("Cancel", role: .cancel) { session.discard() }.keyboardShortcut(.cancelAction)
                Button(session.paused ? "Resume" : "Pause") { session.pause() }
                Button("Stop and Show Results") { session.stop() }
            }.controlSize(.large).padding(.top, 4)
        }
        .padding(32).frame(width: 540).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
