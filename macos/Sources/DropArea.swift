import AppKit
import SwiftUI

// Accepts files and folders from Finder. The drop destination of SwiftUI asks for the contents of files and not for their place,
// so it lit up for a folder but never delivered it.
struct DropArea: NSViewRepresentable {
    let targeted: (Bool) -> Void
    let drop: ([URL]) -> Void

    func makeNSView(context: Context) -> DropView { DropView() }
    func updateNSView(_ view: DropView, context: Context) { (view.targeted, view.drop) = (targeted, drop) }
}

final class DropView: NSView {
    var targeted: (Bool) -> Void = { _ in }
    var drop: ([URL]) -> Void = { _ in }

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { fatalError("Not used") }

    // Clicks go to the views below. macOS finds the destination of a drag in another way.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func urls(_ info: NSDraggingInfo) -> [URL] {
        // Items of this app that go to another place aren't meant for a scan.
        guard info.draggingSource == nil else { return [] }
        let list = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [NSURL] ?? []
        return list.compactMap { $0.filePathURL ?? $0 as URL }
    }

    override func draggingEntered(_ info: NSDraggingInfo) -> NSDragOperation {
        let accepts = !urls(info).isEmpty
        targeted(accepts)
        return accepts ? .copy : []
    }

    override func draggingUpdated(_ info: NSDraggingInfo) -> NSDragOperation { info.draggingSource == nil ? .copy : [] }
    override func draggingExited(_ info: NSDraggingInfo?) { targeted(false) }
    override func draggingEnded(_ info: NSDraggingInfo) { targeted(false) }

    override func performDragOperation(_ info: NSDraggingInfo) -> Bool {
        targeted(false)
        let urls = urls(info)
        guard !urls.isEmpty else { return false }
        // Finder waits until this returns.
        DispatchQueue.main.async { self.drop(urls) }
        return true
    }
}
