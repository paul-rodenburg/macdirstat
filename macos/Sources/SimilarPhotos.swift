import Accelerate
import AppKit
import ImageIO
import Vision

// Photos that look nearly the same: shots from one burst, edited versions and copies in another size. Everything happens on this Mac.
enum SimilarPhotos {
    private static let types: Set<String> = ["jpg", "jpeg", "png", "heic", "heif", "webp", "avif", "tif", "tiff"]

    private struct Look {
        let node: Node
        // Vision describes what is in the image. This stays about the same after cropping or moving the camera a bit.
        let print: [Float]
        // Where the image gets lighter from left to right. This stays about the same in another size or quality.
        let edges: UInt64
        let pixels: Int
    }

    static func find(in root: Node, minimum: Int64, home: String = NSHomeDirectory(), progress: TaskProgress) -> [DuplicateGroup] {
        _ = Unused.keepDates
        let files = candidates(root, minimum, home, progress)
        progress.expect(Int64(files.count))
        let lock = NSLock(), queue = OperationQueue()
        var looks = [Look]()
        queue.maxConcurrentOperationCount = max(2, ProcessInfo.processInfo.activeProcessorCount - 2)
        for start in stride(from: 0, to: files.count, by: 8) {
            queue.addOperation {
                avoidCloudDownloads()
                for file in files[start..<min(start + 8, files.count)] {
                    guard !progress.isCancelled else { return }
                    autoreleasepool { if let look = look(file) { lock.withLock { looks.append(look) } } }
                    progress.add(1)
                }
            }
        }
        queue.waitUntilAllOperationsAreFinished()
        guard !progress.isCancelled else { return [] }
        // The best version comes first, so the others are the extra ones. Paths make the order the same every time.
        let sorted = looks.map { ($0, $0.node.path) }.sorted {
            ($0.0.pixels, $0.0.node.logical, $1.0.node.modified, $1.1) > ($1.0.pixels, $1.0.node.logical, $0.0.node.modified, $0.1)
        }.map(\.0)
        let near = neighbors(sorted, progress)
        guard !progress.isCancelled else { return [] }
        // Every photo in a group looks like the first one. Joining neighbors of neighbors would end with photos that have nothing in common.
        var used = [Bool](repeating: false, count: sorted.count), groups = [DuplicateGroup]()
        for index in sorted.indices where !used[index] {
            let others = near[index].filter { !used[$0] }.sorted()
            guard !others.isEmpty else { continue }
            let members = ([index] + others).map { sorted[$0].node }
            for member in [index] + others { used[member] = true }
            groups.append(DuplicateGroup(algorithm: .sha256, hash: "", size: members[0].logical, files: members, clones: Dictionary(members.compactMap { node in
                Duplicates.cloneID(node.path).map { (ObjectIdentifier(node), $0) }
            }, uniquingKeysWith: { first, _ in first })))
        }
        return groups.sorted { ($0.reclaimable, $0.physical) > ($1.reclaimable, $1.physical) }
    }

    // Leaves out images that belong to macOS or to an app. Deleting files inside a photo library would damage it.
    private static func candidates(_ root: Node, _ minimum: Int64, _ home: String, _ progress: TaskProgress) -> [Node] {
        let library = home + "/Library", synced = [library + "/Mobile Documents", library + "/CloudStorage"]
        let system: Set<String> = ["/System", "/Library", "/private", "/usr", "/opt", "/bin", "/sbin", "/cores", "/Applications"]
        var result = [Node]()
        func visit(_ node: Node, _ path: String) {
            guard !progress.isCancelled else { return }
            if node.isLeaf {
                if node.kind == .file, node.logical >= max(1, minimum), node.flags.isDisjoint(with: [.symlink, .sharedLink, .cloudOnly, .unreadable, .hidden]), types.contains(Node.fileExtension(node.name)) { result.append(node) }
                return
            }
            if !node.flags.contains(.root) {
                if path == library { for child in node.children where synced.contains(path + "/" + child.name) { visit(child, path + "/" + child.name) }; return }
                if node.flags.contains(.hidden) || system.contains(path) || Unused.isPackage(node.name) { return }
            }
            for child in node.children { visit(child, path == "/" ? "/" + child.name : path + "/" + child.name) }
        }
        for node in root.kind == .computer ? root.children : [root] { visit(node, node.path) }
        return result
    }

    static func thumbnail(_ path: String, _ size: Int) -> (image: CGImage, pixels: Int)? {
        guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let details = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = details[kCGImagePropertyPixelWidth] as? Int, let height = details[kCGImagePropertyPixelHeight] as? Int,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                                                          kCGImageSourceThumbnailMaxPixelSize: size, kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else { return nil }
        return (image, width.multipliedReportingOverflow(by: height).partialValue)
    }

    private static func look(_ node: Node) -> Look? {
        // Icons and other small images look alike too easily.
        guard let (image, pixels) = thumbnail(node.path, 512), pixels >= 40_000, let edges = edges(image) else { return nil }
        let request = VNGenerateImageFeaturePrintRequest()
        request.imageCropAndScaleOption = .scaleFill
        guard (try? VNImageRequestHandler(cgImage: image).perform([request])) != nil, let result = request.results?.first, result.elementType == .float else { return nil }
        var values = result.data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        let length = vDSP.sumOfSquares(values).squareRoot()
        guard length > 0, length.isFinite else { return nil }
        vDSP.divide(values, length, result: &values)
        return Look(node: node, print: values, edges: edges, pixels: pixels)
    }

    private static func edges(_ image: CGImage) -> UInt64? {
        var gray = [UInt8](repeating: 255, count: 72)
        let drawn = gray.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: 9, height: 8, bitsPerComponent: 8, bytesPerRow: 9, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: 9, height: 8))
            return true
        }
        guard drawn else { return nil }
        var result: UInt64 = 0
        for row in 0..<8 { for column in 0..<8 { result = result << 1 | (gray[row * 9 + column] < gray[row * 9 + column + 1] ? 1 : 0) } }
        return result
    }

    // The limits come from tests with unrelated photos and with resized, cropped, moved and lighter copies.
    static func isSimilar(cosine: Float, _ first: UInt64, _ second: UInt64) -> Bool {
        // The same as a distance below 0.32, 0.42 and 0.85.
        if cosine > 0.9488 { return true }
        guard cosine > 0.6388 else { return false }
        let different = (first ^ second).nonzeroBitCount
        if different <= 10, cosine > 0.9118 { return true }
        // A plain image has no edges to compare.
        return different <= 4 && (8...56).contains(first.nonzeroBitCount)
    }

    // The later photos that look like each photo. Comparing many at once lets the processor work much faster than one pair at a time.
    private static func neighbors(_ looks: [Look], _ progress: TaskProgress) -> [[Int]] {
        guard let length = looks.first?.print.count, looks.count > 1 else { return looks.map { _ in [] } }
        let count = looks.count, block = 256, all = looks.map(\.print).flatMap { $0 }, edges = looks.map(\.edges)
        var flipped = [Float](repeating: 0, count: all.count), result = [[Int]](repeating: [], count: count)
        vDSP_mtrans(all, 1, &flipped, 1, vDSP_Length(length), vDSP_Length(count))
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: (count + block - 1) / block) { part in
            guard !progress.isCancelled else { return }
            let start = part * block, rows = min(block, count - start)
            var products = [Float](repeating: 0, count: rows * count), found = [(Int, Int)]()
            all.withUnsafeBufferPointer { vDSP_mmul($0.baseAddress! + start * length, 1, flipped, 1, &products, 1, vDSP_Length(rows), vDSP_Length(count), vDSP_Length(length)) }
            for row in 0..<rows {
                let index = start + row
                for other in index + 1..<max(index + 1, count) where products[row * count + other] > 0.6388 && isSimilar(cosine: products[row * count + other], edges[index], edges[other]) { found.append((index, other)) }
            }
            lock.withLock { for (index, other) in found { result[index].append(other) } }
        }
        return result
    }
}
