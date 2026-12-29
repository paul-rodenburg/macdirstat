import AppKit
import SwiftUI

struct GraphView: NSViewRepresentable {
    let session: Session
    let options: GraphOptions
    let highlight: Int32?
    let root: Node?
    let revision: Int
    let selection: [Node]

    init(session: Session, options: GraphOptions, highlight: Int32?) {
        self.session = session
        self.options = options
        self.highlight = highlight
        root = session.graphRoot
        revision = session.revision
        selection = session.selection
    }

    func makeNSView(context: Context) -> GraphCanvas { GraphCanvas(session) }

    func updateNSView(_ view: GraphCanvas, context: Context) {
        view.show(root, options, revision)
        view.mark(selection, highlight)
    }

    static func dismantleNSView(_ view: GraphCanvas, coordinator: ()) { view.clear() }
}

final class GraphCanvas: NSView, NSMenuDelegate {
    private let session: Session
    private let marks = Marks()
    private var tree: FileTree?
    private var root: Node?
    private var options = GraphOptions()
    private var revision = -1
    private var picture = GraphPicture()
    private var drawn = CGSize.zero
    private var selection = [Node]()
    private var type: Int32?
    private var magnification: CGFloat = 0

    // Outlines live in their own view, so moving the pointer doesn't draw the graph again.
    private final class Marks: NSView {
        var selected: CGPath? { didSet { needsDisplay = true } }
        var hovered: CGPath? { didSet { needsDisplay = true } }
        var dimmed: CGPath? { didSet { needsDisplay = true } }
        var scale: CGFloat = 2
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func draw(_ dirty: NSRect) {
            guard let context = NSGraphicsContext.current?.cgContext else { return }
            context.scaleBy(x: 1 / scale, y: 1 / scale)
            if let dimmed {
                context.addRect(CGRect(x: 0, y: 0, width: bounds.width * scale, height: bounds.height * scale))
                context.addPath(dimmed)
                context.setFillColor(CGColor(gray: 0, alpha: 0.6))
                context.fillPath(using: .evenOdd)
            }
            func stroke(_ path: CGPath?, _ width: CGFloat, _ color: CGColor) {
                guard let path else { return }
                context.saveGState()
                // Clipping keeps the outline inside, also at the edges of the view.
                context.addPath(path)
                context.clip()
                context.addPath(path)
                context.setLineWidth(width * scale * 2)
                context.setStrokeColor(color)
                context.strokePath()
                context.restoreGState()
            }
            stroke(hovered, 1.5, CGColor(gray: 1, alpha: 0.85))
            stroke(selected, 3.5, CGColor(gray: 0, alpha: 0.75))
            stroke(selected, 2, CGColor(gray: 1, alpha: 1))
        }
    }

    init(_ session: Session) {
        self.session = session
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        marks.frame = bounds
        marks.autoresizingMask = [.width, .height]
        addSubview(marks)
        let menu = NSMenu()
        menu.delegate = self
        self.menu = menu
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func clear() {
        picture = GraphPicture()
        (tree, root, selection) = (nil, nil, [])
    }

    func show(_ root: Node?, _ options: GraphOptions, _ revision: Int) {
        guard self.root !== root || self.options != options || self.revision != revision else { return }
        self.root = root
        self.options = options
        self.revision = revision
        tree = session.tree
        setAccessibilityLabel(Localization.text(options.style.rawValue) + " · " + (root?.displayName ?? ""))
        render()
    }

    func mark(_ selection: [Node], _ type: Int32?) {
        self.selection = selection
        self.type = type
        updateMarks()
    }

    private func render() {
        drawn = bounds.size
        let scale = window?.backingScaleFactor ?? 2
        marks.scale = scale
        if let tree, let root, bounds.width >= 1, bounds.height >= 1 {
            picture = GraphRenderer(tree: tree, root: root, options: options, width: Int(bounds.width * scale), height: Int(bounds.height * scale), scale: scale).draw()
        } else { picture = GraphPicture() }
        marks.hovered = session.hover.flatMap { $0 === root ? nil : picture.outline(of: $0) }
        updateMarks()
        needsDisplay = true
    }

    private func updateMarks() {
        let paths = CGMutablePath()
        for node in selection.prefix(200) where node !== root {
            // Items that are too small to draw are shown by the closest visible folder.
            var item: Node? = node
            while let current = item, current !== root {
                if let path = picture.outline(of: current) { paths.addPath(path); break }
                item = current.parent
            }
        }
        marks.selected = paths.isEmpty ? nil : paths
        if let type {
            let visible = CGMutablePath()
            for tile in picture.tiles where !tile.folder && tile.node.kind == .file && tile.node.type == type { visible.addRect(tile.rect.cgRect) }
            for slice in picture.slices where slice.leaf && slice.node.kind == .file && slice.node.type == type { visible.addPath(picture.path(slice)) }
            marks.dimmed = visible
        } else { marks.dimmed = nil }
    }

    override func layout() {
        super.layout()
        if drawn != bounds.size { render() }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        render()
    }

    override func draw(_ dirty: NSRect) {
        guard let image = picture.image, let context = NSGraphicsContext.current?.cgContext else { return }
        context.interpolationQuality = .none
        context.translateBy(x: 0, y: bounds.height)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: bounds)
    }

    // MARK: Pointer

    private func node(_ event: NSEvent) -> Node? {
        let point = convert(event.locationInWindow, from: nil)
        return picture.node(atX: point.x * marks.scale, y: point.y * marks.scale)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect], owner: self))
    }

    override func mouseMoved(with event: NSEvent) {
        let node = node(event)
        guard session.hover !== node else { return }
        session.hover = node
        marks.hovered = node.flatMap { $0 === root ? nil : picture.outline(of: $0) }
    }

    override func mouseExited(with event: NSEvent) {
        session.hover = nil
        marks.hovered = nil
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard let node = node(event) else { return }
        if event.clickCount == 2 {
            // The center of the sunburst leads back up.
            if node === root { session.zoomOut() } else { session.zoomIn(node) }
        } else if event.modifierFlags.contains(.command) {
            if let index = session.selection.firstIndex(where: { $0 === node }) { session.selection.remove(at: index) } else { session.selection.append(node) }
        } else { session.select(node) }
    }

    override func magnify(with event: NSEvent) {
        if event.phase == .began { magnification = 0 }
        magnification += event.magnification
        if magnification > 0.35 { magnification = 0; session.zoomIn(node(event)) }
        if magnification < -0.3 { magnification = 0; session.zoomOut() }
    }

    override func keyDown(with event: NSEvent) {
        if event.charactersIgnoringModifiers == " " { session.preview() } else { super.keyDown(with: event) }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let node = node(event) else { return nil }
        if !session.selection.contains(where: { $0 === node }) { session.select(node) }
        return menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) { ItemMenu.fill(menu, session, graph: true) }
}
