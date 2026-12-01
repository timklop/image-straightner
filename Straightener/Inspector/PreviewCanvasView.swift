import AppKit
import QuartzCore
import SwiftUI

/// The straightened result, small. Shows a crosshair to check verticals and horizontals,
/// and can be dragged out to Finder or other apps.
final class PreviewCanvasView: NSView, NSDraggingSource {
    private let model: EditorModel

    private let checkerLayer = CALayer()
    private let imageLayer = CALayer()
    private let gridFrame = GuideLayer(lineWidth: 1, dashed: true)
    private let crosshair = GuideLayer(lineWidth: 1)
    private let dropHighlight = CAShapeLayer()

    private var image: CGImage?
    private var outputSize: CGSize = .zero
    private var gridRect: CGRect?
    private var showCrosshair = true
    private var crosshairColor: NSColor = .systemPink
    private var pointer: CGPoint?
    private var imageRect: CGRect = .zero
    private var mouseDownPoint: CGPoint?
    private var trackingArea: NSTrackingArea?

    init(model: EditorModel) {
        self.model = model
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        guard let root = layer else { return }
        root.masksToBounds = true

        checkerLayer.backgroundColor = NSColor(patternImage: Self.checkerboard).cgColor
        checkerLayer.actions = GuideLayer.noActions
        imageLayer.contentsGravity = .resize
        imageLayer.minificationFilter = .trilinear
        imageLayer.actions = GuideLayer.noActions
        gridFrame.lineColor = CGColor(gray: 1, alpha: 0.7)
        gridFrame.haloOpacity = 0.35
        dropHighlight.fillColor = nil
        dropHighlight.lineWidth = 3
        dropHighlight.isHidden = true
        dropHighlight.actions = GuideLayer.noActions
        for sublayer in [checkerLayer, imageLayer, gridFrame, crosshair, dropHighlight] as [CALayer] {
            root.addSublayer(sublayer)
        }
        registerForDraggedTypes(ImageImporter.acceptedDragTypes)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private var backingScale: CGFloat { window?.backingScaleFactor ?? 2 }

    func update(image newImage: CGImage?, outputSize newSize: CGSize, gridRect newGridRect: CGRect?,
                showCrosshair show: Bool, crosshairColor color: NSColor) {
        image = newImage
        outputSize = newSize
        gridRect = newGridRect
        showCrosshair = show
        crosshairColor = color
        imageLayer.contents = newImage
        refresh()
    }

    override func updateLayer() {
        layer?.backgroundColor = NSColor.underPageBackgroundColor.cgColor
        dropHighlight.strokeColor = effectiveAppearance.cgColor(.controlAccentColor)
    }

    override func layout() {
        super.layout()
        let longest = max(bounds.width, bounds.height) * backingScale
        if longest > 0 { model.previewPixelSize = Double(longest) }
        refresh()
    }

    private func refresh() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        let area = bounds.insetBy(dx: 12, dy: 12)
        if outputSize.width > 0, outputSize.height > 0, image != nil, area.width > 0, area.height > 0 {
            let s = min(area.width / outputSize.width, area.height / outputSize.height)
            let size = CGSize(width: outputSize.width * s, height: outputSize.height * s)
            imageRect = CGRect(x: ((bounds.width - size.width) / 2 * backingScale).rounded() / backingScale,
                               y: ((bounds.height - size.height) / 2 * backingScale).rounded() / backingScale,
                               width: size.width, height: size.height)
            checkerLayer.isHidden = false
            imageLayer.isHidden = false
        } else {
            imageRect = .zero
            checkerLayer.isHidden = true
            imageLayer.isHidden = true
        }
        checkerLayer.frame = imageRect
        imageLayer.frame = imageRect

        for sublayer in [gridFrame, crosshair, dropHighlight] as [CALayer] { sublayer.frame = bounds }
        dropHighlight.path = CGPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), cornerWidth: 6, cornerHeight: 6, transform: nil)

        if let gridRect, !imageRect.isEmpty, outputSize.width > 0 {
            let s = imageRect.width / outputSize.width
            let r = CGRect(x: imageRect.minX + gridRect.minX * s, y: imageRect.minY + gridRect.minY * s,
                           width: gridRect.width * s, height: gridRect.height * s)
            gridFrame.path = CGPath(rect: r, transform: nil)
            gridFrame.isHidden = false
        } else {
            gridFrame.isHidden = true
        }

        updateCrosshair()
    }

    /// Called by the model when the shared crosshair moves, from here or from the editor.
    func crosshairDidChange() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        updateCrosshair()
        CATransaction.commit()
    }

    /// Draws the shared crosshair as straight lines across the result.
    private func updateCrosshair() {
        guard showCrosshair, let point = model.crosshairPoint, !imageRect.isEmpty, outputSize.width > 0 else {
            crosshair.isHidden = true
            return
        }
        let s = imageRect.width / outputSize.width
        let p = CGPoint(x: imageRect.minX + point.x * s, y: imageRect.minY + point.y * s)
        guard imageRect.insetBy(dx: -1, dy: -1).contains(p) else {
            crosshair.isHidden = true
            return
        }
        crosshair.isHidden = false
        crosshair.lineColor = crosshairColor.cgColor
        // Centre the 1 pt line on the pixel grid so it renders crisply.
        let x = (p.x * backingScale).rounded(.down) / backingScale + 0.5 / backingScale
        let y = (p.y * backingScale).rounded(.down) / backingScale + 0.5 / backingScale
        let path = CGMutablePath()
        path.move(to: CGPoint(x: x, y: imageRect.minY))
        path.addLine(to: CGPoint(x: x, y: imageRect.maxY))
        path.move(to: CGPoint(x: imageRect.minX, y: y))
        path.addLine(to: CGPoint(x: imageRect.maxX, y: y))
        crosshair.path = path
    }

    // MARK: Pointer

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate,
                                                         .activeInActiveApp, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        pointer = convert(event.locationInWindow, from: nil)
        updateHoverTarget()
        updateCursor()
    }

    /// Places the shared crosshair at the pointer while it is over the result.
    private func updateHoverTarget() {
        guard let pointer, imageRect.contains(pointer), outputSize.width > 0 else {
            model.setCrosshair(nil, from: .preview)
            model.status.cursor = nil
            return
        }
        let s = outputSize.width / imageRect.width
        let output = CGPoint(x: (pointer.x - imageRect.minX) * s, y: (pointer.y - imageRect.minY) * s)
        model.setCrosshair(output, from: .preview)
        // Report which pixel of the original photo this is.
        model.status.cursor = model.geometry?.imagePoint(forOutputPoint: output)
    }

    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }

    override func mouseExited(with event: NSEvent) {
        pointer = nil
        updateHoverTarget()
    }

    override func cursorUpdate(with event: NSEvent) { updateCursor() }

    private func updateCursor() {
        if let pointer, imageRect.contains(pointer) {
            NSCursor.crosshair.set()
        } else {
            NSCursor.arrow.set()
        }
    }

    // MARK: Dragging the result out

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        mouseDownPoint = p
        pointer = p
        updateHoverTarget()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = mouseDownPoint, imageRect.contains(start), let image else { return }
        let p = convert(event.locationInWindow, from: nil)
        guard start.distance(to: p) > 4, let writer = model.makeResultDragWriter() else { return }
        mouseDownPoint = nil
        let item = NSDraggingItem(pasteboardWriter: writer)
        item.setDraggingFrame(imageRect, contents: NSImage(cgImage: image, size: imageRect.size))
        beginDraggingSession(with: [item], event: event, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        mouseDownPoint = nil
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? .copy : []
    }

    // MARK: Dropping an image in

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard sender.draggingSource as? PreviewCanvasView !== self else { return [] }
        dropHighlight.isHidden = false
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { dropHighlight.isHidden = true }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        dropHighlight.isHidden = true
        model.importContents(of: sender.draggingPasteboard, failure: "The dropped item doesn’t contain an image.")
        return true
    }

    override func concludeDragOperation(_ sender: NSDraggingInfo?) { dropHighlight.isHidden = true }

    @objc func paste(_ sender: Any?) { model.pasteFromClipboard() }
    @objc func copy(_ sender: Any?) { model.copyResult() }

    private static let checkerboard: NSImage = {
        let size = 16.0
        return NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            NSColor(white: 0.82, alpha: 1).setFill()
            rect.fill()
            NSColor(white: 0.68, alpha: 1).setFill()
            NSRect(x: 0, y: 0, width: size / 2, height: size / 2).fill()
            NSRect(x: size / 2, y: size / 2, width: size / 2, height: size / 2).fill()
            return true
        }
    }()
}

struct PreviewCanvas: NSViewRepresentable {
    let model: EditorModel
    let image: CGImage?
    let outputSize: CGSize
    let gridRect: CGRect?
    let showCrosshair: Bool
    let crosshairColor: NSColor

    func makeNSView(context: Context) -> PreviewCanvasView {
        let view = PreviewCanvasView(model: model)
        model.previewView = view
        return view
    }

    func updateNSView(_ view: PreviewCanvasView, context: Context) {
        view.update(image: image, outputSize: outputSize, gridRect: gridRect,
                    showCrosshair: showCrosshair, crosshairColor: crosshairColor)
    }
}
