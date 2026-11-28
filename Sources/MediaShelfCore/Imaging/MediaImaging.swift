import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers

public struct StillImageInfo: Sendable, Equatable {
    public var pixelWidth: Int
    public var pixelHeight: Int
    public var hdrKind: HDRKind
    public var colorPrimaries: ColorPrimaries

    public init(pixelWidth: Int, pixelHeight: Int, hdrKind: HDRKind, colorPrimaries: ColorPrimaries) {
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.hdrKind = hdrKind
        self.colorPrimaries = colorPrimaries
    }
}

public struct VideoMediaInfo: Sendable, Equatable {
    public var hdrKind: HDRKind
    public var durationSeconds: Double?

    public init(hdrKind: HDRKind, durationSeconds: Double?) {
        self.hdrKind = hdrKind
        self.durationSeconds = durationSeconds
    }
}

public enum MediaImaging {
    /// Metadata only. HDR gain maps and the tagged color profile are enough to decide EDR later.
    public static func probeImage(url: URL) -> StillImageInfo? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return stillInfo(from: source)
    }

    public static func probeImage(data: Data) -> StillImageInfo? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return stillInfo(from: source)
    }

    public static func probeVideo(url: URL) async -> VideoMediaInfo? {
        let asset = AVURLAsset(url: url)
        do {
            let duration = try await asset.load(.duration)
            let seconds = duration.seconds.isFinite ? duration.seconds : nil
            let tracks = try await asset.loadTracks(withMediaType: .video)
            guard let track = tracks.first else {
                return VideoMediaInfo(hdrKind: .sdr, durationSeconds: seconds)
            }
            let descriptions = try await track.load(.formatDescriptions)
            let hdr = descriptions.first.map(hdrKind(from:)) ?? .sdr
            return VideoMediaInfo(hdrKind: hdr, durationSeconds: seconds)
        } catch {
            guard let seconds = FFmpegFrames.durationSeconds(url: url) else { return nil }
            return VideoMediaInfo(hdrKind: .sdr, durationSeconds: seconds)
        }
    }

    /// SDR JPEG for the library grid. Highlights stay in the full-screen viewer.
    public static func thumbnailJPEG(from data: Data, maxEdge: Int) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return jpegThumbnail(from: source, maxEdge: maxEdge)
    }

    public static func thumbnailJPEG(from url: URL, maxEdge: Int) -> Data? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return jpegThumbnail(from: source, maxEdge: maxEdge)
    }

    public static func videoPosterJPEG(url: URL, maxEdge: Int) async -> Data? {
        let asset = AVURLAsset(url: url)
        let duration = try? await asset.load(.duration)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxEdge, height: maxEdge)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 1.5, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 1.5, preferredTimescale: 600)
        if #available(macOS 15, iOS 18, *) {
            generator.dynamicRangePolicy = .forceSDR
        }
        var fallback: Data?
        for seconds in posterTimes(duration: duration?.seconds) {
            let time = CMTime(seconds: seconds, preferredTimescale: 600)
            guard let (image, _) = try? await generator.image(at: time) else { continue }
            let frame = flattenedSDR(image) ?? image
            guard let jpeg = jpegData(from: frame, quality: 0.8) else { continue }
            if isMostlyBlank(frame) {
                if fallback == nil { fallback = jpeg }
                continue
            }
            return jpeg
        }
        if let ffmpeg = FFmpegFrames.posterJPEG(url: url, maxEdge: maxEdge) {
            return ffmpeg
        }
        return fallback
    }

    /// True when a saved poster JPEG is nearly all black or all white.
    public static func posterJPEGIsMostlyBlank(_ data: Data) -> Bool {
        guard data.starts(with: [0xFF, 0xD8]),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return false }
        return isMostlyBlank(image)
    }

    /// Decode a still for the viewer. HDR expands above reference white only when requested.
    public static func displayImage(from data: Data, maxPixelEdge: Int, extendedRange: Bool) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions) else { return nil }
        return displayImage(from: source, maxPixelEdge: maxPixelEdge, extendedRange: extendedRange)
    }

    public static func displayImage(from url: URL, maxPixelEdge: Int, extendedRange: Bool) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions) else { return nil }
        return displayImage(from: source, maxPixelEdge: maxPixelEdge, extendedRange: extendedRange)
    }

    private static var sourceOptions: CFDictionary {
        [kCGImageSourceShouldCache: false] as CFDictionary
    }

    private static func displayImage(from source: CGImageSource, maxPixelEdge: Int, extendedRange: Bool) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixelEdge),
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceDecodeRequest: extendedRange ? kCGImageSourceDecodeToHDR : kCGImageSourceDecodeToSDR,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private static func stillInfo(from source: CGImageSource) -> StillImageInfo? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return nil
        }
        let width = properties[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height = properties[kCGImagePropertyPixelHeight] as? Int ?? 0
        guard width > 0, height > 0 else { return nil }

        let profile = (properties[kCGImagePropertyProfileName] as? String)?.lowercased() ?? ""
        let primaries = colorPrimaries(from: profile)
        let hdr = hdrKind(from: source, profile: profile)
        return StillImageInfo(pixelWidth: width, pixelHeight: height, hdrKind: hdr, colorPrimaries: primaries)
    }

    private static func hdrKind(from source: CGImageSource, profile: String) -> HDRKind {
        if #available(macOS 15, iOS 18, *) {
            if CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, kCGImageAuxiliaryDataTypeISOGainMap) != nil {
                return .isoGainMap
            }
        }
        if CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, kCGImageAuxiliaryDataTypeHDRGainMap) != nil {
            return .gainMap
        }
        if profile.contains("hlg") { return .hlg }
        if profile.contains("2084") || profile.contains("pq") { return .pq }
        return .sdr
    }

    private static func colorPrimaries(from profile: String) -> ColorPrimaries {
        if profile.contains("adobe") { return .adobeRGB }
        if profile.contains("2020") || profile.contains("2100") { return .rec2020 }
        if profile.contains("p3") { return .displayP3 }
        if profile.contains("srgb") || profile.contains("iec61966") { return .srgb }
        return .unknown
    }

    private static func hdrKind(from description: CMFormatDescription) -> HDRKind {
        let subtype = CMFormatDescriptionGetMediaSubType(description)
        // 'dvh1', 'dvhe', and 'dav1' are Dolby Vision sample types.
        let dolby: Set<FourCharCode> = [
            kCMVideoCodecType_DolbyVisionHEVC,
            0x6476_6865,
            0x6461_7631,
        ]
        if dolby.contains(subtype) { return .dolbyVision }
        let extensions = CMFormatDescriptionGetExtensions(description) as NSDictionary?
        let transfer = extensions?[kCMFormatDescriptionExtension_TransferFunction] as? String ?? ""
        if transfer == (kCVImageBufferTransferFunction_ITU_R_2100_HLG as String) { return .hlg }
        if transfer == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String) { return .pq }
        return .sdr
    }

    private static func jpegThumbnail(from source: CGImageSource, maxEdge: Int) -> Data? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maxEdge),
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCache: false,
            kCGImageSourceDecodeRequest: kCGImageSourceDecodeToSDR,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return jpegData(from: image, quality: 0.82)
    }

    /// Times that usually hold a real picture: past a black/white lead-in, then earlier fallbacks.
    private static func posterTimes(duration seconds: Double?) -> [Double] {
        guard let seconds, seconds.isFinite, seconds > 0.05 else { return [0] }
        let end = max(seconds - 0.05, 0)
        let times = [
            min(max(seconds * 0.25, 0.5), end),
            min(1, end),
            min(seconds * 0.1, end),
            min(3, end),
            min(max(seconds * 0.5, 0), end),
            min(5, end),
            0,
        ]
        var unique: [Double] = []
        for time in times where time >= 0 && time <= end {
            if unique.contains(where: { abs($0 - time) < 0.08 }) == false {
                unique.append(time)
            }
        }
        return unique.isEmpty ? [0] : unique
    }

    /// Samples a coarse grid; rejects near-solid black or white frames (fade-in / flash / empty slate).
    static func isMostlyBlank(_ image: CGImage) -> Bool {
        let sampleEdge = 32
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil,
                width: sampleEdge,
                height: sampleEdge,
                bitsPerComponent: 8,
                bytesPerRow: sampleEdge * 4,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else { return false }
        context.interpolationQuality = .low
        context.draw(image, in: CGRect(x: 0, y: 0, width: sampleEdge, height: sampleEdge))
        guard let data = context.data else { return false }
        let bytes = data.bindMemory(to: UInt8.self, capacity: sampleEdge * sampleEdge * 4)
        var sum = 0.0
        var sumSquares = 0.0
        let count = Double(sampleEdge * sampleEdge)
        for i in 0..<(sampleEdge * sampleEdge) {
            let o = i * 4
            let luma = 0.2126 * Double(bytes[o]) + 0.7152 * Double(bytes[o + 1]) + 0.0722 * Double(bytes[o + 2])
            sum += luma
            sumSquares += luma * luma
        }
        let mean = sum / count
        let variance = max(0, sumSquares / count - mean * mean)
        // Flat black fade, flat white flash, or nearly empty ProRes alpha slate.
        if variance < 180 {
            if mean < 18 || mean > 235 { return true }
        }
        if variance < 40 { return true }
        return false
    }

    private static func flattenedSDR(_ image: CGImage) -> CGImage? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: space,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
              )
        else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    private static func jpegData(from image: CGImage, quality: CGFloat) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else { return nil }
        let properties = [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
        CGImageDestinationAddImage(destination, image, properties)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}
