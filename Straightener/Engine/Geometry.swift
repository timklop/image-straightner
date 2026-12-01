import CoreGraphics
import simd

// All geometry is expressed in image pixel coordinates of the full-resolution,
// orientation-corrected source image, with the origin at the top-left and y pointing down.

/// The four corners of the straightening grid. The corner roles define the orientation
/// of the result: `topLeft` ends up in the top-left corner of the output, and so on.
nonisolated struct Quad: Equatable, Sendable {
    var topLeft: CGPoint
    var topRight: CGPoint
    var bottomRight: CGPoint
    var bottomLeft: CGPoint

    static let cornerCount = 4

    init(topLeft: CGPoint, topRight: CGPoint, bottomRight: CGPoint, bottomLeft: CGPoint) {
        self.topLeft = topLeft
        self.topRight = topRight
        self.bottomRight = bottomRight
        self.bottomLeft = bottomLeft
    }

    init(rect: CGRect) {
        self.init(
            topLeft: CGPoint(x: rect.minX, y: rect.minY),
            topRight: CGPoint(x: rect.maxX, y: rect.minY),
            bottomRight: CGPoint(x: rect.maxX, y: rect.maxY),
            bottomLeft: CGPoint(x: rect.minX, y: rect.maxY)
        )
    }

    /// The grid placed on a freshly opened image.
    static func initial(for size: CGSize) -> Quad {
        let rect = CGRect(origin: .zero, size: size)
        return Quad(rect: rect.insetBy(dx: size.width * 0.12, dy: size.height * 0.12))
    }

    /// Corners in drawing order: top-left, top-right, bottom-right, bottom-left.
    var points: [CGPoint] { [topLeft, topRight, bottomRight, bottomLeft] }

    subscript(index: Int) -> CGPoint {
        get {
            switch index {
            case 0: topLeft
            case 1: topRight
            case 2: bottomRight
            default: bottomLeft
            }
        }
        set {
            switch index {
            case 0: topLeft = newValue
            case 1: topRight = newValue
            case 2: bottomRight = newValue
            default: bottomLeft = newValue
            }
        }
    }

    func map(_ transform: (CGPoint) -> CGPoint) -> Quad {
        Quad(topLeft: transform(topLeft), topRight: transform(topRight),
             bottomRight: transform(bottomRight), bottomLeft: transform(bottomLeft))
    }

    var centroid: CGPoint {
        CGPoint(x: (topLeft.x + topRight.x + bottomRight.x + bottomLeft.x) / 4,
                y: (topLeft.y + topRight.y + bottomRight.y + bottomLeft.y) / 4)
    }

    var area: Double {
        let p = points
        var sum = 0.0
        for i in 0..<4 {
            let a = p[i], b = p[(i + 1) % 4]
            sum += a.x * b.y - b.x * a.y
        }
        return abs(sum) / 2
    }

    /// A straightening grid must be a convex, non-degenerate quadrilateral (either winding).
    var isValid: Bool {
        guard area > 16 else { return false }
        let p = points
        var positive = 0, negative = 0
        for i in 0..<4 {
            let a = p[i], b = p[(i + 1) % 4], c = p[(i + 2) % 4]
            let cross = (b.x - a.x) * (c.y - b.y) - (b.y - a.y) * (c.x - b.x)
            if cross > 1e-9 { positive += 1 } else if cross < -1e-9 { negative += 1 }
        }
        return positive == 4 || negative == 4
    }

    var topLength: Double { topLeft.distance(to: topRight) }
    var bottomLength: Double { bottomLeft.distance(to: bottomRight) }
    var leftLength: Double { topLeft.distance(to: bottomLeft) }
    var rightLength: Double { topRight.distance(to: bottomRight) }

    /// Relabels the corners so the straightened result turns 90° clockwise.
    func rotatedClockwise() -> Quad {
        Quad(topLeft: bottomLeft, topRight: topLeft, bottomRight: topRight, bottomLeft: bottomRight)
    }

    /// Relabels the corners so the straightened result turns 90° counter-clockwise.
    func rotatedCounterclockwise() -> Quad {
        Quad(topLeft: topRight, topRight: bottomRight, bottomRight: bottomLeft, bottomLeft: topLeft)
    }

    /// Relabels the corners so the straightened result is mirrored left to right.
    func flippedHorizontally() -> Quad {
        Quad(topLeft: topRight, topRight: topLeft, bottomRight: bottomLeft, bottomLeft: bottomRight)
    }
}

nonisolated extension CGPoint {
    func distance(to other: CGPoint) -> Double { hypot(x - other.x, y - other.y) }
    static func + (a: CGPoint, b: CGPoint) -> CGPoint { CGPoint(x: a.x + b.x, y: a.y + b.y) }
    static func - (a: CGPoint, b: CGPoint) -> CGPoint { CGPoint(x: a.x - b.x, y: a.y - b.y) }
    static func * (a: CGPoint, s: CGFloat) -> CGPoint { CGPoint(x: a.x * s, y: a.y * s) }
}

// MARK: - Homography

/// A projective transform of the plane, acting on homogeneous column vectors (x, y, 1).
nonisolated struct Homography: Equatable, Sendable {
    var matrix: simd_double3x3

    init(matrix: simd_double3x3) { self.matrix = matrix }

    init(rows r0: SIMD3<Double>, _ r1: SIMD3<Double>, _ r2: SIMD3<Double>) {
        matrix = simd_double3x3(rows: [r0, r1, r2])
    }

    static let identity = Homography(matrix: matrix_identity_double3x3)

    static func translation(_ dx: Double, _ dy: Double) -> Homography {
        Homography(rows: [1, 0, dx], [0, 1, dy], [0, 0, 1])
    }

    static func scale(_ sx: Double, _ sy: Double) -> Homography {
        Homography(rows: [sx, 0, 0], [0, sy, 0], [0, 0, 1])
    }

    /// Mirrors the y axis of a space `height` tall (y-down ⇄ y-up).
    static func flipY(height: Double) -> Homography {
        Homography(rows: [1, 0, 0], [0, -1, height], [0, 0, 1])
    }

    /// `a * b` applies `b` first, then `a`.
    static func * (a: Homography, b: Homography) -> Homography {
        Homography(matrix: a.matrix * b.matrix)
    }

    /// The projective map taking each `source[i]` onto `destination[i]` (four point pairs).
    init?(from source: [CGPoint], to destination: [CGPoint]) {
        guard source.count == 4, destination.count == 4 else { return nil }
        // Hartley normalisation keeps the 8×8 system well conditioned for large pixel coordinates.
        let (ns, ts) = Homography.normalize(source)
        let (nd, td) = Homography.normalize(destination)

        var a = [[Double]](repeating: [Double](repeating: 0, count: 9), count: 8)
        for i in 0..<4 {
            let x = ns[i].x, y = ns[i].y, u = nd[i].x, v = nd[i].y
            a[2 * i] = [x, y, 1, 0, 0, 0, -u * x, -u * y, u]
            a[2 * i + 1] = [0, 0, 0, x, y, 1, -v * x, -v * y, v]
        }
        for col in 0..<8 {
            var pivot = col
            for row in col..<8 where abs(a[row][col]) > abs(a[pivot][col]) { pivot = row }
            guard abs(a[pivot][col]) > 1e-12 else { return nil }
            a.swapAt(col, pivot)
            for row in 0..<8 where row != col {
                let factor = a[row][col] / a[col][col]
                if factor == 0 { continue }
                for k in col..<9 { a[row][k] -= factor * a[col][k] }
            }
        }
        let h = (0..<8).map { a[$0][8] / a[$0][$0] }
        let normalized = Homography(rows: [h[0], h[1], h[2]], [h[3], h[4], h[5]], [h[6], h[7], 1])
        guard let tdInverse = td.inverse else { return nil }
        self = tdInverse * normalized * ts
    }

    private static func normalize(_ points: [CGPoint]) -> ([CGPoint], Homography) {
        let cx = points.map(\.x).reduce(0, +) / Double(points.count)
        let cy = points.map(\.y).reduce(0, +) / Double(points.count)
        let meanDistance = points.map { hypot($0.x - cx, $0.y - cy) }.reduce(0, +) / Double(points.count)
        let s = meanDistance > 1e-12 ? sqrt(2) / meanDistance : 1
        let t = Homography.scale(s, s) * Homography.translation(-cx, -cy)
        return (points.map { CGPoint(x: ($0.x - cx) * s, y: ($0.y - cy) * s) }, t)
    }

    /// The homogeneous weight of `p` after transformation. Points with a positive weight lie on
    /// the same side of the vanishing line as the grid; non-positive ones are "behind the camera".
    func weight(at p: CGPoint) -> Double {
        let r = matrix * SIMD3<Double>(Double(p.x), Double(p.y), 1)
        return r.z
    }

    func apply(_ p: CGPoint) -> CGPoint? {
        let r = matrix * SIMD3<Double>(Double(p.x), Double(p.y), 1)
        guard abs(r.z) > 1e-12 else { return nil }
        return CGPoint(x: r.x / r.z, y: r.y / r.z)
    }

    var inverse: Homography? {
        let det = matrix.determinant
        guard det.isFinite, abs(det) > 1e-300 else { return nil }
        return Homography(matrix: matrix.inverse)
    }

    /// Row `i` of the matrix.
    func row(_ i: Int) -> SIMD3<Double> {
        SIMD3(matrix[0][i], matrix[1][i], matrix[2][i])
    }

    /// Maps the segment from `a` to `b`, trimmed to the part whose weight is at least `minimumWeight`
    /// (points beyond that run off towards the vanishing line). Projective maps keep lines straight,
    /// so mapping the two ends is enough.
    func mapSegment(from a: CGPoint, to b: CGPoint, minimumWeight: Double) -> (CGPoint, CGPoint)? {
        let wa = weight(at: a), wb = weight(at: b)
        if wa < minimumWeight && wb < minimumWeight { return nil }
        var t0 = 0.0, t1 = 1.0
        if wa < minimumWeight { t0 = (minimumWeight - wa) / (wb - wa) }
        if wb < minimumWeight { t1 = (minimumWeight - wa) / (wb - wa) }
        let start = CGPoint(x: a.x + (b.x - a.x) * t0, y: a.y + (b.y - a.y) * t0)
        let end = CGPoint(x: a.x + (b.x - a.x) * t1, y: a.y + (b.y - a.y) * t1)
        guard let mappedStart = apply(start), let mappedEnd = apply(end) else { return nil }
        return (mappedStart, mappedEnd)
    }
}

// MARK: - Aspect ratio

nonisolated enum AspectRatioMode: String, CaseIterable, Identifiable, Sendable {
    /// Recover the real-world proportions from the perspective (Zhang & He, 2007).
    case automatic
    /// Use the longest horizontal and vertical edges of the grid, like the original tool.
    case gridEdges
    /// A ratio the user types in, e.g. the known width and height of a facade.
    case custom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .automatic: "Automatic"
        case .gridEdges: "Grid Edges"
        case .custom: "Custom"
        }
    }
}

nonisolated enum AspectEstimator {
    /// Width / height from the longest opposite edges.
    static func edgeAspect(of quad: Quad) -> Double {
        let w = max(quad.topLength, quad.bottomLength)
        let h = max(quad.leftLength, quad.rightLength)
        guard w > 0, h > 0 else { return 1 }
        return w / h
    }

    /// Estimates width / height of the real rectangle that was photographed as `quad`, assuming square
    /// pixels and a principal point at the image centre. The focal length comes from EXIF when known,
    /// otherwise it is solved from the two vanishing points, falling back to a typical 28 mm lens.
    static func perspectiveAspect(of quad: Quad, imageSize: CGSize, focalLength35mm: Double?) -> Double? {
        let u0 = imageSize.width / 2, v0 = imageSize.height / 2
        let diagonal = hypot(imageSize.width, imageSize.height)
        guard diagonal > 0 else { return nil }

        func homogeneous(_ p: CGPoint) -> SIMD3<Double> { SIMD3(Double(p.x), Double(p.y), 1) }
        let m1 = homogeneous(quad.topLeft)
        let m2 = homogeneous(quad.topRight)
        let m3 = homogeneous(quad.bottomLeft)
        let m4 = homogeneous(quad.bottomRight)

        let k2Denominator = dot(cross(m2, m4), m3)
        let k3Denominator = dot(cross(m3, m4), m2)
        guard abs(k2Denominator) > 1e-9, abs(k3Denominator) > 1e-9 else { return nil }
        let k2 = dot(cross(m1, m4), m3) / k2Denominator
        let k3 = dot(cross(m1, m4), m2) / k3Denominator
        let n2 = k2 * m2 - m1
        let n3 = k3 * m3 - m1

        let fullFrameDiagonal = 43.2666 // mm, the reference for "35 mm equivalent" focal lengths
        var f: Double
        if let focal = focalLength35mm, focal > 1 {
            f = focal / fullFrameDiagonal * diagonal
        } else if let estimate = estimateFocalLength(n2: n2, n3: n3, u0: u0, v0: v0),
                  estimate > 0.25 * diagonal, estimate < 6 * diagonal {
            f = estimate
        } else {
            f = 28 / fullFrameDiagonal * diagonal
        }
        f = max(f, 1)

        func norm2(_ n: SIMD3<Double>) -> Double {
            // |A⁻¹ n|², with A the camera intrinsics.
            let a = (n.x - u0 * n.z) / f
            let b = (n.y - v0 * n.z) / f
            return a * a + b * b + n.z * n.z
        }
        let ratioSquared = norm2(n2) / norm2(n3)
        guard ratioSquared.isFinite, ratioSquared > 0 else { return nil }
        let aspect = sqrt(ratioSquared)
        guard aspect > 0.02, aspect < 50 else { return nil }
        return aspect
    }

    private static func estimateFocalLength(n2: SIMD3<Double>, n3: SIMD3<Double>, u0: Double, v0: Double) -> Double? {
        // Near-parallel opposite sides leave the focal length undetermined.
        let scale2 = hypot(n2.x, n2.y), scale3 = hypot(n3.x, n3.y)
        guard scale2 > 0, scale3 > 0,
              abs(n2.z) * 1000 > scale2 / max(u0, v0, 1) || abs(n3.z) * 1000 > scale3 / max(u0, v0, 1) else { return nil }
        let denominator = n2.z * n3.z
        guard abs(denominator) > 1e-15 else { return nil }
        let x = n2.x * n3.x - (n2.x * n3.z + n2.z * n3.x) * u0 + n2.z * n3.z * u0 * u0
        let y = n2.y * n3.y - (n2.y * n3.z + n2.z * n3.y) * v0 + n2.z * n3.z * v0 * v0
        let f2 = -(x + y) / denominator
        guard f2.isFinite, f2 > 0 else { return nil }
        return sqrt(f2)
    }
}

// MARK: - Output layout

nonisolated enum OutputArea: String, CaseIterable, Identifiable, Sendable {
    /// Only the area inside the grid, like a perspective crop.
    case grid
    /// The whole photo, corrected with the grid's perspective.
    case wholeImage

    var id: String { rawValue }

    var title: String {
        switch self {
        case .grid: "Grid Only"
        case .wholeImage: "Entire Photo"
        }
    }
}

/// Where every pixel of the straightened result comes from.
nonisolated struct OutputGeometry: Equatable, Sendable {
    /// Pixel dimensions of the full-resolution result.
    var size: CGSize
    /// The rectangle the grid maps onto, in output pixels.
    var gridRect: CGRect
    /// Full-resolution image pixels → output pixels (both y-down).
    var imageToOutput: Homography
    /// Output pixels → full-resolution image pixels.
    var outputToImage: Homography

    static let maximumDimension: Double = 30_000
    static let maximumPixelCount: Double = 160_000_000

    static func make(quad: Quad, imageSize: CGSize, aspect: Double, area: OutputArea) -> OutputGeometry? {
        guard quad.isValid, aspect.isFinite, aspect > 0 else { return nil }

        // Size the grid so neither direction loses resolution compared with the source.
        let edgeWidth = max(quad.topLength, quad.bottomLength)
        let edgeHeight = max(quad.leftLength, quad.rightLength)
        var width = max(edgeWidth, edgeHeight * aspect)
        var height = width / aspect
        let largest = max(width, height)
        if largest > maximumDimension {
            width *= maximumDimension / largest
            height *= maximumDimension / largest
        }
        width = max(1, width.rounded())
        height = max(1, height.rounded())
        let gridRect = CGRect(x: 0, y: 0, width: width, height: height)

        guard var forward = Homography(from: quad.points, to: [
            CGPoint(x: 0, y: 0), CGPoint(x: width, y: 0),
            CGPoint(x: width, y: height), CGPoint(x: 0, y: height),
        ]) else { return nil }
        // Keep the grid on the positive side of the vanishing line; the warp kernel relies on it.
        if forward.weight(at: quad.centroid) < 0 { forward.matrix = -forward.matrix }

        switch area {
        case .grid:
            guard let inverse = forward.inverse else { return nil }
            return OutputGeometry(size: gridRect.size, gridRect: gridRect, imageToOutput: forward, outputToImage: inverse)

        case .wholeImage:
            // Drop the part of the photo that would be stretched towards infinity, then take the bounds.
            let minimumWeight = 0.2 * (quad.points.map { forward.weight(at: $0) }.min() ?? 0)
            guard minimumWeight > 0 else { return nil }
            let imagePolygon = [CGPoint.zero, CGPoint(x: imageSize.width, y: 0),
                                CGPoint(x: imageSize.width, y: imageSize.height), CGPoint(x: 0, y: imageSize.height)]
            let visible = clip(imagePolygon) { forward.weight(at: $0) - minimumWeight }
            var bounds = gridRect
            for point in visible {
                if let mapped = forward.apply(point) { bounds = bounds.union(CGRect(origin: mapped, size: .zero)) }
            }
            bounds = bounds.intersection(gridRect.insetBy(dx: -6 * width, dy: -6 * height))

            var s = 1.0
            if bounds.width * bounds.height > maximumPixelCount {
                s = sqrt(maximumPixelCount / (bounds.width * bounds.height))
            }
            s = min(s, maximumDimension / max(bounds.width, bounds.height))
            let fit = Homography.scale(s, s) * Homography.translation(-bounds.minX, -bounds.minY)
            let toOutput = fit * forward
            guard let inverse = toOutput.inverse else { return nil }
            let size = CGSize(width: max(1, (bounds.width * s).rounded(.up)), height: max(1, (bounds.height * s).rounded(.up)))
            let grid = CGRect(x: (gridRect.minX - bounds.minX) * s, y: (gridRect.minY - bounds.minY) * s,
                              width: gridRect.width * s, height: gridRect.height * s)
            return OutputGeometry(size: size, gridRect: grid, imageToOutput: toOutput, outputToImage: inverse)
        }
    }

    /// Where a source-image point lands in the result, if it lands anywhere.
    func outputPoint(forImagePoint p: CGPoint) -> CGPoint? {
        guard imageToOutput.weight(at: p) > 0 else { return nil }
        return imageToOutput.apply(p)
    }

    /// Where a point of the result comes from in the source image.
    func imagePoint(forOutputPoint p: CGPoint) -> CGPoint? {
        guard outputToImage.weight(at: p) > 0 else { return nil }
        return outputToImage.apply(p)
    }

    /// The source-image segment a straight segment of the result comes from: a line that is
    /// horizontal or vertical in the result follows the perspective in the photo.
    func imageSegment(from a: CGPoint, to b: CGPoint) -> (CGPoint, CGPoint)? {
        let reference = outputToImage.weight(at: CGPoint(x: gridRect.midX, y: gridRect.midY))
        guard reference > 0 else { return nil }
        return outputToImage.mapSegment(from: a, to: b, minimumWeight: reference * 1e-3)
    }

    /// Clips a convex polygon to the half-plane where the affine function `f` is non-negative.
    private static func clip(_ polygon: [CGPoint], keeping f: (CGPoint) -> Double) -> [CGPoint] {
        var result: [CGPoint] = []
        for i in polygon.indices {
            let a = polygon[i], b = polygon[(i + 1) % polygon.count]
            let fa = f(a), fb = f(b)
            if fa >= 0 { result.append(a) }
            if (fa >= 0) != (fb >= 0) {
                let t = fa / (fa - fb)
                result.append(CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t))
            }
        }
        return result
    }
}
