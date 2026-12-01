import CoreImage
import Metal

/// GPU perspective warping. A small Metal warp kernel applies an exact 3×3 homography; Core Image
/// handles tiling, colour management and large images on top of it.
nonisolated final class WarpEngine: @unchecked Sendable {
    static let shared = WarpEngine()

    let context: CIContext
    private let kernel: CIWarpKernel?
    let setupError: String?

    private static let kernelSource = """
    #include <CoreImage/CoreImage.h>
    using namespace metal;

    // r0, r1, r2 are the rows of the output → input homography (Core Image coordinates).
    [[stitchable]] float2 straightenWarp(float3 r0, float3 r1, float3 r2, coreimage::destination dest) {
        float3 p = float3(dest.coord(), 1.0);
        float w = dot(r2, p);
        // Points behind the vanishing line have no real source pixel: sample far outside the image.
        if (w <= 1.0e-12) { return float2(-1.0e9, -1.0e9); }
        return float2(dot(r0, p), dot(r1, p)) / w;
    }
    """

    private init() {
        if let device = MTLCreateSystemDefaultDevice() {
            context = CIContext(mtlDevice: device, options: [.name: "Straightener", .cacheIntermediates: false])
        } else {
            context = CIContext(options: [.name: "Straightener"])
        }
        do {
            let kernels = try CIKernel.kernels(withMetalString: Self.kernelSource)
            kernel = kernels.compactMap { $0 as? CIWarpKernel }.first
            setupError = kernel == nil ? "The warp kernel could not be created." : nil
        } catch {
            kernel = nil
            setupError = "The warp kernel failed to compile: \(error.localizedDescription)"
        }
    }

    /// Warps `image` into the output described by `geometry`.
    /// - Parameters:
    ///   - image: The source, with its extent at the origin.
    ///   - sourceScale: Size of `image` relative to the full-resolution source (1 = full resolution).
    ///   - outputScale: Size of the result relative to `geometry.size`.
    func warp(_ image: CIImage, sourceScale: Double, geometry: OutputGeometry, outputScale: Double) -> CIImage? {
        guard let kernel else { return nil }
        let outputWidth = max(1, (geometry.size.width * outputScale).rounded())
        let outputHeight = max(1, (geometry.size.height * outputScale).rounded())
        let sourceExtent = image.extent

        // Output (Core Image, y-up) → output pixels (y-down) → full output → image → source level → source (y-up).
        let toSource = Homography.flipY(height: sourceExtent.height)
            * Homography.scale(sourceScale, sourceScale)
            * geometry.outputToImage
            * Homography.scale(geometry.size.width / outputWidth, geometry.size.height / outputHeight)
            * Homography.flipY(height: outputHeight)

        let r0 = toSource.row(0), r1 = toSource.row(1), r2 = toSource.row(2)
        let readable = sourceExtent.insetBy(dx: -2, dy: -2)
        let output = kernel.apply(
            extent: CGRect(x: 0, y: 0, width: outputWidth, height: outputHeight),
            roiCallback: { _, rect in
                let corners = [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
                               CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.maxY)]
                var bounds = CGRect.null
                for corner in corners {
                    guard toSource.weight(at: corner) > 1e-12, let p = toSource.apply(corner) else { return readable }
                    bounds = bounds.union(CGRect(origin: p, size: .zero))
                }
                let needed = bounds.insetBy(dx: -2, dy: -2).intersection(readable)
                return needed.isNull ? CGRect(x: 0, y: 0, width: 1, height: 1) : needed
            },
            image: image,
            arguments: [
                CIVector(x: r0.x, y: r0.y, z: r0.z),
                CIVector(x: r1.x, y: r1.y, z: r1.z),
                CIVector(x: r2.x, y: r2.y, z: r2.z),
            ]
        )
        return output
    }

    /// Renders the full-resolution result.
    func renderFull(_ source: SourceImage, geometry: OutputGeometry, deep: Bool, opaqueBackground: CGColor? = nil) -> CGImage? {
        guard var image = warp(source.fullImage, sourceScale: 1, geometry: geometry, outputScale: 1) else { return nil }
        let rect = CGRect(origin: .zero, size: geometry.size)
        if let background = opaqueBackground {
            image = image.composited(over: CIImage(color: CIColor(cgColor: background)).cropped(to: rect))
        }
        return context.createCGImage(image, from: rect, format: deep ? .RGBA16 : .RGBA8, colorSpace: source.workingColorSpace)
    }

    /// Renders a quick, reduced-size result whose longest side is about `maxPixels`.
    func renderPreview(_ source: SourceImage, geometry: OutputGeometry, maxPixels: Double) -> CGImage? {
        let longest = max(geometry.size.width, geometry.size.height)
        let outputScale = min(1, maxPixels / longest)
        let level = source.pyramid.level(atLeast: outputScale)
        guard let image = warp(level.image, sourceScale: level.scale, geometry: geometry, outputScale: outputScale) else { return nil }
        return context.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: source.workingColorSpace)
    }
}

/// Pre-scaled copies of the source so previews sample from a level close to their own resolution.
nonisolated struct ImagePyramid: @unchecked Sendable {
    struct Level {
        let image: CIImage
        /// Size relative to the full-resolution source.
        let scale: Double
    }

    /// Ordered from largest to smallest.
    let levels: [Level]

    /// The smallest level that still has at least `scale` resolution.
    func level(atLeast scale: Double) -> Level {
        levels.last(where: { $0.scale >= scale * 0.98 }) ?? levels[0]
    }

    static func build(from base: CGImage, fullWidth: Double, colorSpace: CGColorSpace, context: CIContext) -> ImagePyramid {
        var current = CIImage(cgImage: base)
        var levels = [Level(image: current, scale: Double(base.width) / fullWidth)]
        while max(current.extent.width, current.extent.height) > 1200 {
            let half = current.clampedToExtent()
                .applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: 0.5, kCIInputAspectRatioKey: 1])
            let rect = CGRect(x: 0, y: 0, width: (current.extent.width / 2).rounded(.down), height: (current.extent.height / 2).rounded(.down))
            guard rect.width >= 1, rect.height >= 1,
                  let rendered = context.createCGImage(half, from: rect, format: .RGBA8, colorSpace: colorSpace) else { break }
            current = CIImage(cgImage: rendered)
            levels.append(Level(image: current, scale: rect.width / fullWidth))
        }
        return ImagePyramid(levels: levels)
    }
}
