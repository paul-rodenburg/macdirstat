import FinderSync

// Adds "Scan with MacDirStat" to the context menu of folders and disks in Finder.
@objc(FinderMenu)
final class FinderMenu: FIFinderSync {
    override init() {
        super.init()
        FIFinderSyncController.default().directoryURLs = [URL(fileURLWithPath: "/")]
    }

    // The selected folders, or the open folder if nothing is selected.
    private var folders: [URL] {
        let controller = FIFinderSyncController.default()
        let selected = controller.selectedItemURLs() ?? []
        return (selected.isEmpty ? [controller.targetedURL()].compactMap { $0 } : selected).filter(\.hasDirectoryPath)
    }

    override func menu(for kind: FIMenuKind) -> NSMenu? {
        guard kind != .toolbarItemMenu, !folders.isEmpty else { return nil }
        let menu = NSMenu()
        let item = NSMenuItem(title: NSLocalizedString("Scan with MacDirStat", comment: ""), action: #selector(scan), keyEquivalent: "")
        item.image = NSImage(systemSymbolName: "chart.pie", accessibilityDescription: nil)
        menu.addItem(item)
        return menu
    }

    @objc private func scan() {
        // The app contains this extension: MacDirStat.app/Contents/PlugIns/Finder.appex
        let app = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        NSWorkspace.shared.open(folders, withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
    }
}
