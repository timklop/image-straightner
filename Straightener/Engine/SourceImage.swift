import CoreImage
import ImageIO
import UniformTypeIdentifiers

/// A decoded photo, ready for editing. Built off the main thread.
nonisolated struct SourceImage: @unchecked Sendable {
    let id = UUID()
    /// Name shown in the title bar and used for exported files (without extension).
    let name: String
    /// The file it came from, when there is one.
    let fileURL: URL?
    /// Orientation-corrected size of the full-resolution image.
    let pixelSize: CGSize
    /// What the editor shows: the full image, or a reduced copy for very large photos.
    let display: CGImage
    /// Lazily decoded full-resolution image, extent at the origin.
    let fullImage: CIImage
    let pyramid: ImagePyramid
    /// RGB colour space used for rendering and export (the photo's own one when possible).
    let workingColorSpace: CGColorSpace
    let isDeep: Bool
    let typeIdentifier: String?
    let focalLength35mm: Double?
    /// EXIF/GPS/IPTC/TIFF metadata to carry over to exports (orientation already applied).
    let metadata: [CFString: Any]

    static let maximumDisplayDimension = 8192

    enum LoadError: LocalizedError {
        case unreadable
        case noImage

        var errorDescription: String? {
            switch self {
            case .unreadable: "The file isn’t an image format macOS can read."
            case .noImage: "No image was found."
            }
        }
    }

    static func load(contentsOf url: URL) throws -> SourceImage {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            throw LoadError.unreadable
        }
        return try load(from: source, name: url.deletingPathExtension().lastPathComponent, fileURL: url)
    }

    static func load(data: Data, name: String?) throws -> SourceImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            throw LoadError.unreadable
        }
        return try load(from: source, name: name ?? "Pasted Image", fileURL: nil)
    }

    static func load(from source: CGImageSource, name: String, fileURL: URL?) throws -> SourceImage {
        guard CGImageSourceGetType(source) != nil, CGImageSourceGetCount(source) > 0 else { throw LoadError.unreadable }
        let index = CGImageSourceGetPrimaryImageIndex(source)
        let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] ?? [:]
        guard let rawWidth = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let rawHeight = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              rawWidth > 0, rawHeight > 0 else { throw LoadError.unreadable }

        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)
            .flatMap { CGImagePropertyOrientation(rawValue: $0.uint32Value) } ?? .up
        let swapsAxes = [.left, .right, .leftMirrored, .rightMirrored].contains(orientation)
        let pixelSize = swapsAxes ? CGSize(width: rawHeight, height: rawWidth) : CGSize(width: rawWidth, height: rawHeight)

        let longest = max(rawWidth, rawHeight)
        let displayLimit = min(longest, maximumDisplayDimension)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: displayLimit,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let display = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary) else {
            throw LoadError.unreadable
        }

        let isFullResolution = display.width == Int(pixelSize.width) && display.height == Int(pixelSize.height)
        var full: CIImage
        if isFullResolution {
            full = CIImage(cgImage: display)
        } else if let raw = CGImageSourceCreateImageAtIndex(source, index, [kCGImageSourceShouldCacheImmediately: false] as CFDictionary) {
            full = CIImage(cgImage: raw).oriented(orientation)
        } else {
            throw LoadError.unreadable
        }
        full = full.transformed(by: CGAffineTransform(translationX: -full.extent.minX, y: -full.extent.minY))

        let colorSpace = Self.rgbColorSpace(for: display.colorSpace)
        let depth = (properties[kCGImagePropertyDepth] as? NSNumber)?.intValue ?? display.bitsPerComponent
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let focal = (exif?[kCGImagePropertyExifFocalLenIn35mmFilm] as? NSNumber)?.doubleValue

        var metadata: [CFString: Any] = [:]
        for key in [kCGImagePropertyExifDictionary, kCGImagePropertyGPSDictionary, kCGImagePropertyIPTCDictionary] {
            if let value = properties[key] { metadata[key] = value }
        }
        if var tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            tiff[kCGImagePropertyTIFFOrientation] = 1
            metadata[kCGImagePropertyTIFFDictionary] = tiff
        }

        let pyramid = ImagePyramid.build(from: display, fullWidth: pixelSize.width, colorSpace: colorSpace,
                                         context: WarpEngine.shared.context)

        return SourceImage(
            name: name,
            fileURL: fileURL,
            pixelSize: pixelSize,
            display: display,
            fullImage: full,
            pyramid: pyramid,
            workingColorSpace: colorSpace,
            isDeep: depth > 8,
            typeIdentifier: CGImageSourceGetType(source) as String?,
            focalLength35mm: (focal ?? 0) > 1 ? focal : nil,
            metadata: metadata
        )
    }

    private static func rgbColorSpace(for space: CGColorSpace?) -> CGColorSpace {
        if let space, space.model == .rgb, space.supportsOutput { return space }
        return CGColorSpace(name: CGColorSpace.sRGB)!
    }
}
