import AppKit
import QuartzCore
import SwiftUI

struct OverlayStyle: Equatable {
    var gridDivisions = 4
    var extendEdges = true
    var dimOutside = true
    var showCrosshair = true
    var crosshairColor: NSColor = .systemPink
    var outputArea: OutputArea = .grid
}

/// The editor: shows the photo with the straightening grid on top.
/// Layer-based so zooming, panning and dragging stay smooth on very large images.
final class EditorCanvasView: NSView {
    private let model: EditorModel

    // Content
    private var source: SourceImage?
    private var quad = Quad(rect: .zero)
    private var style = OverlayStyle()

    // Viewport: viewPoint = imagePoint * scale + origin
    private var scale: CGFloat = 1
    private var origin: CGPoint = .zero
    private var isFitted = true

    // Interaction
    private enum Interaction {
        case idle
        case draggingHandle(index: Int, grabOffset: CGPoint, startQuad: Quad, startPoint: CGPoint)
        case panning(last: CGPoint)
    }
    private var interaction: Interaction = .idle
    private var hoveredHandle: Int?
    private var selectedHandle: Int?
    private var pointer: CGPoint?
    private var nudgeStartQuad: Quad?
    private var nudgeTask: Task<Void, Never>?
    private var trackingArea: NSTrackingArea?

    // Layers, bottom to top
    private let imageLayer = CALayer()
    private let dimLayer = CAShapeLayer()
    private let extensionLines = GuideLayer(lineWidth: 1, dashed: true)
    private let gridLines = GuideLayer(lineWidth: 1)
    private let outline = GuideLayer(lineWidth: 1.5)
    private let crosshair = GuideLayer(lineWidth: 1)
    private let handles = (0..<Quad.cornerCount).map { _ in HandleLayer() }
    private let loupe = LoupeLayer()
    private let dropHighlight = CAShapeLayer()
    private var placeholder: DropForwardingHostingView<EmptyStateView>?

    private static let handleHitRadius: CGFloat = 16

    init(model: EditorModel) {
        self.model = model
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        setUpLayers()
        setUpPlaceholder()
        registerForDraggedTypes(ImageImporter.acceptedDragTypes)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private var backingScale: CGFloat { window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2 }

    private func setUpLayers() {
        guard let root = layer else { return }
        root.masksToBounds = true

        imageLayer.contentsGravity = .resize
        imageLayer.minificationFilter = .trilinear
        imageLayer.magnificationFilter = .linear
        imageLayer.shadowColor = CGColor(gray: 0, alpha: 1)
        imageLayer.shadowOpacity = 0.3
        imageLayer.shadowRadius = 12
        imageLayer.shadowOffset = .zero
        imageLayer.actions = GuideLayer.noActions
        imageLayer.isHidden = true

        dimLayer.fillRule = .evenOdd
        dimLayer.fillColor = CGColor(gray: 0, alpha: 0.38)
        dimLayer.actions = GuideLayer.noActions

        extensionLines.lineColor = CGColor(gray: 1, alpha: 0.55)
        extensionLines.haloOpacity = 0.3
        gridLines.lineColor = CGColor(gray: 1, alpha: 0.75)
        gridLines.haloOpacity = 0.35

        dropHighlight.fillColor = nil
        dropHighlight.lineWidth = 4
        dropHighlight.actions = GuideLayer.noActions
        dropHighlight.isHidden = true

        loupe.isHidden = true

        for sublayer in [imageLayer, dimLayer, extensionLines, gridLines, outline, crosshair] as [CALayer] {
            root.addSublayer(sublayer)
        }
        handles.forEach { root.addSublayer($0) }
        root.addSublayer(loupe)
        root.addSublayer(dropHighlight)
        updateColors()
    }

    private func setUpPlaceholder() {
        let view = DropForwardingHostingView(rootView: EmptyStateView(
            open: { [weak self] in self?.model.presentOpenPanel() },
            paste: { [weak self] in self?.model.pasteFromClipboard() }
        ))
        view.dropTarget = self
        view.registerForDraggedTypes(ImageImporter.acceptedDragTypes)
        addSubview(view)
        placeholder = view
    }

    override func updateLayer() {
        layer?.backgroundColor = NSColor.underPageBackgroundColor.cgColor
        updateColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let accent = NSColor.controlAccentColor.cgColor
            outline.lineColor = quad.isValid ? accent : NSColor.systemRed.cgColor
            handles.forEach { $0.tint = accent }
            dropHighlight.strokeColor = accent
        }
        crosshair.lineColor = style.crosshairColor.cgColor
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if isFitted { fit() }
        refresh()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, window.firstResponder === window || window.firstResponder == nil else { return }
            window.makeFirstResponder(self)
        }
    }

    // MARK: State from the model

    func update(source newSource: SourceImage?, quad newQuad: Quad, style newStyle: OverlayStyle) {
        var needsRedraw = false
        if newSource?.id != source?.id {
            source = newSource
            imageLayer.contents = newSource?.display
            imageLayer.isHidden = newSource == nil
            placeholder?.isHidden = newSource != nil
            selectedHandle = nil
            hoveredHandle = nil
            interaction = .idle
            isFitted = true
            fit()
            needsRedraw = true
        }
        if newQuad != quad, !isDraggingHandle {
            quad = newQuad
            needsRedraw = true
        }
        if newStyle != style {
            style = newStyle
            updateColors()
            needsRedraw = true
        }
        if needsRedraw { refresh() }
    }

    /// Called when a new image is opened.
    func imageDidChange() {
        isFitted = true
        fit()
        refresh()
        window?.makeFirstResponder(self)
    }

    private var isDraggingHandle: Bool {
        if case .draggingHandle = interaction { return true }
        return false
    }

    // MARK: Viewport

    private func viewPoint(_ p: CGPoint) -> CGPoint {
        CGPoint(x: origin.x + p.x * scale, y: origin.y + p.y * scale)
    }

    private func imagePoint(_ v: CGPoint) -> CGPoint {
        CGPoint(x: (v.x - origin.x) / scale, y: (v.y - origin.y) / scale)
    }

    private var fitScale: CGFloat {
        guard let size = source?.pixelSize, size.width > 0, size.height > 0 else { return 1 }
        let padding: CGFloat = 36
        let available = CGSize(width: max(bounds.width - 2 * padding, 64), height: max(bounds.height - 2 * padding, 64))
        return min(available.width / size.width, available.height / size.height, 16 / backingScale)
    }

    private var maximumScale: CGFloat { 64 / backingScale }
    private var minimumScale: CGFloat { min(fitScale * 0.2, 1 / backingScale) }

    private func fit() {
        guard let size = source?.pixelSize else { return }
        scale = fitScale
        origin = CGPoint(x: (bounds.width - size.width * scale) / 2, y: (bounds.height - size.height * scale) / 2)
    }

    func zoomToFit() {
        guard source != nil else { return }
        isFitted = true
        fit()
        refresh()
    }

    func zoomToActualSize() { setZoom(deviceScale: 1) }

    /// Zooms so one image pixel covers `deviceScale` screen pixels.
    func setZoom(deviceScale: CGFloat) {
        zoom(by: (deviceScale / backingScale) / scale)
    }

    func zoom(by factor: CGFloat, around anchor: CGPoint? = nil) {
        guard source != nil, factor.isFinite, factor > 0 else { return }
        let anchor = anchor ?? CGPoint(x: bounds.midX, y: bounds.midY)
        let fixed = imagePoint(anchor)
        scale = min(max(scale * factor, minimumScale), maximumScale)
        origin = CGPoint(x: anchor.x - fixed.x * scale, y: anchor.y - fixed.y * scale)
        isFitted = false
        constrainOrigin()
        refresh()
    }

    private func pan(by delta: CGPoint) {
        guard source != nil else { return }
        origin = origin + delta
        isFitted = false
        constrainOrigin()
        refresh()
    }

    /// Keeps at least a sliver of the image on screen.
    private func constrainOrigin() {
        guard let size = source?.pixelSize else { return }
        let w = size.width * scale, h = size.height * scale
        let margin: CGFloat = 80
        origin.x = min(max(origin.x, margin - w), bounds.width - margin)
        origin.y = min(max(origin.y, margin - h), bounds.height - margin)
    }

    override func setFrameSize(_ newSize: NSSize) {
        let oldCenter = CGPoint(x: bounds.midX, y: bounds.midY)
        let anchor = imagePoint(oldCenter)
        super.setFrameSize(newSize)
        if isFitted {
            fit()
        } else {
            origin = CGPoint(x: newSize.width / 2 - anchor.x * scale, y: newSize.height / 2 - anchor.y * scale)
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        placeholder?.frame = bounds
        refresh()
    }

    // MARK: Drawing

    private func refresh() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for sublayer in [dimLayer, extensionLines, gridLines, outline, crosshair, dropHighlight] as [CALayer] {
            sublayer.frame = bounds
        }
        dropHighlight.path = CGPath(roundedRect: bounds.insetBy(dx: 3, dy: 3), cornerWidth: 10, cornerHeight: 10, transform: nil)
        updateImageLayer()
        updateGrid()
        updateHoverTarget()
        updateCrosshair()
        updateLoupe()
        CATransaction.commit()
        let zoom = scale * backingScale
        if source != nil, abs(model.status.zoom - zoom) > 1e-6 { model.status.zoom = zoom }
    }

    private func updateImageLayer() {
        guard let source else { return }
        let frame = CGRect(x: origin.x, y: origin.y, width: source.pixelSize.width * scale, height: source.pixelSize.height * scale)
        imageLayer.frame = frame
        imageLayer.shadowPath = CGPath(rect: CGRect(origin: .zero, size: frame.size), transform: nil)
        // Show crisp pixels when zoomed far in, like other photo editors.
        let devicePixelsPerTexel = scale * backingScale * source.pixelSize.width / CGFloat(source.display.width)
        imageLayer.magnificationFilter = devicePixelsPerTexel >= 3 ? .nearest : .linear
    }

    private func updateGrid() {
        let overlays: [CALayer] = [dimLayer, extensionLines, gridLines, outline] + handles
        guard source != nil else {
            overlays.forEach { $0.isHidden = true }
            return
        }
        overlays.forEach { $0.isHidden = false }

        let valid = quad.isValid
        let corners = quad.points.map(viewPoint)
        let polygon = CGMutablePath()
        polygon.addLines(between: corners)
        polygon.closeSubpath()
        outline.path = polygon
        effectiveAppearance.performAsCurrentDrawingAppearance {
            outline.lineColor = valid ? NSColor.controlAccentColor.cgColor : NSColor.systemRed.cgColor
        }

        if style.dimOutside, valid, style.outputArea == .grid {
            let dim = CGMutablePath()
            dim.addRect(bounds.insetBy(dx: -2, dy: -2))
            dim.addPath(polygon)
            dimLayer.path = dim
        } else {
            dimLayer.path = nil
        }

        let grid = CGMutablePath()
        if valid, style.gridDivisions > 1,
           let unitToImage = Homography(from: [CGPoint(x: 0, y: 0), CGPoint(x: 1, y: 0), CGPoint(x: 1, y: 1), CGPoint(x: 0, y: 1)],
                                        to: quad.points) {
            let n = style.gridDivisions
            for i in 1..<n {
                let t = Double(i) / Double(n)
                for (a, b) in [(CGPoint(x: t, y: 0), CGPoint(x: t, y: 1)), (CGPoint(x: 0, y: t), CGPoint(x: 1, y: t))] {
                    guard let pa = unitToImage.apply(a), let pb = unitToImage.apply(b) else { continue }
                    grid.move(to: viewPoint(pa))
                    grid.addLine(to: viewPoint(pb))
                }
            }
        }
        gridLines.path = grid

        let extensions = CGMutablePath()
        if style.extendEdges, valid {
            let area = bounds.insetBy(dx: -4, dy: -4)
            for i in 0..<4 {
                if let (a, b) = Self.clipLine(through: corners[i], corners[(i + 1) % 4], to: area) {
                    extensions.move(to: a)
                    extensions.addLine(to: b)
                }
            }
        }
        extensionLines.path = extensions

        for (i, handle) in handles.enumerated() {
            handle.position = corners[i]
            if case .draggingHandle(let index, _, _, _) = interaction, index == i {
                handle.state = .dragging
            } else if selectedHandle == i {
                handle.state = .selected
            } else if hoveredHandle == i {
                handle.state = .hovered
            } else {
                handle.state = .normal
            }
        }
    }

    /// Places the shared crosshair at the pointer, but only while it is over the grid and nothing is
    /// being dragged.
    private func updateHoverTarget() {
        guard let pointer, source != nil, case .idle = interaction, let geometry = model.geometry,
              let output = geometry.outputPoint(forImagePoint: imagePoint(pointer)),
              geometry.gridRect.insetBy(dx: -0.5, dy: -0.5).contains(output) else {
            model.setCrosshair(nil, from: .editor)
            return
        }
        model.setCrosshair(output, from: .editor)
    }

    /// Called by the model when the shared crosshair moves, from here or from the preview.
    func crosshairDidChange() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        updateCrosshair()
        CATransaction.commit()
    }

    /// Draws the crosshair warped onto the grid: the result's horizontal and vertical lines through
    /// the crosshair point, as they run through the photo's perspective.
    private func updateCrosshair() {
        guard style.showCrosshair, source != nil, case .idle = interaction,
              let point = model.crosshairPoint, let geometry = model.geometry else {
            crosshair.isHidden = true
            return
        }
        let size = geometry.size
        let lines = [
            (CGPoint(x: point.x, y: 0), CGPoint(x: point.x, y: size.height)),
            (CGPoint(x: 0, y: point.y), CGPoint(x: size.width, y: point.y)),
        ]
        let path = CGMutablePath()
        for (a, b) in lines {
            guard let (start, end) = geometry.imageSegment(from: a, to: b) else { continue }
            path.move(to: viewPoint(start))
            path.addLine(to: viewPoint(end))
        }
        crosshair.isHidden = path.isEmpty
        crosshair.path = path
        crosshair.lineColor = style.crosshairColor.cgColor
    }

    /// The corner the loupe magnifies: the one being dragged or nudged with the arrow keys.
    private var loupeCorner: Int? {
        if case .draggingHandle(let index, _, _, _) = interaction { return index }
        if nudgeStartQuad != nil { return selectedHandle }
        return nil
    }

    private func updateLoupe() {
        guard let index = loupeCorner, let source else {
            loupe.isHidden = true
            return
        }
        loupe.isHidden = false
        let magnification = max(scale, min(scale * 5, 24))
        let tint = effectiveAppearance.cgColor(NSColor.controlAccentColor)
        loupe.update(image: source.display, imageSize: source.pixelSize, focus: quad[index],
                     magnification: magnification, quad: quad, corner: index, tint: tint)

        // Sit diagonally away from the handle, on whichever side has room.
        let handlePoint = viewPoint(quad[index])
        let r = LoupeLayer.diameter / 2
        let offset = r + 34
        var center = CGPoint(x: handlePoint.x - offset, y: handlePoint.y - offset)
        if center.x - r < bounds.minX + 8 { center.x = handlePoint.x + offset }
        if center.y - r < bounds.minY + 8 { center.y = handlePoint.y + offset }
        center.x = min(max(center.x, bounds.minX + r + 8), bounds.maxX - r - 8)
        center.y = min(max(center.y, bounds.minY + r + 8), bounds.maxY - r - 8)
        loupe.position = center
    }

    /// The part of the infinite line through `a` and `b` that lies inside `rect`.
    private static func clipLine(through a: CGPoint, _ b: CGPoint, to rect: CGRect) -> (CGPoint, CGPoint)? {
        let d = CGPoint(x: b.x - a.x, y: b.y - a.y)
        var t0 = -CGFloat.infinity, t1 = CGFloat.infinity
        for (p, dp, lo, hi) in [(a.x, d.x, rect.minX, rect.maxX), (a.y, d.y, rect.minY, rect.maxY)] {
            if abs(dp) < 1e-9 {
                if p < lo || p > hi { return nil }
            } else {
                let ta = (lo - p) / dp, tb = (hi - p) / dp
                t0 = max(t0, min(ta, tb))
                t1 = min(t1, max(ta, tb))
            }
        }
        guard t0 < t1, t0.isFinite, t1.isFinite else { return nil }
        return (CGPoint(x: a.x + d.x * t0, y: a.y + d.y * t0), CGPoint(x: a.x + d.x * t1, y: a.y + d.y * t1))
    }

    // MARK: Mouse

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate,
                                                         .activeInActiveApp, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    private func location(of event: NSEvent) -> CGPoint {
        convert(event.locationInWindow, from: nil)
    }

    private func handle(at point: CGPoint) -> Int? {
        guard source != nil else { return nil }
        var best: (index: Int, distance: CGFloat)?
        for i in 0..<Quad.cornerCount {
            let d = viewPoint(quad[i]).distance(to: point)
            if d <= Self.handleHitRadius, d < (best?.distance ?? .infinity) { best = (i, d) }
        }
        return best?.index
    }

    override func mouseMoved(with event: NSEvent) {
        let p = location(of: event)
        pointer = p
        let hovered = handle(at: p)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if hovered != hoveredHandle {
            hoveredHandle = hovered
            updateGrid()
        }
        CATransaction.commit()
        updateHoverTarget()
        updateCursor()
        reportPointer()
    }

    override func mouseEntered(with event: NSEvent) {
        mouseMoved(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        pointer = nil
        hoveredHandle = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        updateGrid()
        CATransaction.commit()
        updateHoverTarget()
        model.status.cursor = nil
    }

    private func reportPointer() {
        guard source != nil, let pointer else {
            model.status.cursor = nil
            return
        }
        var p = imagePoint(pointer)
        if case .draggingHandle(let index, _, _, _) = interaction { p = quad[index] }
        model.status.cursor = p
    }

    override func cursorUpdate(with event: NSEvent) {
        updateCursor()
    }

    private func updateCursor() {
        guard source != nil else {
            NSCursor.arrow.set()
            return
        }
        switch interaction {
        case .panning, .draggingHandle:
            NSCursor.closedHand.set()
        case .idle:
            (hoveredHandle != nil ? NSCursor.openHand : NSCursor.crosshair).set()
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard source != nil else { return }
        let p = location(of: event)
        pointer = p
        if event.clickCount == 2, handle(at: p) == nil {
            isFitted ? setZoom(deviceScale: 1) : zoomToFit()
            return
        }
        if let index = handle(at: p) {
            selectedHandle = index
            let handlePoint = viewPoint(quad[index])
            interaction = .draggingHandle(index: index, grabOffset: handlePoint - p, startQuad: quad, startPoint: quad[index])
        } else {
            selectedHandle = nil
            interaction = .panning(last: p)
        }
        updateCursor()
        refresh()
    }

    override func mouseDragged(with event: NSEvent) {
        let p = location(of: event)
        pointer = p
        switch interaction {
        case .draggingHandle(let index, let grabOffset, _, let startPoint):
            var target = imagePoint(p + grabOffset)
            if event.modifierFlags.contains(.shift) {
                // Constrain to a horizontal or vertical move.
                if abs(target.x - startPoint.x) > abs(target.y - startPoint.y) {
                    target.y = startPoint.y
                } else {
                    target.x = startPoint.x
                }
            }
            var updated = quad
            updated[index] = target
            quad = updated
            model.setQuadInteractively(updated)
            refresh()
            reportPointer()
        case .panning(let last):
            interaction = .panning(last: p)
            pan(by: p - last)
        case .idle:
            break
        }
    }

    override func mouseUp(with event: NSEvent) {
        if case .draggingHandle(_, _, let startQuad, _) = interaction {
            interaction = .idle
            model.commitQuadEdit(from: startQuad, actionName: "Move Corner")
        } else {
            interaction = .idle
        }
        pointer = location(of: event)
        hoveredHandle = handle(at: location(of: event))
        updateCursor()
        refresh()
        reportPointer()
    }

    // Right or middle button drag always pans.
    override func rightMouseDown(with event: NSEvent) { interaction = .panning(last: location(of: event)); updateCursor() }
    override func rightMouseDragged(with event: NSEvent) { mouseDragged(with: event) }
    override func rightMouseUp(with event: NSEvent) { mouseUp(with: event) }
    override func otherMouseDown(with event: NSEvent) { interaction = .panning(last: location(of: event)); updateCursor() }
    override func otherMouseDragged(with event: NSEvent) { mouseDragged(with: event) }
    override func otherMouseUp(with event: NSEvent) { mouseUp(with: event) }

    override func scrollWheel(with event: NSEvent) {
        guard source != nil else { return }
        let p = location(of: event)
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if !event.hasPreciseScrollingDeltas {
            // A mouse wheel zooms; drag the image to pan.
            zoom(by: pow(1.12, event.scrollingDeltaY), around: p)
        } else if modifiers.contains(.command) || modifiers.contains(.option) {
            zoom(by: exp(event.scrollingDeltaY * 0.01), around: p)
        } else {
            pan(by: CGPoint(x: event.scrollingDeltaX, y: event.scrollingDeltaY))
        }
    }

    override func magnify(with event: NSEvent) {
        zoom(by: 1 + event.magnification, around: location(of: event))
    }

    override func smartMagnify(with event: NSEvent) {
        let p = location(of: event)
        if isFitted {
            zoom(by: (1 / backingScale) / scale, around: p)
        } else {
            zoomToFit()
        }
    }

    // MARK: Keyboard

    override func keyDown(with event: NSEvent) {
        guard source != nil else {
            super.keyDown(with: event)
            return
        }
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let step: CGFloat = modifiers.contains(.shift) ? 10 : (modifiers.contains(.option) ? 0.25 : 1)
        switch event.specialKey {
        case .leftArrow?: nudge(dx: -step, dy: 0)
        case .rightArrow?: nudge(dx: step, dy: 0)
        case .upArrow?: nudge(dx: 0, dy: -step)
        case .downArrow?: nudge(dx: 0, dy: step)
        case .tab?:
            selectedHandle = ((selectedHandle ?? -1) + 1) % Quad.cornerCount
            refresh()
        case .backTab?:
            selectedHandle = ((selectedHandle ?? Quad.cornerCount) + Quad.cornerCount - 1) % Quad.cornerCount
            refresh()
        default:
            if event.keyCode == 53, selectedHandle != nil { // Escape
                selectedHandle = nil
                refresh()
            } else {
                super.keyDown(with: event)
            }
        }
    }

    /// Arrow keys move the selected corner by image pixels; without a selection they pan.
    private func nudge(dx: CGFloat, dy: CGFloat) {
        guard let index = selectedHandle else {
            pan(by: CGPoint(x: -dx * 30, y: -dy * 30))
            return
        }
        if nudgeStartQuad == nil { nudgeStartQuad = quad }
        var updated = quad
        updated[index] = CGPoint(x: updated[index].x + dx, y: updated[index].y + dy)
        quad = updated
        model.setQuadInteractively(updated)
        refresh()
        // Group a burst of nudges into a single undo step.
        nudgeTask?.cancel()
        nudgeTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled, let self, let start = self.nudgeStartQuad else { return }
            self.nudgeStartQuad = nil
            self.model.commitQuadEdit(from: start, actionName: "Move Corner")
            self.refresh()
        }
    }

    // MARK: Clipboard (Edit menu)

    @objc func paste(_ sender: Any?) {
        model.pasteFromClipboard()
    }

    @objc func copy(_ sender: Any?) {
        model.copyResult()
    }

    // MARK: Drag and drop

    private func setDropHighlight(_ on: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dropHighlight.isHidden = !on
        CATransaction.commit()
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        setDropHighlight(true)
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        setDropHighlight(false)
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { true }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        setDropHighlight(false)
        model.importContents(of: sender.draggingPasteboard, failure: "The dropped item doesn’t contain an image.")
        return true
    }

    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        setDropHighlight(false)
    }
}

extension EditorCanvasView: NSMenuItemValidation {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(copy(_:)) { return model.canExport }
        return true
    }
}

extension NSAppearance {
    func cgColor(_ color: NSColor) -> CGColor {
        var result = color.cgColor
        performAsCurrentDrawingAppearance { result = color.cgColor }
        return result
    }
}

/// Hosts SwiftUI content while passing drops through to a view underneath.
final class DropForwardingHostingView<Content: View>: NSHostingView<Content> {
    weak var dropTarget: NSView?

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        dropTarget?.draggingEntered(sender) ?? []
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        dropTarget?.draggingUpdated(sender) ?? []
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        dropTarget?.draggingExited(sender)
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        dropTarget?.prepareForDragOperation(sender) ?? false
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        dropTarget?.performDragOperation(sender) ?? false
    }

    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        dropTarget?.concludeDragOperation(sender)
    }
}

struct EmptyStateView: View {
    let open: () -> Void
    let paste: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "building.columns")
                .font(.system(size: 56, weight: .ultraLight))
                .foregroundStyle(.secondary)
            VStack(spacing: 6) {
                Text("Drop a Photo to Straighten")
                    .font(.title2.weight(.semibold))
                Text("Drag an image here from Finder, Photos or a web browser,\nor paste one with ⌘V.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            HStack(spacing: 10) {
                Button("Open…", action: open)
                Button("Paste", action: paste)
            }
            .controlSize(.large)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Bridges the canvas into SwiftUI. Only this small view observes the fast-changing grid state.
struct EditorCanvas: NSViewRepresentable {
    let model: EditorModel
    let sourceID: UUID?
    let quad: Quad
    let style: OverlayStyle

    func makeNSView(context: Context) -> EditorCanvasView {
        let view = EditorCanvasView(model: model)
        model.canvas = view
        return view
    }

    func updateNSView(_ view: EditorCanvasView, context: Context) {
        view.update(source: model.source, quad: quad, style: style)
    }
}

struct EditorCanvasContainer: View {
    @Environment(EditorModel.self) private var model

    var body: some View {
        EditorCanvas(
            model: model,
            sourceID: model.source?.id,
            quad: model.quad,
            style: OverlayStyle(
                gridDivisions: model.gridDivisions,
                extendEdges: model.extendEdges,
                dimOutside: model.dimOutside,
                showCrosshair: model.showCrosshair,
                crosshairColor: model.crosshairColor,
                outputArea: model.outputArea
            )
        )
    }
}
