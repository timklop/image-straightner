import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

nonisolated enum ExportFormat: String, CaseIterable, Identifiable, Sendable {
    case jpeg, heic, avif, png, tiff

    var id: String { rawValue }

    var type: UTType {
        switch self {
        case .jpeg: .jpeg
        case .heic: .heic
        case .avif: UTType("public.avif") ?? .image
        case .png: .png
        case .tiff: .tiff
        }
    }

    var title: String {
        switch self {
        case .jpeg: "JPEG"
        case .heic: "HEIC"
        case .avif: "AVIF"
        case .png: "PNG"
        case .tiff: "TIFF"
        }
    }

    var fileExtension: String { self == .jpeg ? "jpg" : (type.preferredFilenameExtension ?? rawValue) }
    var hasQuality: Bool { self == .jpeg || self == .heic || self == .avif }
    var supportsTransparency: Bool { self != .jpeg }
    var supportsDeepColor: Bool { self == .png || self == .tiff }

    /// Formats this Mac can write.
    static let available: [ExportFormat] = {
        let writable = CGImageDestinationCopyTypeIdentifiers() as? [String] ?? []
        return allCases.filter { writable.contains($0.type.identifier) }
    }()
}

nonisolated enum Exporter {
    enum ExportError: LocalizedError {
        case renderFailed, encodeFailed

        var errorDescription: String? {
            switch self {
            case .renderFailed: "Rendering the straightened image failed."
            case .encodeFailed: "The image couldn’t be written in this format."
            }
        }
    }

    static func write(_ source: SourceImage, geometry: OutputGeometry, to url: URL, format: ExportFormat, quality: Double) throws {
        let deep = source.isDeep && format.supportsDeepColor
        let background = format.supportsTransparency ? nil : CGColor(gray: 1, alpha: 1)
        guard let image = WarpEngine.shared.renderFull(source, geometry: geometry, deep: deep, opaqueBackground: background) else {
            throw ExportError.renderFailed
        }
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, format.type.identifier as CFString, 1, nil) else {
            throw ExportError.encodeFailed
        }
        var properties = source.metadata
        if var exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            exif[kCGImagePropertyExifPixelXDimension] = image.width
            exif[kCGImagePropertyExifPixelYDimension] = image.height
            properties[kCGImagePropertyExifDictionary] = exif
        }
        properties[kCGImagePropertyOrientation] = 1
        if format.hasQuality { properties[kCGImageDestinationLossyCompressionQuality] = quality }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw ExportError.encodeFailed }
    }

    static func encode(_ image: CGImage, as type: UTType) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}

// MARK: - Save panel accessory

@Observable
final class ExportOptionsModel {
    var format: ExportFormat { didSet { onFormatChange?(format) } }
    var quality: Double
    @ObservationIgnored var onFormatChange: ((ExportFormat) -> Void)?

    init(format: ExportFormat, quality: Double) {
        self.format = format
        self.quality = quality
    }
}

struct ExportAccessoryView: View {
    @Bindable var options: ExportOptionsModel

    var body: some View {
        Form {
            Picker("Format:", selection: $options.format) {
                ForEach(ExportFormat.available) { format in
                    Text(format.title).tag(format)
                }
            }
            .frame(width: 220)
            LabeledContent("Quality:") {
                HStack {
                    Slider(value: $options.quality, in: 0.4...1)
                        .frame(width: 160)
                    Text(options.quality, format: .percent.precision(.fractionLength(0)))
                        .monospacedDigit()
                        .frame(width: 40, alignment: .trailing)
                }
            }
            .disabled(!options.format.hasQuality)
            .opacity(options.format.hasQuality ? 1 : 0.5)
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 20)
        .fixedSize()
    }
}

// MARK: - Clipboard

/// Encodes the copied image only when another app actually pastes it.
nonisolated final class PasteboardImageProvider: NSObject, NSPasteboardItemDataProvider, @unchecked Sendable {
    private let image: CGImage

    init(image: CGImage) { self.image = image }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        let utType: UTType = type == .tiff ? .tiff : .png
        if let data = Exporter.encode(image, as: utType) {
            item.setData(data, forType: type)
        }
    }
}

// MARK: - Dragging the result out

nonisolated struct ResultFileJob: @unchecked Sendable {
    let source: SourceImage
    let geometry: OutputGeometry
    let format: ExportFormat
    let fileName: String
}

/// Drags the full-resolution result to Finder (as a file) or into other apps (as PNG data).
nonisolated final class ResultPromiseProvider: NSFilePromiseProvider, @unchecked Sendable {
    private let job: ResultFileJob
    private let promiseDelegate: PromiseDelegate

    init(job: ResultFileJob) {
        self.job = job
        self.promiseDelegate = PromiseDelegate(job: job)
        super.init()
        self.fileType = job.format.type.identifier
        self.delegate = promiseDelegate
    }

    override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        super.writableTypes(for: pasteboard) + [.png]
    }

    override func writingOptions(forType type: NSPasteboard.PasteboardType, pasteboard: NSPasteboard) -> NSPasteboard.WritingOptions {
        type == .png ? .promised : super.writingOptions(forType: type, pasteboard: pasteboard)
    }

    override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        guard type == .png else { return super.pasteboardPropertyList(forType: type) }
        guard let image = WarpEngine.shared.renderFull(job.source, geometry: job.geometry, deep: false) else { return nil }
        return Exporter.encode(image, as: .png)
    }

    private final class PromiseDelegate: NSObject, NSFilePromiseProviderDelegate, @unchecked Sendable {
        let job: ResultFileJob
        let queue: OperationQueue = {
            let queue = OperationQueue()
            queue.qualityOfService = .userInitiated
            return queue
        }()

        init(job: ResultFileJob) { self.job = job }

        func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
            job.fileName
        }

        func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue { queue }

        func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, writePromiseTo url: URL,
                                 completionHandler: @escaping (Error?) -> Void) {
            do {
                try Exporter.write(job.source, geometry: job.geometry, to: url, format: job.format, quality: 0.92)
                completionHandler(nil)
            } catch {
                completionHandler(error)
            }
        }
    }
}
