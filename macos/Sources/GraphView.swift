import AppKit
import SwiftUI

// The files that stand out in the graph.
enum Highlight: Hashable { case type(Int32), category(Category) }

struct GraphView: NSViewRepresentable {
    let session: Session
    let options: GraphOptions
    let highlight: Highlight?
    let root: Node?
    let revision: Int
    let selection: [Node]

    init(session: Session, options: GraphOptions, highlight: Highlight?) {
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
    private var duration = 0.0
    private var settle: Timer?
    private(set) var drawings = 0
    private var selection = [Node]()
    private var type: Highlight?
    private var magnification: CGFloat = 0

    // Outlines live in their own view, so moving the pointer doesn't draw the graph again.
    private final class Marks: NSView {
        var selected: CGPath? { didSet { needsDisplay = true } }
        var hovered: CGPath? { didSet { needsDisplay = true } }
        var dimmed: CGPath? { didSet { needsDisplay = true } }
        var scale: CGFloat = 2
        // The size of the drawing in pixels. The view can have another size for a moment.
        var pixels = CGSize.zero
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func draw(_ dirty: NSRect) {
            guard pixels.width > 0, pixels.height > 0, let context = NSGraphicsContext.current?.cgContext else { return }
            context.scaleBy(x: bounds.width / pixels.width, y: bounds.height / pixels.height)
            if let dimmed {
                context.addRect(CGRect(origin: .zero, size: pixels))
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
        for view in [self, marks] {
            view.wantsLayer = true
            view.layerContentsRedrawPolicy = .onSetNeedsDisplay
            view.layerContentsPlacement = .scaleAxesIndependently
        }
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
        settle?.invalidate()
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

    func mark(_ selection: [Node], _ type: Highlight?) {
        // Finding the outlines takes long in a large graph, and this is also called when only the size changes.
        guard self.type != type || !self.selection.elementsEqual(selection, by: ===) else { return }
        self.selection = selection
        self.type = type
        updateMarks()
    }

    private func render() {
        settle?.invalidate()
        settle = nil
        drawn = bounds.size
        drawings += 1
        let start = CACurrentMediaTime()
        defer { duration = CACurrentMediaTime() - start }
        let scale = window?.backingScaleFactor ?? 2
        marks.scale = scale
        marks.pixels = CGSize(width: Int(bounds.width * scale), height: Int(bounds.height * scale))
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
            func matches(_ node: Node) -> Bool {
                switch type {
                case _ where node.kind != .file: false
                case .type(let id): node.type == id
                case .category(let id): tree?.category(node) == id
                }
            }
            for tile in picture.tiles where !tile.folder && matches(tile.node) { visible.addRect(tile.rect.cgRect) }
            for slice in picture.slices where slice.leaf && matches(slice.node) { visible.addPath(picture.path(slice)) }
            marks.dimmed = visible
        } else { marks.dimmed = nil }
    }

    override func layout() {
        super.layout()
        guard drawn != bounds.size else { settle?.invalidate(); return }
        // Drawing a large graph for each frame of an animation or a drag is slow.
        // The finished picture is stretched until the size stays the same for a moment.
        guard picture.image != nil, duration > 0.004 else { return render() }
        settle?.invalidate()
        let timer = Timer(timeInterval: 0.12, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { if let self, self.drawn != self.bounds.size { self.render() } }
        }
        settle = timer
        // Also during a drag.
        RunLoop.main.add(timer, forMode: .common)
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

    func node(at point: CGPoint) -> Node? {
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        return picture.node(atX: point.x * marks.pixels.width / bounds.width, y: point.y * marks.pixels.height / bounds.height)
    }

    private func node(_ event: NSEvent) -> Node? {
        node(at: convert(event.locationInWindow, from: nil))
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
