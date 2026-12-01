import AppKit
import QuartzCore

/// A stroked path with a dark halo underneath, so thin guides stay visible on any photo.
nonisolated final class GuideLayer: CALayer {
    private let halo = CAShapeLayer()
    private let line = CAShapeLayer()

    var path: CGPath? {
        didSet {
            halo.path = path
            line.path = path
        }
    }

    var lineColor: CGColor = .white {
        didSet { line.strokeColor = lineColor }
    }

    var lineWidth: CGFloat = 1 {
        didSet {
            line.lineWidth = lineWidth
            halo.lineWidth = lineWidth + 2
        }
    }

    var haloOpacity: Float = 0.45 {
        didSet { halo.opacity = haloOpacity }
    }

    init(lineWidth: CGFloat = 1, dashed: Bool = false) {
        super.init()
        for shape in [halo, line] {
            shape.fillColor = nil
            shape.lineCap = .butt
            shape.lineJoin = .round
            shape.actions = Self.noActions
            if dashed { shape.lineDashPattern = [6, 5] }
            addSublayer(shape)
        }
        halo.strokeColor = CGColor(gray: 0, alpha: 1)
        halo.opacity = haloOpacity
        line.strokeColor = lineColor
        self.lineWidth = lineWidth
        line.lineWidth = lineWidth
        halo.lineWidth = lineWidth + 2
        actions = Self.noActions
    }

    override init(layer: Any) { super.init(layer: layer) }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSublayers() {
        super.layoutSublayers()
        halo.frame = bounds
        line.frame = bounds
    }

    nonisolated(unsafe) static let noActions: [String: CAAction] = [
        "position": NSNull(), "bounds": NSNull(), "frame": NSNull(), "path": NSNull(), "hidden": NSNull(),
        "contents": NSNull(), "opacity": NSNull(), "transform": NSNull(), "strokeColor": NSNull(),
        "fillColor": NSNull(), "sublayers": NSNull(), "backgroundColor": NSNull(),
    ]
}

/// A draggable corner. Always the same size on screen, whatever the zoom level.
nonisolated final class HandleLayer: CALayer {
    enum State { case normal, hovered, selected, dragging }

    static let radius: CGFloat = 8

    private let halo = CAShapeLayer()
    private let ring = CAShapeLayer()
    private let dot = CAShapeLayer()

    var state: State = .normal { didSet { if state != oldValue { applyState() } } }
    var tint: CGColor = NSColor.controlAccentColor.cgColor { didSet { applyState() } }

    override init() {
        super.init()
        let size: CGFloat = 40
        bounds = CGRect(x: 0, y: 0, width: size, height: size)
        actions = GuideLayer.noActions
        for shape in [halo, ring, dot] {
            shape.frame = bounds
            shape.actions = GuideLayer.noActions
            addSublayer(shape)
        }
        halo.fillColor = nil
        halo.strokeColor = CGColor(gray: 0, alpha: 0.55)
        halo.lineWidth = 4.5
        ring.strokeColor = CGColor(gray: 1, alpha: 1)
        ring.lineWidth = 2
        dot.fillColor = CGColor(gray: 1, alpha: 1)
        dot.strokeColor = CGColor(gray: 0, alpha: 0.6)
        dot.lineWidth = 0.5
        applyState()
    }

    override init(layer: Any) { super.init(layer: layer) }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func circle(_ r: CGFloat) -> CGPath {
        CGPath(ellipseIn: CGRect(x: bounds.midX - r, y: bounds.midY - r, width: 2 * r, height: 2 * r), transform: nil)
    }

    private func applyState() {
        let r = state == .hovered || state == .dragging ? Self.radius + 2 : Self.radius
        halo.path = circle(r)
        ring.path = circle(r)
        dot.path = circle(1.25)
        let fillAlpha: CGFloat = switch state {
        case .normal: 0.35
        case .hovered: 0.6
        case .selected: 0.9
        case .dragging: 0.15
        }
        ring.fillColor = tint.copy(alpha: fillAlpha)
        dot.isHidden = state != .dragging && state != .selected
    }
}

/// Magnified view around the handle being dragged, with the grid edges that meet there.
nonisolated final class LoupeLayer: CALayer {
    static let diameter: CGFloat = 140

    private let clip = CALayer()
    private let content = CALayer()
    private let edges = GuideLayer(lineWidth: 1.5)
    private let reticle = GuideLayer(lineWidth: 1)
    private weak var currentImage: CGImage?

    override init() {
        super.init()
        let d = Self.diameter
        bounds = CGRect(x: 0, y: 0, width: d, height: d)
        actions = GuideLayer.noActions
        shadowColor = CGColor(gray: 0, alpha: 1)
        shadowOpacity = 0.4
        shadowRadius = 10
        shadowOffset = .zero
        shadowPath = CGPath(ellipseIn: bounds, transform: nil)

        clip.frame = bounds
        clip.cornerRadius = d / 2
        clip.masksToBounds = true
        clip.backgroundColor = CGColor(gray: 0.15, alpha: 1)
        clip.borderColor = CGColor(gray: 1, alpha: 0.95)
        clip.borderWidth = 2
        clip.actions = GuideLayer.noActions
        addSublayer(clip)

        content.magnificationFilter = .nearest
        content.minificationFilter = .linear
        content.contentsGravity = .resize
        content.actions = GuideLayer.noActions
        clip.addSublayer(content)

        edges.frame = bounds
        reticle.frame = bounds
        reticle.lineColor = CGColor(gray: 1, alpha: 1)
        clip.addSublayer(edges)
        clip.addSublayer(reticle)

        let c = CGPoint(x: d / 2, y: d / 2)
        let path = CGMutablePath()
        for (dx, dy) in [(1.0, 0.0), (-1.0, 0.0), (0.0, 1.0), (0.0, -1.0)] {
            path.move(to: CGPoint(x: c.x + dx * 5, y: c.y + dy * 5))
            path.addLine(to: CGPoint(x: c.x + dx * 16, y: c.y + dy * 16))
        }
        reticle.path = path
    }

    override init(layer: Any) { super.init(layer: layer) }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// - Parameters:
    ///   - focus: The image point at the centre of the loupe.
    ///   - magnification: Loupe points per image pixel.
    func update(image: CGImage, imageSize: CGSize, focus: CGPoint, magnification m: CGFloat,
                quad: Quad, corner: Int, tint: CGColor) {
        if currentImage !== image {
            content.contents = image
            currentImage = image
        }
        let c = CGPoint(x: Self.diameter / 2, y: Self.diameter / 2)
        content.frame = CGRect(x: c.x - focus.x * m, y: c.y - focus.y * m,
                               width: imageSize.width * m, height: imageSize.height * m)
        func local(_ p: CGPoint) -> CGPoint { CGPoint(x: c.x + (p.x - focus.x) * m, y: c.y + (p.y - focus.y) * m) }
        let path = CGMutablePath()
        path.move(to: local(quad[(corner + 3) % 4]))
        path.addLine(to: local(quad[corner]))
        path.addLine(to: local(quad[(corner + 1) % 4]))
        edges.path = path
        edges.lineColor = tint
    }
}
