import SwiftUI

struct WelcomeView: View {
    @Environment(\.dismiss) private var dismiss
    var firstLaunch = false

    // Reserve the first presentation before another scan window can request it.
    @MainActor static func claimFirstLaunch(in defaults: UserDefaults = .standard) -> Bool {
        guard !defaults.bool(forKey: "hasSeenWelcome") else { return false }
        defaults.set(true, forKey: "hasSeenWelcome")
        return true
    }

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
                    feature("internaldrive.fill", .blue, "New Scan",
                            "Choose a disk, a folder or cloud storage to see what’s taking up space.")
                    feature("rectangle.3.group.fill", .teal, "Treemap",
                            "Larger blocks mean larger files. Double-click a block to zoom in.")
                    feature("square.on.square.fill", .indigo, "Find Duplicates",
                            "Find identical files even when their names differ.")
                    feature("arrow.left.arrow.right", .orange, "Compare Scans",
                            "See what grew, shrank, appeared or disappeared since an earlier scan of this location.")
                    feature("trash.fill", .pink, "Deletion Queue",
                            "Review files and see how much space you could free before deleting them.")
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
                    .controlSize(.large).buttonStyle(.glassProminent).keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 30).padding(.top, 10).padding(.bottom, 22)
        }
        .frame(width: 500, height: min(590, (NSScreen.main?.visibleFrame.height ?? 700) - 100))
        .onExitCommand { dismiss() }
    }

    private func feature(_ symbol: String, _ color: Color, _ title: LocalizedStringKey, _ detail: LocalizedStringKey) -> some View {
        HStack(spacing: 16) {
            Image(systemName: symbol)
                .font(.system(size: 28, weight: .medium)).foregroundStyle(color.gradient)
                .frame(width: 40).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                Text(detail).foregroundStyle(.secondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }
}
