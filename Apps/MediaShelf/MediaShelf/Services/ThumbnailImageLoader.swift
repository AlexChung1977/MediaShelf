import Foundation
import ImageIO
import SwiftUI
#if os(macOS)
import AppKit
typealias PlatformImage = NSImage
#else
import UIKit
typealias PlatformImage = UIImage
#endif

extension Notification.Name {
    /// Posted when grid posters change. `userInfo["ids"]` holds the affected asset ids (a `Set<UUID>`);
    /// without it, any cell that still has no poster should look again.
    static let mediaShelfThumbnailsUpdated = Notification.Name("mediaShelfThumbnailsUpdated")
}

extension Image {
    init(platformImage: PlatformImage) {
        #if os(macOS)
        self.init(nsImage: platformImage)
        #else
        self.init(uiImage: platformImage)
        #endif
    }
}

/// Loads grid posters without touching the main thread and remembers them by asset id.
/// The JPEG is read and decoded on a background queue, so drawing a cell never decodes.
final class ThumbnailImageLoader: @unchecked Sendable {
    static let shared = ThumbnailImageLoader()

    private let cache = NSCache<NSString, PlatformImage>()
    private let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "MediaShelf.ThumbnailDecode"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 4
        return queue
    }()

    private init() {
        cache.countLimit = 4000
    }

    /// Synchronous, cheap: used to fill a cell before its first draw.
    func cachedImage(for assetID: UUID) -> PlatformImage? {
        cache.object(forKey: assetID.uuidString as NSString)
    }

    func invalidate(assetID: UUID) {
        cache.removeObject(forKey: assetID.uuidString as NSString)
    }

    func image(for assetID: UUID, path: String) async -> PlatformImage? {
        if let hit = cachedImage(for: assetID) { return hit }
        let decoded: PlatformImage? = await withCheckedContinuation { continuation in
            queue.addOperation {
                continuation.resume(returning: Self.decode(path: path))
            }
        }
        if let decoded {
            cache.setObject(decoded, forKey: assetID.uuidString as NSString)
        }
        return decoded
    }

    private static func decode(path: String) -> PlatformImage? {
        guard path.lowercased().hasSuffix(".jpg"),
              FileManager.default.fileExists(atPath: path),
              let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil)
        else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            // Decode now, on this queue, instead of lazily while the grid draws.
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 720,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        #if os(macOS)
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        #else
        return UIImage(cgImage: cgImage)
        #endif
    }
}
