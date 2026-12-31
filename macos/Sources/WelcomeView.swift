import SwiftUI

// What a window shows by itself: the welcome sheet the first time, and what is new after a large update.
enum Introduction: Equatable {
    case welcome, news(since: String)
    var since: String { if case .news(let version) = self { version } else { "" } }

    // Reserves the introduction before another window can ask for it.
    @MainActor static func claim(_ version: String, in defaults: UserDefaults = .standard) -> Introduction? {
        // Versions before 1.2 didn't save this.
        let seen = defaults.string(forKey: "introducedVersion") ?? "1.1"
        if News.older(seen, version) || defaults.string(forKey: "introducedVersion") == nil { defaults.set(version, forKey: "introducedVersion") }
        guard defaults.bool(forKey: "hasSeenWelcome") else {
            defaults.set(true, forKey: "hasSeenWelcome")
            return .welcome
        }
        return News.large(from: seen, to: version) && !News.since(seen, upTo: version).isEmpty ? .news(since: seen) : nil
    }
}

// The introduction of each large update. Add one here when the first or second number of the version goes up.
struct News {
    struct Feature: Identifiable {
        let symbol: String, color: Color, title: LocalizedStringKey, text: LocalizedStringKey
        var id: String { symbol }
    }
    let version: String
    let features: [Feature]

    @MainActor static let all = [
        News(version: "1.2", features: [
            .init(symbol: "target", color: .blue, title: "Free Up Space", text: "MacDirStat looks for files that you won’t miss. You choose what to delete before anything happens."),
            .init(symbol: "app.badge.checkmark", color: .pink, title: "Uninstall Apps", text: "Remove an app together with its settings, caches and data in your Library folder."),
            .init(symbol: "hammer.fill", color: .orange, title: "Developer Cleanup", text: "Find build results, simulators, Docker images and downloaded packages that can be created again."),
            .init(symbol: "arrow.down.app.fill", color: .teal, title: "Old Downloads", text: "Find installers of apps that you already have, archives that are already unpacked and downloads that you no longer use."),
            .init(symbol: "questionmark.circle.fill", color: .indigo, title: "What Is This?", text: "See what known files and folders are for and whether you can safely delete them."),
            .init(symbol: "arrow.uturn.backward.circle.fill", color: .green, title: "Undo", text: "Put back items that you moved to the Trash."),
            .init(symbol: "lock.fill", color: .gray, title: "Protected folders", text: "MacDirStat never deletes, moves or changes anything in these folders."),
            .init(symbol: "bolt.fill", color: .yellow, title: "Faster Rescans", text: "Scanning the same location again only reads the folders that changed."),
        ]),
        News(version: "1.3", features: [
            .init(symbol: "command.circle.fill", color: .blue, title: "Command Palette", text: "Press ⌘K to find any command, setting, scan, folder or file."),
            .init(symbol: "rectangle.stack.fill", color: .teal, title: "Tabs", text: "Press ⌘T to keep several scans in one window."),
            .init(symbol: "photo.on.rectangle.angled", color: .pink, title: "Similar Photos", text: "Find photos that look nearly the same, such as bursts, edited versions and other sizes."),
            .init(symbol: "tag.fill", color: .orange, title: "Finder Tags", text: "See Finder tags in the lists, change them and search for them."),
            .init(symbol: "memorychip.fill", color: .indigo, title: "Less Memory", text: "Large scans use about a fifth less memory, and more scans stay open."),
            .init(symbol: "lock.shield.fill", color: .green, title: "Full Disk Access", text: "After this update, turn it on one last time. It then stays on after future updates."),
        ]),
    ]

    static func older(_ first: String, _ second: String) -> Bool { first.compare(second, options: .numeric) == .orderedAscending }

    // 1.1 to 1.2 and 1.2 to 2.0 are large, 1.1 to 1.1.1 isn't.
    static func large(from old: String, to new: String) -> Bool {
        func start(_ version: String) -> [Int] { (version.split(separator: ".").map { Int($0) ?? 0 } + [0, 0]).prefix(2).map { $0 } }
        return start(old).lexicographicallyPrecedes(start(new))
    }

    // Newest first, so nobody misses what came with a version they skipped.
    @MainActor static func since(_ old: String, upTo new: String) -> [News] { all.filter { large(from: old, to: $0.version) && !older(new, $0.version) }.reversed() }
}

struct FeatureRow: View {
    let symbol: String, color: Color, title: LocalizedStringKey, text: LocalizedStringKey

    var body: some View {
        HStack(spacing: 16) {
            Image(systemName: symbol)
                .font(.system(size: 28, weight: .medium)).foregroundStyle(color.gradient)
                .frame(width: 40).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                Text(text).foregroundStyle(.secondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }
}

struct NewsView: View {
    @Environment(\.dismiss) private var dismiss
    // Without a version it shows the last large update.
    var since: String?

    var body: some View {
        let news = since.map { News.since($0, upTo: News.all.last!.version) } ?? Array(News.all.suffix(1))
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 28) {
                    ForEach(news, id: \.version) { update in
                        VStack(spacing: 6) {
                            if update.version == news.first?.version { Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 88, height: 88).accessibilityHidden(true) }
                            Text("What’s New in MacDirStat \(update.version)")
                                .font(update.version == news.first?.version ? .largeTitle.bold() : .title2.bold()).multilineTextAlignment(.center)
                                .accessibilityAddTraits(.isHeader)
                        }
                        Grid(alignment: .topLeading, horizontalSpacing: 32, verticalSpacing: 22) {
                            ForEach(Array(stride(from: 0, to: update.features.count, by: 2)), id: \.self) { index in
                                GridRow {
                                    ForEach(update.features[index..<min(index + 2, update.features.count)]) { feature in
                                        FeatureRow(symbol: feature.symbol, color: feature.color, title: feature.title, text: feature.text)
                                            .frame(maxWidth: .infinity, alignment: .topLeading)
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 38).padding(.top, 26).padding(.bottom, 20)
            }
            .scrollBounceBehavior(.basedOnSize)

            Button { dismiss() } label: { Text("Continue").frame(minWidth: 160) }
                .controlSize(.extraLarge).glassButton(prominent: true).buttonBorderShape(.capsule).keyboardShortcut(.defaultAction)
                .padding(.top, 10).padding(.bottom, 24)
        }
        .frame(width: 740, height: min(640, (NSScreen.main?.visibleFrame.height ?? 740) - 100))
        .onExitCommand { dismiss() }
    }
}

struct WelcomeView: View {
    @Environment(\.dismiss) private var dismiss
    var firstLaunch = false

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 6) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable().frame(width: 88, height: 88).accessibilityHidden(true)
                    Text("Welcome to MacDirStat")
                        .font(.largeTitle.bold()).multilineTextAlignment(.center)
                        .accessibilityAddTraits(.isHeader)
                }
                .padding(.top, 22).padding(.bottom, 24)

                VStack(alignment: .leading, spacing: 18) {
                    FeatureRow(symbol: "internaldrive.fill", color: .blue, title: "New Scan",
                               text: "Choose a disk, a folder or cloud storage to see what’s taking up space.")
                    FeatureRow(symbol: "rectangle.3.group.fill", color: .teal, title: "Treemap",
                               text: "Larger blocks mean larger files. Double-click a block to zoom in.")
                    FeatureRow(symbol: "square.on.square.fill", color: .indigo, title: "Find Duplicates",
                               text: "Find identical files even when their names differ.")
                    FeatureRow(symbol: "arrow.left.arrow.right", color: .orange, title: "Compare Scans",
                               text: "See what grew, shrank, appeared or disappeared since an earlier scan of this location.")
                    FeatureRow(symbol: "trash.fill", color: .pink, title: "Deletion Queue",
                               text: "Review files and see how much space you could free before deleting them.")
                }
                .padding(.horizontal, 38).padding(.bottom, 20)
            }
            .scrollBounceBehavior(.basedOnSize)

            HStack(spacing: 16) {
                if !DiskAccess.shared.isGranted {
                    Button("Full Disk Access", systemImage: "lock.shield") {
                        dismiss()
                        DiskAccess.shared.showGuide()
                    }
                    .buttonStyle(.link)
                    .help("Full access lets MacDirStat read and change protected files. You can scan without it.")
                }
                Spacer()
                Button(firstLaunch ? "Get Started" : "Done", action: { dismiss() })
                    .controlSize(.large).glassButton(prominent: true).keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 30).padding(.top, 10).padding(.bottom, 22)
        }
        .frame(width: 500, height: min(590, (NSScreen.main?.visibleFrame.height ?? 700) - 100))
        .onExitCommand { dismiss() }
    }
}
