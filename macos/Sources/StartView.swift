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
            Location(path: $0, name: $0 == home ? String(localized: "Home") : FileManager.default.displayName(atPath: $0), icon: NSWorkspace.shared.icon(forFile: $0))
        }
    }
}

struct StartView: View {
    let session: Session
    @State private var volumes = Location.volumes()
    @State private var folders = Location.folders()
    @State private var cloud = CloudSection.folders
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
                section(String(localized: "Disks"), volumes)
                section(String(localized: "Folders"), folders + added)
                VStack(alignment: .leading, spacing: 8) {
                    Text("Cloud Storage").font(.headline).padding(.leading, 6)
                    VStack(spacing: 0) {
                        ForEach(cloud) { item in
                            row(item)
                            Divider().padding(.leading, 82)
                        }
                        CloudSection(session: session)
                    }.background(.quinary, in: .rect(cornerRadius: 16))
                }
                Button("Scan MTP Device…", systemImage: "cable.connector") { session.sheet = .device }
                HStack(spacing: 12) {
                    Button("Choose Folder…", action: choose)
                    Button("Open Report…") { session.chooseReport() }
                    Spacer()
                    Button(chosen.count > 1 ? String(localized: "Scan \(chosen.count) Locations") : String(localized: "Scan")) { start() }
                        .buttonStyle(.glassProminent).keyboardShortcut(.defaultAction).disabled(chosen.isEmpty)
                }.controlSize(.large)
                if !DiskAccess.shared.isGranted {
                    HStack(spacing: 10) {
                        Image(systemName: "lock.fill").foregroundStyle(.secondary)
                        Text("Without Full Disk Access, macOS hides some folders and may ask for permission during a scan.").font(.callout).foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        Button("Open Settings…", action: DiskAccess.shared.showGuide)
                    }
                }
            }
            .frame(maxWidth: 600).padding(.vertical, 36).padding(.horizontal, 24).frame(maxWidth: .infinity)
        }
        .onAppear { if chosen.isEmpty, let first = volumes.first { chosen = [first.path] } }
        .onReceive(mounts.publisher(for: NSWorkspace.didMountNotification)) { _ in volumes = Location.volumes() }
        .onReceive(mounts.publisher(for: NSWorkspace.didUnmountNotification)) { _ in
            volumes = Location.volumes()
            chosen.formIntersection((volumes + folders + added + cloud).map(\.path))
        }
    }

    private func section(_ title: String, _ items: [Location]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline).padding(.leading, 6)
            VStack(spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    if index > 0 { Divider().padding(.leading, 82) }
                    row(item)
                }
            }
            .background(.quinary, in: .rect(cornerRadius: 16))
        }
    }

    private func row(_ item: Location) -> some View {
        LocationRow(item: item, chosen: Binding(get: { chosen.contains(item.path) }, set: { if $0 { chosen.insert(item.path) } else { chosen.remove(item.path) } })) {
            session.scan([item.path])
        }
    }

    private func start() {
        // Keep the order of the list.
        session.scan((volumes + folders + added + cloud).map(\.path).filter(chosen.contains))
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.showsHiddenFiles = true
        panel.prompt = String(localized: "Add")
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            let path = url.path
            if !(volumes + folders + added + cloud).contains(where: { $0.path == path }) {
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
            Button("Scan", systemImage: "arrow.forward.circle.fill", action: scan).labelStyle(.iconOnly).buttonStyle(.borderless).font(.title3)
                .opacity(hovering ? 1 : 0).help("Scan \(item.name)")
        }
        .padding(.horizontal, 14).padding(.vertical, item.space == nil ? 7 : 11)
        .contentShape(.rect)
        .onTapGesture { chosen.toggle() }
        .onHover { hovering = $0 }
        .help(item.path)
    }
}

// Shows the progress above the files while a scan runs.
struct ScanBar: View {
    let session: Session

    var body: some View {
        let _ = session.revision
        let progress = session.progress
        let fraction = session.tree.flatMap { session.progress($0.root) } ?? 0
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(session.paused ? String(localized: "Paused") : String(localized: "Scanning")).fontWeight(.semibold)
                    Text(fraction, format: .percent.precision(.fractionLength(0))).foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Text("\(Format.count(progress.files, "file")) in \(Format.count(progress.folders, "folder"))").foregroundStyle(.secondary).lineLimit(1)
                }.monospacedDigit()
                ProgressView(value: fraction).tint(session.paused ? .secondary : .accentColor).animation(.smooth, value: fraction)
                    .accessibilityLabel("Scan progress")
                Text(progress.path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            HStack(spacing: 8) {
                Button(session.paused ? String(localized: "Resume") : String(localized: "Pause"), systemImage: session.paused ? "play.fill" : "pause.fill") { session.pause() }
                    .help(session.paused ? "Resume" : "Pause")
                Button("Stop and Show Results", systemImage: "stop.fill") { session.stop() }.help("Stop and keep what was found")
                Button("Cancel", systemImage: "xmark") { session.discard() }.keyboardShortcut(.cancelAction).help("Cancel the scan")
            }.labelStyle(.iconOnly).buttonStyle(.glass).buttonBorderShape(.circle).controlSize(.large)
        }
        .padding(.horizontal, 16).padding(.vertical, 11)
        .background(.quinary, in: .rect(cornerRadius: 16))
        .padding(.horizontal, 10).padding(.top, 8).padding(.bottom, 4)
    }
}

struct DevicePicker: View {
    let session: Session
    @Environment(\.dismiss) private var dismiss
    @State private var devices: [MTPDevice] = []
    @State private var searching = true
    @State private var error: String?
    @State private var request = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("MTP Devices", systemImage: "cable.connector").font(.title2.bold())
            Text("Connect your device by USB, unlock it and choose File Transfer. Scans are read-only and use file sizes.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if searching {
                ProgressView().frame(maxWidth: .infinity)
            } else if devices.isEmpty {
                Text(error ?? String(localized: "No MTP devices found."))
            } else {
                ScrollView {
                    ForEach(devices) { device in
                        HStack {
                            Text(device.name).lineLimit(2)
                            Spacer()
                            Button("Scan") { dismiss(); session.scan(device) }
                        }
                    }
                }.frame(height: min(200, CGFloat(devices.count) * 50))
            }
            HStack {
                Button("Refresh") { request += 1 }.disabled(searching)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(24).frame(width: 440)
        .task(id: request) {
            searching = true
            error = nil
            do { devices = try await Task.detached { try MTPDevice.discover() }.value }
            catch { devices = []; self.error = error.localizedDescription }
            searching = false
        }
    }
}
