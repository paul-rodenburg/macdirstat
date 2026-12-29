import AppKit

enum GraphStyle: String, CaseIterable, Identifiable {
    case treemap = "Treemap", sunburst = "Sunburst", flame = "Flame Graph"
    var id: Self { self }
    var icon: String {
        switch self {
        case .treemap: "square.grid.3x3.square"
        case .sunburst: "chart.pie"
        case .flame: "chart.bar.xaxis"
        }
    }
}

// The same appearance presets as WinDirStat.
enum GraphPreset: String, CaseIterable, Identifiable {
    case classic = "Classic", calm = "Calm", flat = "Flat", pastel = "Pastel", contrast = "High Contrast"
    var id: Self { self }

    var look: GraphLook {
        switch self {
        case .classic: GraphLook()
        case .calm: GraphLook(grid: true, brightness: 0.72, saturation: 0.65, height: 0.15, scale: 0.8, ambient: 0.7)
        case .flat: GraphLook(grid: true, brightness: 0.72, saturation: 0.85, height: 0, scale: 0.8, ambient: 1)
        case .pastel: GraphLook(grid: true, brightness: 0.82, saturation: 0.4, height: 0.1, scale: 0.8, ambient: 0.85)
        case .contrast: GraphLook(grid: true, brightness: 0.62, saturation: 1, height: 0, scale: 0.8, ambient: 1)
        }
    }
}

struct GraphLook: Equatable {
    var grid = false
    var brightness = 0.88
    var saturation = 1.0
    var height = 0.38
    var scale = 0.91
    var ambient = 0.13

    func prepared(_ color: UInt32) -> SIMD3<Float> {
        let (red, green, blue) = Palette.parts(color)
        let gray = (red + green + blue) / 3, amount = Float(saturation), level = Float(brightness / 0.6)
        return SIMD3(gray + (red - gray) * amount, gray + (green - gray) * amount, gray + (blue - gray) * amount) * level
    }

    func flat(_ color: UInt32) -> CGColor {
        let value = prepared(color)
        var red = Int(value.x), green = Int(value.y), blue = Int(value.z)
        Palette.normalize(&red, &green, &blue)
        return CGColor(srgbRed: CGFloat(red) / 255, green: CGFloat(green) / 255, blue: CGFloat(blue) / 255, alpha: 1)
    }
}

struct GraphOptions: Equatable {
    var style = GraphStyle.treemap
    var layout = TreemapStyle.rows
    var look = GraphLook()
    var frames = false
    var labels = false
    var dark = false
}

// A finished drawing with the areas needed for clicks and highlights.
struct GraphPicture {
    struct Tile {
        unowned(unsafe) let node: Node
        let rect: PixelRect
        let folder: Bool
        var surface = SIMD4<Double>()
    }
    struct Slice {
        unowned(unsafe) let node: Node
        let start: Double, sweep: Double
        let depth: Int
        let leaf: Bool
        let remainder: Bool
    }
    var image: CGImage?
    var tiles = [Tile]()
    var slices = [Slice]()
    var center = CGPoint.zero
    var hub = 0.0, ring = 0.0, radius = 0.0

    func node(atX x: CGFloat, y: CGFloat) -> Node? {
        if slices.isEmpty { return tiles.last { $0.rect.contains(Int(x), Int(y)) }?.node }
        let dx = x - center.x, dy = y - center.y
        let distance = (dx * dx + dy * dy).squareRoot()
        guard distance <= radius else { return nil }
        if distance < hub { return slices[0].node }
        var angle = atan2(dx, -dy)
        if angle < 0 { angle += 2 * .pi }
        let depth = Int((distance - hub) / ring) + 1
        return slices.last { ($0.depth == depth || $0.leaf && $0.depth < depth && $0.depth > 0) && angle >= $0.start && angle < $0.start + $0.sweep }?.node
    }

    func outline(of node: Node) -> CGPath? {
        if let tile = tiles.first(where: { $0.node === node }) { return CGPath(rect: tile.rect.cgRect, transform: nil) }
        if let slice = slices.first(where: { $0.node === node && !$0.remainder }) { return path(slice) }
        return nil
    }

    func path(_ slice: Slice) -> CGPath {
        let path = CGMutablePath()
        if slice.depth == 0 {
            path.addEllipse(in: CGRect(x: center.x - hub, y: center.y - hub, width: hub * 2, height: hub * 2))
            return path
        }
        let inner = hub + Double(slice.depth - 1) * ring, outer = slice.leaf ? radius : inner + ring
        let start = slice.start - .pi / 2, end = start + slice.sweep
        path.addArc(center: center, radius: outer, startAngle: start, endAngle: end, clockwise: false)
        path.addArc(center: center, radius: inner, startAngle: end, endAngle: start, clockwise: true)
        path.closeSubpath()
        return path
    }
}

// Lays out and draws one folder. Coordinates are pixels with the origin at the top left.
struct GraphRenderer {
    let tree: FileTree
    let root: Node
    let options: GraphOptions
    let width: Int, height: Int
    let scale: CGFloat
    private var logical: Bool { tree.useLogical }

    init(tree: FileTree, root: Node, options: GraphOptions, width: Int, height: Int, scale: CGFloat) {
        self.tree = tree
        self.root = root
        self.options = options
        self.width = width
        self.height = height
        self.scale = scale
    }

    func draw() -> GraphPicture {
        var picture = GraphPicture()
        guard width > 0, height > 0, let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
            let data = context.data else { return picture }
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        guard root.size(logical) > 0 else { return picture }
        switch options.style {
        case .treemap:
            let area = PixelRect(left: 0, top: 0, right: width, bottom: height)
            place(root, area, SIMD4(), options.look.height, Orientation(), true, &picture.tiles)
            shade(picture.tiles, data.assumingMemoryBound(to: UInt32.self))
            if options.look.grid { grid(picture.tiles, context) }
            if options.frames { frames(picture.tiles, context) }
            if options.labels { labels(picture.tiles, context) }
        case .sunburst: sunburst(context, &picture)
        case .flame: flame(context, &picture)
        }
        picture.image = context.makeImage()
        return picture
    }

    // MARK: Treemap

    private var header: Int { Int(15 * scale) }

    private func framed(_ rect: PixelRect) -> Bool { options.frames && rect.width > header * 4 && rect.height > header * 2 }

    private func place(_ node: Node, _ rect: PixelRect, _ ridges: SIMD4<Double>, _ ridge: Double, _ state: Orientation, _ top: Bool, _ tiles: inout [GraphPicture.Tile]) {
        guard !rect.isEmpty else { return }
        var surface = ridges
        if !top || node.isLeaf {
            let x = 4 * ridge / Double(rect.width), y = 4 * ridge / Double(rect.height)
            surface.z += x * Double(rect.right + rect.left)
            surface.x -= x
            surface.w += y * Double(rect.bottom + rect.top)
            surface.y -= y
        }
        tiles.append(.init(node: node, rect: rect, folder: !node.isLeaf, surface: surface))
        if node.isLeaf { return }
        var area = rect
        if framed(rect) {
            let border = Int(2 * scale)
            area = PixelRect(left: rect.left + border, top: rect.top + header, right: rect.right - border, bottom: rect.bottom - border)
        }
        let regions = TreemapLayout.arrange(node.children.map { $0.size(logical) }, in: area, style: options.layout, state: state)
        for (child, region) in zip(node.children, regions) {
            if child.size(logical) == 0 { break }
            place(child, region.rect, surface, ridge * options.look.scale, region.state, false, &tiles)
        }
    }

    func color(_ node: Node) -> UInt32 {
        switch node.kind {
        case .free: options.dark ? Palette.rgb(70, 70, 74) : Palette.rgb(205, 205, 210)
        case .unknown: options.dark ? Palette.rgb(110, 90, 60) : Palette.rgb(215, 195, 150)
        default: tree.colors[Int(node.type)]
        }
    }

    // Computes the cushion shading for each pixel. Tiles never overlap, so threads can share the bitmap.
    private func shade(_ tiles: [GraphPicture.Tile], _ bitmap: UnsafeMutablePointer<UInt32>) {
        let look = options.look, dark = options.dark
        let shadow = Float(look.ambient), light = 1 - shadow
        let length = Float(1 / (1.0 + 1 + 100).squareRoot())
        let lx = -length, ly = -length, lz = 10 * length
        let cushion = look.ambient < 1 && look.height > 0
        bitmap.update(repeating: dark ? 0xFF2A2A2C : 0xFFD8D8DC, count: width * height)
        let chunk = 64
        DispatchQueue.concurrentPerform(iterations: (tiles.count + chunk - 1) / chunk) { part in
            for index in part * chunk..<min(tiles.count, (part + 1) * chunk) {
                let tile = tiles[index]
                // A folder without visible files is a single flat tile below its children.
                if tile.folder { continue }
                let special = tile.node.kind != .file
                let color = special ? { let (r, g, b) = Palette.parts(color(tile.node)); return SIMD3(r, g, b) }() : look.prepared(color(tile.node))
                let step = Float(-2 * tile.surface.x)
                for y in tile.rect.top..<tile.rect.bottom {
                    let row = bitmap + y * width
                    let ny = Float(-(2 * tile.surface.y * (Double(y) + 0.5) + tile.surface.w))
                    var nx = Float(-(2 * tile.surface.x * (Double(tile.rect.left) + 0.5) + tile.surface.z))
                    let across = ny * ly + lz, square = ny * ny + 1
                    for x in tile.rect.left..<tile.rect.right {
                        var level: Float = 1
                        if cushion && !special {
                            level = shadow + light * max(0, min(1, (nx * lx + across) / (nx * nx + square).squareRoot()))
                            nx += step
                        }
                        let pixel = color * level
                        var red = Int(pixel.x), green = Int(pixel.y), blue = Int(pixel.z)
                        Palette.normalize(&red, &green, &blue)
                        row[x] = 0xFF000000 | UInt32(red) << 16 | UInt32(green) << 8 | UInt32(blue)
                    }
                }
            }
        }
    }

    private func grid(_ tiles: [GraphPicture.Tile], _ context: CGContext) {
        let line = max(1, Int(scale / 2))
        let path = CGMutablePath()
        for tile in tiles where !tile.folder && tile.rect.width > line * 3 && tile.rect.height > line * 3 {
            path.addRect(CGRect(x: tile.rect.left, y: tile.rect.top, width: tile.rect.width, height: line))
            path.addRect(CGRect(x: tile.rect.left, y: tile.rect.top, width: line, height: tile.rect.height))
        }
        context.addPath(path)
        context.setFillColor(options.dark ? CGColor(gray: 0.12, alpha: 1) : CGColor(gray: 1, alpha: 1))
        context.fillPath()
    }

    private func frames(_ tiles: [GraphPicture.Tile], _ context: CGContext) {
        for tile in tiles where tile.folder && framed(tile.rect) {
            let rect = tile.rect.cgRect
            context.setStrokeColor(CGColor(gray: options.dark ? 0 : 1, alpha: 0.6))
            context.stroke(rect.insetBy(dx: 0.5, dy: 0.5), width: 1)
            text(tile.node.displayName, in: CGRect(x: rect.minX + 4 * scale, y: rect.minY, width: rect.width - 8 * scale, height: CGFloat(header)),
                 color: options.dark ? .white : .black, context, centered: false)
        }
    }

    private func labels(_ tiles: [GraphPicture.Tile], _ context: CGContext) {
        for tile in tiles where !tile.folder && tile.rect.width > Int(24 * scale) && tile.rect.height > Int(14 * scale) {
            let name = tree.extensions[Int(tile.node.type)]
            let label = tile.node.kind == .file ? (tile.rect.width > Int(90 * scale) ? tile.node.name : name) : tile.node.displayName
            guard CGFloat(tile.rect.width) > CGFloat(min(label.count, 12)) * 6.4 * scale else { continue }
            text(label, in: tile.rect.cgRect.insetBy(dx: 3 * scale, dy: 0), color: contrast(color(tile.node)), context)
        }
    }

    // MARK: Folder colors

    // Every top-level folder has its own color. Deeper folders are lighter.
    private func branchColors() -> [ObjectIdentifier: UInt32] {
        var result = [ObjectIdentifier: UInt32]()
        var start = root
        // Skip folders with a single folder inside, or everything would get the same color.
        while case let folders = start.children.filter({ !$0.isLeaf && $0.size(logical) > 0 }), folders.count == 1 { start = folders[0] }
        for (index, child) in start.children.filter({ !$0.isLeaf }).enumerated() { result[ObjectIdentifier(child)] = Palette.branches[index % Palette.branches.count] }
        return result
    }

    private func fill(_ node: Node, _ branch: UInt32?, _ depth: Int) -> UInt32 {
        if node.isLeaf { return color(node) }
        guard let branch else { return options.dark ? Palette.rgb(72, 72, 76) : Palette.rgb(222, 222, 226) }
        let (red, green, blue) = Palette.parts(branch)
        let amount = Float(min(depth - 1, 6)) * 0.055, target: Float = options.dark ? 40 : 255
        func mix(_ value: Float) -> Int { Int(value + (target - value) * amount) }
        return Palette.rgb(mix(red), mix(green), mix(blue))
    }

    private func contrast(_ color: UInt32) -> NSColor {
        let (red, green, blue) = Palette.parts(color)
        return red * 0.299 + green * 0.587 + blue * 0.114 > 130 ? .black : .white
    }

    private func text(_ value: String, in rect: CGRect, color: NSColor, _ context: CGContext, centered: Bool = true, overlap: CGFloat? = nil) {
        guard !value.isEmpty else { return }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingMiddle
        style.alignment = centered ? .center : .left
        let string = NSAttributedString(string: value, attributes: [.font: NSFont.systemFont(ofSize: 10.5 * scale, weight: .medium), .foregroundColor: color, .paragraphStyle: style])
        let height = string.size().height
        var rect = rect
        if let overlap {
            // Leave out names that don't fit instead of shortening them.
            let width = string.size().width
            guard width <= rect.width * overlap else { return }
            rect = rect.insetBy(dx: min(0, (rect.width - width) / 2 - 1), dy: 0)
        }
        guard rect.height >= height * 0.8 else { return }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        string.draw(with: CGRect(x: rect.minX, y: rect.midY - height / 2, width: rect.width, height: height), options: .usesLineFragmentOrigin)
        NSGraphicsContext.restoreGraphicsState()
    }

    // MARK: Flame graph

    private func flame(_ context: CGContext, _ picture: inout GraphPicture) {
        let row = Int(24 * scale), gap = max(1, Int(scale / 2))
        let colors = branchColors()
        let background = options.dark ? CGColor(gray: 0.12, alpha: 1) : CGColor(gray: 1, alpha: 1)
        func add(_ node: Node, _ left: Double, _ right: Double, _ depth: Int, _ branch: UInt32?) {
            let rect = PixelRect(left: Int(left), top: depth * row, right: Int(right), bottom: (depth + 1) * row)
            guard rect.width >= 1, rect.top < height else { return }
            picture.tiles.append(.init(node: node, rect: rect, folder: !node.isLeaf))
            let color = fill(node, branch, depth)
            context.setFillColor(options.look.flat(color))
            context.fill(rect.width > gap * 3 ? CGRect(x: rect.left, y: rect.top, width: rect.width - gap, height: rect.height - gap) : rect.cgRect)
            if rect.width > Int(34 * scale) {
                text(node.displayName, in: rect.cgRect.insetBy(dx: 5 * scale, dy: 0), color: contrast(color), context, overlap: rect.width < Int(90 * scale) ? 1 : nil)
            }
            var x = left
            let total = Double(node.size(logical))
            for child in node.children {
                let next = x + (right - left) * Double(child.size(logical)) / total
                if next - x < 1 { break }
                add(child, x, next, depth + 1, branch ?? colors[ObjectIdentifier(child)])
                x = next
            }
        }
        context.setFillColor(background)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        add(root, 0, Double(width), 0, nil)
    }

    // MARK: Sunburst

    private func sunburst(_ context: CGContext, _ picture: inout GraphPicture) {
        let colors = branchColors()
        picture.center = CGPoint(x: Double(width) / 2, y: Double(height) / 2)
        picture.radius = Double(min(width, height)) / 2 - 8 * scale
        guard picture.radius > 20 else { return }
        picture.hub = max(26 * scale, picture.radius * 0.2)
        let limit = max(1, min(9, Int((picture.radius - picture.hub) / (18 * scale))))
        let width = (picture.radius - picture.hub) / Double(limit)
        var deepest = 1
        var fills = [UInt32]()
        func add(_ node: Node, _ start: Double, _ sweep: Double, _ depth: Int, _ branch: UInt32?) {
            deepest = max(deepest, depth)
            let index = picture.slices.count
            picture.slices.append(.init(node: node, start: start, sweep: sweep, depth: depth, leaf: true, remainder: false))
            fills.append(fill(node, branch, depth))
            guard depth < limit, !node.isLeaf, node.size(logical) > 0 else { return }
            let total = Double(node.size(logical)), radius = picture.hub + (Double(depth) + 0.5) * width
            var angle = start, placed = false
            for child in node.children {
                let part = sweep * Double(child.size(logical)) / total
                if part * radius < 2 * scale { break }
                add(child, angle, part, depth + 1, branch ?? colors[ObjectIdentifier(child)])
                angle += part
                placed = true
            }
            guard placed else { return }
            let rest = start + sweep - angle
            if rest * radius > scale {
                picture.slices.append(.init(node: node, start: angle, sweep: rest, depth: depth + 1, leaf: true, remainder: true))
                fills.append(options.dark ? Palette.rgb(58, 58, 62) : Palette.rgb(232, 232, 236))
            }
            picture.slices[index] = .init(node: node, start: start, sweep: sweep, depth: depth, leaf: false, remainder: false)
        }
        add(root, 0, 2 * .pi, 0, nil)
        picture.ring = (picture.radius - picture.hub) / Double(deepest)
        context.setStrokeColor(options.dark ? CGColor(gray: 0.12, alpha: 1) : CGColor(gray: 1, alpha: 1))
        context.setLineWidth(max(1, scale * 0.75))
        for (slice, color) in zip(picture.slices, fills) {
            let path = picture.path(slice)
            context.addPath(path)
            context.setFillColor(options.look.flat(color))
            context.drawPath(using: .fillStroke)
        }
        for (slice, color) in zip(picture.slices, fills) where !slice.remainder {
            let middle = picture.hub + (Double(slice.depth) - 0.5) * picture.ring
            if slice.depth == 0 {
                let side = picture.hub * 1.7
                text(slice.node.displayName, in: CGRect(x: picture.center.x - side / 2, y: picture.center.y - 9 * scale, width: side, height: 18 * scale), color: contrast(color), context)
            } else if slice.sweep * middle > 16 * scale, picture.ring > 34 * scale || slice.sweep * middle > 60 * scale {
                // Horizontal labels stay readable at every angle.
                let angle = slice.start + slice.sweep / 2
                let side = min(picture.ring * 0.95, slice.sweep > .pi / 2 ? picture.ring : max(picture.ring * 0.6, abs(cos(angle)) * slice.sweep * middle))
                let point = CGPoint(x: picture.center.x + sin(angle) * middle, y: picture.center.y - cos(angle) * middle)
                if side > 26 * scale { text(slice.node.displayName, in: CGRect(x: point.x - side / 2, y: point.y - 8 * scale, width: side, height: 16 * scale), color: contrast(color), context, overlap: 1.25) }
            }
        }
    }
}
