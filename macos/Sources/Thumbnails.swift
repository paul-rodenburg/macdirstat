import AppKit

// Small images for the list of similar photos.
@MainActor
enum Thumbnails {
    private static let cache: NSCache<NSString, NSImage> = { let cache = NSCache<NSString, NSImage>(); cache.countLimit = 600; return cache }()
    private static let queue: OperationQueue = { let queue = OperationQueue(); queue.maxConcurrentOperationCount = 4; queue.qualityOfService = .userInitiated; return queue }()

    // Returns the image if it is there already. Otherwise it follows later, unless it isn't needed anymore by then.
    static func image(_ path: String, isNeeded: @escaping @MainActor () -> Bool, then show: @escaping @MainActor (NSImage) -> Void) -> NSImage? {
        if let image = cache.object(forKey: path as NSString) { return image }
        queue.addOperation {
            guard DispatchQueue.main.sync(execute: { MainActor.assumeIsolated(isNeeded) }) else { return }
            avoidCloudDownloads()
            guard let image = SimilarPhotos.thumbnail(path, 80)?.image else { return }
            let result = UncheckedBox(NSImage(cgImage: image, size: NSSize(width: image.width / 2, height: image.height / 2)))
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    cache.setObject(result.value, forKey: path as NSString)
                    if isNeeded() { show(result.value) }
                }
            }
        }
        return nil
    }
}
