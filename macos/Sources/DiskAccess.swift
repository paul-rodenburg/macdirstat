import AppKit
import SwiftUI

// Core Graphics reports window bounds from the top left of the primary screen.
// AppKit measures from its bottom left, including for displays above or to its left.
struct GuidePlacement {
    let frame: CGRect
    let onLeft: Bool

    static func settingsFrame(_ bounds: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(x: bounds.minX, y: primaryHeight - bounds.maxY, width: bounds.width, height: bounds.height)
    }

    // Core Graphics lists windows front to back. An Open sheet is often wider
    // than its parent but smaller in area, so the largest window can be behind it.
    static func frontWindow(in windows: [[String: Any]], pid: pid_t) -> CGRect? {
        for window in windows {
            guard window[kCGWindowOwnerPID as String] as? pid_t == pid,
                  let layer = window[kCGWindowLayer as String] as? Int, (0...NSWindow.Level.modalPanel.rawValue).contains(layer),
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds), frame.width > 400, frame.height > 300 else { continue }
            return frame
        }
        return nil
    }

    init(screen: CGRect, settings: CGRect?, height: CGFloat) {
        let area = screen.insetBy(dx: 10, dy: 10)
        let gap: CGFloat = 12
        let left = settings.map { $0.minX - gap - area.minX } ?? area.width
        let right = settings.map { area.maxX - $0.maxX - gap } ?? 0
        // Prefer a full-width guide. On smaller displays use the roomier side,
        // keeping the Open button on the right clear when the margins are equal.
        onLeft = left >= 310 || (right < 310 && left >= right)
        let width = min(area.width, min(380, max(256, onLeft ? left : right)))
        let h = min(height, area.height)
        let x = onLeft ? (settings?.minX ?? area.minX) - gap - width : (settings?.maxX ?? area.maxX) + gap
        let y = (settings?.midY ?? area.midY) - h / 2
        frame = CGRect(x: min(max(x, area.minX), area.maxX - width).rounded(),
                       y: min(max(y, area.minY), area.maxY - h).rounded(), width: width, height: h)
    }
}

@MainActor @Observable
final class DiskAccess: NSObject, NSWindowDelegate {
    static let shared = DiskAccess()
    private static let settingsID = "com.apple.systempreferences"
    // Apple retired the Full Disk Access deep link in macOS 27.3.
    private static var settingsURL: URL {
        if #available(macOS 27.3, *) {
            return URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension")!
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!
    }
    private(set) var isGranted = DiskAccess.check()
    private(set) var onLeft = true
    @ObservationIgnored private var panel: NSPanel?
    @ObservationIgnored private var tracking: Task<Void, Never>?
    @ObservationIgnored private var placedFrame: CGRect?
    @ObservationIgnored private var lastTarget: CGRect?

    private override init() {
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(refresh), name: NSApplication.didBecomeActiveNotification, object: nil)
    }

    // macOS has no public status API. Check whether the file opens without reading its contents.
    private static func check() -> Bool {
        let descriptor = open("/Library/Application Support/com.apple.TCC/TCC.db", O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        close(descriptor)
        return true
    }

    @objc private func refresh() { isGranted = Self.check() }

    func showGuide() {
        refresh()
        if panel == nil {
            let window = NSPanel(contentRect: .zero, styleMask: [.titled, .closable, .nonactivatingPanel, .fullSizeContentView],
                                 backing: .buffered, defer: false)
            window.title = "MacDirStat"
            window.titleVisibility = .hidden
            window.isReleasedWhenClosed = false
            window.hidesOnDeactivate = false
            window.level = .floating
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
            window.delegate = self
            let host = NSHostingView(rootView: DiskAccessGuide(access: self))
            host.sizingOptions = []
            window.contentView = host
            panel = window
        }
        placedFrame = nil
        position()
        panel?.orderFrontRegardless()
        NSWorkspace.shared.open(Self.settingsURL)
        tracking?.cancel()
        tracking = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled, let self, let panel = self.panel {
                let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
                let inSettings = front == Self.settingsID
                let relevant = inSettings || front == Bundle.main.bundleIdentifier
                // Don't float above unrelated apps when the user switches away.
                let level: NSWindow.Level = relevant ? .floating : .normal
                if panel.level != level { panel.level = level }
                if inSettings { self.position() }
                if relevant && tick % 2 == 0 { self.refresh() }
                tick += 1
                try? await Task.sleep(for: .milliseconds(inSettings || tick < 8 ? 300 : 750))
            }
        }
    }

    // Use only the Settings window's geometry. No screen contents or Accessibility access are needed.
    private func position() {
        guard let panel, let primary = NSScreen.screens.first else { return }
        let settings = Self.settingsBounds().map { GuidePlacement.settingsFrame($0, primaryHeight: primary.frame.height) }
        // Respect manual positioning unless a new window covers the guide.
        let covered = settings != lastTarget && settings?.intersects(panel.frame) == true
        lastTarget = settings
        if let placedFrame, placedFrame != panel.frame, !covered,
           NSScreen.screens.contains(where: { $0.visibleFrame.contains(panel.frame) }) { return }
        let screen = settings.flatMap { bounds in
            NSScreen.screens.max { a, b in
                func area(_ screen: NSScreen) -> CGFloat {
                    let overlap = screen.frame.intersection(bounds)
                    return overlap.width * overlap.height
                }
                return area(a) < area(b)
            }
        } ?? NSScreen.main ?? primary
        let layout = GuidePlacement(screen: screen.visibleFrame, settings: settings, height: isGranted ? 240 : 620)
        onLeft = layout.onLeft
        if panel.frame != layout.frame { panel.setFrame(layout.frame, display: true) }
        placedFrame = panel.frame
    }

    private static func settingsBounds() -> CGRect? {
        guard let pid = NSRunningApplication.runningApplications(withBundleIdentifier: settingsID).first?.processIdentifier,
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        return GuidePlacement.frontWindow(in: windows, pid: pid)
    }

    func dismiss() {
        panel?.close()
        NSApp.activate()
    }

    func windowWillClose(_ notification: Notification) {
        tracking?.cancel()
        tracking = nil
        panel = nil
        refresh()
    }
}

struct DiskAccessGuide: View {
    let access: DiskAccess

    var body: some View {
        let language = Localization.shared.state
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 15) {
                    HStack {
                        Label("Full Disk Access", systemImage: "lock.shield.fill")
                            .font(.title2.bold()).foregroundStyle(.primary, Color.accentColor)
                        Spacer()
                        Link(destination: URL(string: "https://support.apple.com/en-us/149699")!) {
                            Image(systemName: "questionmark.circle").font(.title3)
                        }.accessibilityLabel("Apple Support").help("Apple Support")
                    }
                    if access.isGranted {
                        Label("Allowed", systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.headline)
                    } else {
                        Text("Full access lets MacDirStat read and change protected files. You can scan without it.")
                            .foregroundStyle(.secondary).font(.callout)
                        if #available(macOS 27.3, *) {
                            step(1, "In Privacy & Security, click **Full Disk Access**.")
                            addApp(startingAt: 2)
                        } else {
                            addApp(startingAt: 1)
                        }
                        dragTile
                        if #available(macOS 27.3, *) {
                            step(4, "If asked, choose Bypass System Protections. Review each option and click OK for every one.")
                            step(5, "Click Turn On Full Disk Access. Authenticate and click Modify Settings if asked.")
                        } else {
                            step(3, "Turn on MacDirStat and authenticate if asked.")
                        }
                    }
                    Label("Choose Quit & Reopen if prompted, then scan again.", systemImage: "arrow.clockwise")
                        .foregroundStyle(.secondary).font(.callout)
                    if !access.isGranted {
                        Divider()
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL]) }
                            .buttonStyle(.link)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 20).padding(.vertical, 12)
            }
            Divider()
            HStack {
                if !access.isGranted {
                    ViewThatFits(in: .horizontal) {
                        Button("Open Settings…", action: access.showGuide).fixedSize()
                        Button("Open Settings…", systemImage: "gearshape", action: access.showGuide)
                            .labelStyle(.iconOnly).help("Open Settings…")
                    }
                }
                Spacer()
                Button("Done", action: access.dismiss).keyboardShortcut(.defaultAction).fixedSize()
            }.padding(.horizontal, 18).padding(.vertical, 12)
        }
        .environment(\.locale, language.locale)
        .environment(\.layoutDirection, language.rightToLeft ? .rightToLeft : .leftToRight)
    }

    @ViewBuilder private func addApp(startingAt number: Int) -> some View {
        step(number, "**Click +** below the list to open the file picker. If MacDirStat is already listed, turn it on instead.")
        step(number + 1, "Drag this icon into the **Open** dialog, then click **Open**.")
    }

    private func step(_ number: Int, _ text: LocalizedStringKey) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(number, format: .number).font(.callout.bold()).foregroundStyle(.tint)
                .frame(width: 22, height: 22).background(Color.accentColor.opacity(0.12), in: .circle)
            Text(text).fixedSize(horizontal: false, vertical: true).padding(.top, 2)
        }.accessibilityElement(children: .combine)
    }

    private var dragTile: some View {
        ViewThatFits(in: .horizontal) {
            dragLabel(compact: false)
            dragLabel(compact: true)
        }
        .environment(\.layoutDirection, .leftToRight)
        .font(.title3.weight(.semibold)).foregroundStyle(.tint)
        .frame(height: 72)
        .background(Color.accentColor.opacity(0.07), in: .rect(cornerRadius: 16))
        .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(Color.accentColor.opacity(0.55), style: StrokeStyle(lineWidth: 1.5, dash: [5, 4])) }
        .overlay { AppDragSource() }
        .accessibilityElement(children: .combine)
        .accessibilityHint("Drag this icon into the **Open** dialog, then click **Open**.")
    }

    private func dragLabel(compact: Bool) -> some View {
        let size: CGFloat = compact ? 48 : 60
        let url = Bundle.main.bundleURL
        return HStack(spacing: compact ? 6 : 10) {
            if !access.onLeft { Image(systemName: "arrow.left") }
            Spacer(minLength: 0)
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: size, height: size)
            Text(verbatim: (compact ? url.deletingPathExtension() : url).lastPathComponent)
                .font(compact ? .callout.bold() : .headline).foregroundStyle(Color.primary)
                .lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
            if access.onLeft { Image(systemName: "arrow.right") }
        }
        .padding(.horizontal, compact ? 8 : 14)
    }
}

// System Settings needs a file URL, just like a drag from Finder. A picture of the icon won't work.
private struct AppDragSource: NSViewRepresentable {
    func makeNSView(context: Context) -> DragView { DragView() }
    func updateNSView(_ view: DragView, context: Context) {}

    final class DragView: NSView, NSDraggingSource {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
        override func mouseDown(with event: NSEvent) {}
        override func mouseDragged(with event: NSEvent) {
            let point = convert(event.locationInWindow, from: nil)
            let item = NSDraggingItem(pasteboardWriter: Bundle.main.bundleURL as NSURL)
            item.setDraggingFrame(NSRect(x: point.x - 32, y: point.y - 32, width: 64, height: 64), contents: NSApp.applicationIconImage)
            beginDraggingSession(with: [item], event: event, source: self)
        }
        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
            context == .outsideApplication ? [.copy, .link, .generic] : []
        }
    }
}
