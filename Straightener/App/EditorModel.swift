import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// Fast-changing canvas readouts, kept apart so pointer movement only redraws the status bar.
@Observable
final class CanvasStatus {
    /// Image pixel under the pointer.
    var cursor: CGPoint?
    /// Device pixels per image pixel.
    var zoom: Double = 1
}

struct AlertMessage: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

@Observable
final class EditorModel {
    static let shared = EditorModel()

    // MARK: Document

    private(set) var source: SourceImage?
    private(set) var quad = Quad(rect: .zero)
    private(set) var geometry: OutputGeometry?
    private(set) var aspect: Double = 1
    private(set) var preview: CGImage?
    private(set) var busyMessage: String?
    private(set) var recentFiles: [URL] = NSDocumentController.shared.recentDocumentURLs
    var alert: AlertMessage?

    // MARK: Settings (persisted)

    var aspectMode: AspectRatioMode = .automatic {
        didSet { Defaults.set(aspectMode.rawValue, "aspectMode"); recompute() }
    }
    var customAspectWidth: Double = 4 {
        didSet { Defaults.set(customAspectWidth, "customAspectWidth"); if aspectMode == .custom { recompute() } }
    }
    var customAspectHeight: Double = 3 {
        didSet { Defaults.set(customAspectHeight, "customAspectHeight"); if aspectMode == .custom { recompute() } }
    }
    var outputArea: OutputArea = .grid {
        didSet { Defaults.set(outputArea.rawValue, "outputArea"); recompute() }
    }
    var gridDivisions: Int = 4 {
        didSet { Defaults.set(gridDivisions, "gridDivisions") }
    }
    var extendEdges = true {
        didSet { Defaults.set(extendEdges, "extendEdges") }
    }
    var dimOutside = true {
        didSet { Defaults.set(dimOutside, "dimOutside") }
    }
    var showCrosshair = true {
        didSet { Defaults.set(showCrosshair, "showCrosshair") }
    }
    var crosshairColor: NSColor = .systemPink {
        didSet { Defaults.set(crosshairColor.hexString, "crosshairColor") }
    }
    var showInspector = true {
        didSet { Defaults.set(showInspector, "showInspector") }
    }
    var exportFormat: ExportFormat = .jpeg {
        didSet { Defaults.set(exportFormat.rawValue, "exportFormat") }
    }
    var exportQuality: Double = 0.92 {
        didSet { Defaults.set(exportQuality, "exportQuality") }
    }

    // MARK: Plumbing

    let status = CanvasStatus()
    @ObservationIgnored weak var canvas: EditorCanvasView?
    @ObservationIgnored weak var previewView: PreviewCanvasView?

    /// The crosshair's position in the straightened result (output pixels), shared by the editor,
    /// which draws it warped onto the grid, and the preview, which draws it straight.
    @ObservationIgnored private(set) var crosshairPoint: CGPoint?
    @ObservationIgnored private var crosshairOwner: CrosshairOwner?

    enum CrosshairOwner { case editor, preview }
    @ObservationIgnored private let previewRenderer = PreviewRenderer()
    @ObservationIgnored private var pasteboardProvider: PasteboardImageProvider?
    /// Longest side, in pixels, that the preview pane can show.
    @ObservationIgnored var previewPixelSize: Double = 900 {
        didSet {
            if abs(previewPixelSize - oldValue) / max(oldValue, 1) > 0.2 { schedulePreview() }
        }
    }

    private init() {
        let d = UserDefaults.standard
        if let raw = d.string(forKey: "aspectMode"), let value = AspectRatioMode(rawValue: raw) { aspectMode = value }
        if d.object(forKey: "customAspectWidth") != nil { customAspectWidth = max(0.001, d.double(forKey: "customAspectWidth")) }
        if d.object(forKey: "customAspectHeight") != nil { customAspectHeight = max(0.001, d.double(forKey: "customAspectHeight")) }
        if let raw = d.string(forKey: "outputArea"), let value = OutputArea(rawValue: raw) { outputArea = value }
        if d.object(forKey: "gridDivisions") != nil { gridDivisions = min(max(d.integer(forKey: "gridDivisions"), 1), 32) }
        if d.object(forKey: "extendEdges") != nil { extendEdges = d.bool(forKey: "extendEdges") }
        if d.object(forKey: "dimOutside") != nil { dimOutside = d.bool(forKey: "dimOutside") }
        if d.object(forKey: "showCrosshair") != nil { showCrosshair = d.bool(forKey: "showCrosshair") }
        if let hex = d.string(forKey: "crosshairColor"), let color = NSColor(hexString: hex) { crosshairColor = color }
        if d.object(forKey: "showInspector") != nil { showInspector = d.bool(forKey: "showInspector") }
        if let raw = d.string(forKey: "exportFormat"), let value = ExportFormat(rawValue: raw), ExportFormat.available.contains(value) {
            exportFormat = value
        }
        if d.object(forKey: "exportQuality") != nil { exportQuality = min(max(d.double(forKey: "exportQuality"), 0.1), 1) }
    }

    var hasImage: Bool { source != nil }
    var canExport: Bool { source != nil && geometry != nil }
    var isQuadValid: Bool { quad.isValid }

    var windowTitle: String { source?.name ?? "Straightener" }

    var windowSubtitle: String {
        guard let source else { return "" }
        var parts = ["\(Int(source.pixelSize.width)) × \(Int(source.pixelSize.height))"]
        if let id = source.typeIdentifier, let type = UTType(id), let ext = type.preferredFilenameExtension {
            parts.append(ext.uppercased())
        }
        return parts.joined(separator: " · ")
    }

    // MARK: Opening images

    func presentOpenPanel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = "Choose a photo to straighten"
        if let window = canvas?.window {
            panel.beginSheetModal(for: window) { response in
                if response == .OK, let url = panel.url { self.open(url) }
            }
        } else if panel.runModal() == .OK, let url = panel.url {
            open(url)
        }
    }

    func open(_ url: URL) {
        load([.file(url)], name: url.deletingPathExtension().lastPathComponent, failure: "The file couldn’t be opened.")
    }

    func pasteFromClipboard() {
        importContents(of: .general, failure: "There’s no image on the clipboard.")
    }

    /// Imports from a pasteboard. Must be called while the pasteboard is valid (e.g. during a drop).
    func importContents(of pasteboard: NSPasteboard, failure: String = "The image couldn’t be opened.") {
        let candidates = ImageImporter.candidates(from: pasteboard)
        guard !candidates.isEmpty else {
            alert = AlertMessage(title: "Nothing to Open", message: failure)
            return
        }
        load(candidates, name: nil, failure: failure)
    }

    private func load(_ candidates: [ImportCandidate], name: String?, failure: String) {
        busyMessage = "Opening…"
        Task {
            defer { busyMessage = nil }
            do {
                let image = try await ImageImporter.resolve(candidates, suggestedName: name)
                install(image)
            } catch {
                alert = AlertMessage(title: failure, message: error.localizedDescription)
            }
        }
    }

    private func install(_ image: SourceImage) {
        source = image
        quad = Quad.initial(for: image.pixelSize)
        preview = nil
        canvas?.window?.undoManager?.removeAllActions()
        if let url = image.fileURL {
            NSDocumentController.shared.noteNewRecentDocumentURL(url)
            recentFiles = NSDocumentController.shared.recentDocumentURLs
        }
        recompute()
        canvas?.imageDidChange()
    }

    func clearRecentFiles() {
        NSDocumentController.shared.clearRecentDocuments(nil)
        recentFiles = []
    }

    // MARK: Editing the grid

    /// Live update while a handle is being dragged.
    func setQuadInteractively(_ newQuad: Quad) {
        guard newQuad != quad else { return }
        quad = newQuad
        recompute()
    }

    /// Records a finished edit so it can be undone.
    func commitQuadEdit(from oldQuad: Quad, actionName: String) {
        guard oldQuad != quad else { return }
        registerUndo(restoring: oldQuad, actionName: actionName)
    }

    func resetGrid() {
        guard let source else { return }
        replaceQuad(with: Quad.initial(for: source.pixelSize), actionName: "Reset Grid")
    }

    func rotateResultClockwise() {
        replaceQuad(with: quad.rotatedClockwise(), actionName: "Rotate Right")
        if aspectMode == .custom { swap(&customAspectWidth, &customAspectHeight) }
    }

    func rotateResultCounterclockwise() {
        replaceQuad(with: quad.rotatedCounterclockwise(), actionName: "Rotate Left")
        if aspectMode == .custom { swap(&customAspectWidth, &customAspectHeight) }
    }

    func flipResultHorizontally() {
        replaceQuad(with: quad.flippedHorizontally(), actionName: "Flip Horizontal")
    }

    private func replaceQuad(with newQuad: Quad, actionName: String) {
        guard source != nil, newQuad != quad else { return }
        let old = quad
        quad = newQuad
        recompute()
        registerUndo(restoring: old, actionName: actionName)
    }

    private func registerUndo(restoring oldQuad: Quad, actionName: String) {
        guard let undoManager = canvas?.window?.undoManager else { return }
        let imageID = source?.id
        undoManager.registerUndo(withTarget: self) { model in
            MainActor.assumeIsolated {
                guard model.source?.id == imageID else { return }
                let current = model.quad
                model.quad = oldQuad
                model.recompute()
                model.registerUndo(restoring: current, actionName: actionName)
            }
        }
        undoManager.setActionName(actionName)
    }

    // MARK: Derived state

    private func recompute() {
        guard let source else {
            geometry = nil
            preview = nil
            return
        }
        let edges = AspectEstimator.edgeAspect(of: quad)
        switch aspectMode {
        case .automatic:
            aspect = AspectEstimator.perspectiveAspect(of: quad, imageSize: source.pixelSize,
                                                       focalLength35mm: source.focalLength35mm) ?? edges
        case .gridEdges:
            aspect = edges
        case .custom:
            aspect = customAspectWidth > 0 && customAspectHeight > 0 ? customAspectWidth / customAspectHeight : edges
        }
        geometry = OutputGeometry.make(quad: quad, imageSize: source.pixelSize, aspect: aspect, area: outputArea)
        schedulePreview()
    }

    private func schedulePreview() {
        guard let source, let geometry else { return }
        let maxPixels = previewPixelSize
        previewRenderer.render {
            ImageBox(WarpEngine.shared.renderPreview(source, geometry: geometry, maxPixels: maxPixels))
        } completion: { [weak self] box in
            guard let self, self.source?.id == source.id else { return }
            self.preview = box.image
        }
    }

    // MARK: Output

    func presentExportPanel() {
        guard let source, geometry != nil else { NSSound.beep(); return }
        let panel = NSSavePanel()
        let options = ExportOptionsModel(format: exportFormat, quality: exportQuality)
        panel.title = "Export Straightened Image"
        panel.prompt = "Export"
        panel.nameFieldLabel = "Export As:"
        panel.nameFieldStringValue = "\(source.name) straightened.\(options.format.fileExtension)"
        panel.allowedContentTypes = [options.format.type]
        panel.canSelectHiddenExtension = true
        panel.isExtensionHidden = false
        if let directory = source.fileURL?.deletingLastPathComponent() { panel.directoryURL = directory }
        options.onFormatChange = { [weak panel] format in panel?.allowedContentTypes = [format.type] }
        let accessory = NSHostingView(rootView: ExportAccessoryView(options: options))
        accessory.frame.size = accessory.fittingSize
        panel.accessoryView = accessory

        let handler: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            self.exportFormat = options.format
            self.exportQuality = options.quality
            self.export(to: url, format: options.format, quality: options.quality)
        }
        if let window = canvas?.window {
            panel.beginSheetModal(for: window, completionHandler: handler)
        } else {
            handler(panel.runModal())
        }
    }

    private func export(to url: URL, format: ExportFormat, quality: Double) {
        guard let source, let geometry else { return }
        busyMessage = "Exporting…"
        Task {
            defer { busyMessage = nil }
            do {
                try await Task.detached(priority: .userInitiated) {
                    try Exporter.write(source, geometry: geometry, to: url, format: format, quality: quality)
                }.value
            } catch {
                alert = AlertMessage(title: "The image couldn’t be exported.", message: error.localizedDescription)
            }
        }
    }

    /// Puts the full-resolution result on the clipboard (PNG and TIFF, encoded on demand).
    func copyResult() {
        guard let source, let geometry else { NSSound.beep(); return }
        busyMessage = "Copying…"
        Task {
            defer { busyMessage = nil }
            let box = await Task.detached(priority: .userInitiated) {
                ImageBox(WarpEngine.shared.renderFull(source, geometry: geometry, deep: false))
            }.value
            guard let image = box.image else {
                alert = AlertMessage(title: "The image couldn’t be copied.", message: "Rendering the result failed.")
                return
            }
            let provider = PasteboardImageProvider(image: image)
            let item = NSPasteboardItem()
            item.setDataProvider(provider, forTypes: [.png, .tiff])
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.writeObjects([item])
            pasteboardProvider = provider
        }
    }

    /// Creates the drag item used to drag the result out of the preview.
    func makeResultDragWriter() -> NSPasteboardWriting? {
        guard let source, let geometry else { return nil }
        let format: ExportFormat = .png
        let job = ResultFileJob(source: source, geometry: geometry, format: format,
                                fileName: "\(source.name) straightened.\(format.fileExtension)")
        return ResultPromiseProvider(job: job)
    }

    // MARK: Crosshair

    /// Moves the linked crosshair. Bypasses SwiftUI so it can follow the pointer at full frame rate.
    /// Clearing only takes effect for the view that placed it, so leaving one view while the pointer
    /// is already over the other doesn't hide the crosshair there.
    func setCrosshair(_ point: CGPoint?, from owner: CrosshairOwner) {
        if point == nil, crosshairOwner != owner { return }
        if point == crosshairPoint, (point == nil || crosshairOwner == owner) { return }
        crosshairPoint = point
        crosshairOwner = point == nil ? nil : owner
        canvas?.crosshairDidChange()
        previewView?.crosshairDidChange()
    }

    // MARK: View commands

    func zoomIn() { canvas?.zoom(by: 1.25) }
    func zoomOut() { canvas?.zoom(by: 0.8) }
    func zoomToFit() { canvas?.zoomToFit() }
    func zoomToActualSize() { canvas?.zoomToActualSize() }
}

/// Coalesces preview renders: at most one in flight, and only the newest request waits behind it.
final class PreviewRenderer {
    private var isRendering = false
    private var pending: (work: @Sendable () -> ImageBox, completion: (ImageBox) -> Void)?

    func render(_ work: @escaping @Sendable () -> ImageBox, completion: @escaping (ImageBox) -> Void) {
        if isRendering {
            pending = (work, completion)
            return
        }
        isRendering = true
        Task {
            let result = await Task.detached(priority: .userInitiated) { work() }.value
            completion(result)
            isRendering = false
            if let next = pending {
                pending = nil
                render(next.work, completion: next.completion)
            }
        }
    }
}

nonisolated struct ImageBox: @unchecked Sendable {
    let image: CGImage?
    init(_ image: CGImage?) { self.image = image }
}

private enum Defaults {
    static func set(_ value: Any, _ key: String) { UserDefaults.standard.set(value, forKey: key) }
}

extension NSColor {
    var hexString: String {
        let c = usingColorSpace(.sRGB) ?? self
        return String(format: "%02X%02X%02X", Int((c.redComponent * 255).rounded()),
                      Int((c.greenComponent * 255).rounded()), Int((c.blueComponent * 255).rounded()))
    }

    convenience init?(hexString: String) {
        guard hexString.count == 6, let value = UInt32(hexString, radix: 16) else { return nil }
        self.init(srgbRed: CGFloat((value >> 16) & 0xFF) / 255, green: CGFloat((value >> 8) & 0xFF) / 255,
                  blue: CGFloat(value & 0xFF) / 255, alpha: 1)
    }
}
