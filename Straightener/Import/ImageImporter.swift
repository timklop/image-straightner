import AppKit
import UniformTypeIdentifiers

/// One way of getting at an image offered by a pasteboard (paste or drag and drop).
enum ImportCandidate {
    case file(URL)
    case data(Data, type: String)
    case promise(PromisedFile)
    case remote(URL)
}

/// Turns whatever a pasteboard offers — files, raw image data, browser drags, file promises,
/// links to images — into a `SourceImage`, trying the most direct representation first.
enum ImageImporter {
    enum ImportError: LocalizedError {
        case nothingUsable
        case downloadFailed(String)

        var errorDescription: String? {
            switch self {
            case .nothingUsable: "No image was found in what you pasted or dropped."
            case .downloadFailed(let reason): "The image couldn’t be downloaded. \(reason)"
            }
        }
    }

    /// Pasteboard types the editor accepts for drops.
    static var acceptedDragTypes: [NSPasteboard.PasteboardType] {
        var types: [NSPasteboard.PasteboardType] = [.fileURL, .URL, .tiff, .png, .html, .string,
                                                     NSPasteboard.PasteboardType("public.url"),
                                                     NSPasteboard.PasteboardType("public.image")]
        types += NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }
        types += NSImage.imageTypes.map { NSPasteboard.PasteboardType($0) }
        return Array(Set(types))
    }

    /// Reads everything usable from the pasteboard right away (drag pasteboards are only valid
    /// during the drop), most direct representation first.
    static func candidates(from pasteboard: NSPasteboard) -> [ImportCandidate] {
        var files: [ImportCandidate] = []
        var encoded: [ImportCandidate] = []
        var tiff: [ImportCandidate] = []
        var promises: [ImportCandidate] = []
        var remote: [URL] = []

        // 1. Files from Finder and other apps.
        let fileURLs = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        for url in fileURLs where !url.hasDirectoryPath {
            files.append(.file(url))
        }

        // 2. Image bytes. Original encodings (JPEG, PNG, HEIC, AVIF, WebP…) beat TIFF, which is
        //    usually a re-rendering made by the source app.
        for item in pasteboard.pasteboardItems ?? [] {
            for type in item.types {
                guard let uti = UTType(type.rawValue), uti.conforms(to: .image), uti != .svg,
                      let data = item.data(forType: type), !data.isEmpty else { continue }
                if uti.conforms(to: .tiff) {
                    tiff.append(.data(data, type: type.rawValue))
                } else {
                    encoded.append(.data(data, type: type.rawValue))
                }
            }
        }

        // 3. Files promised by the drag source (Safari, Chrome, Photos, Mail…). Receiving has to start
        //    while the drop is in progress, so only ask for them when nothing more direct is on offer.
        if files.isEmpty, encoded.isEmpty,
           let receivers = pasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self], options: nil) as? [NSFilePromiseReceiver],
           let first = receivers.first {
            promises = [.promise(PromisedFile(receiver: first))]
        }

        // 4. Links. Browser drags carry the image's address in the HTML and/or as a URL.
        if let html = pasteboard.string(forType: .html) {
            remote += imageSources(inHTML: html)
        }
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL] ?? []
        remote += urls.filter { !$0.isFileURL }
        if let string = pasteboard.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !string.contains(where: \.isNewline), let url = URL(string: string),
           ["http", "https", "data"].contains(url.scheme?.lowercased() ?? "") {
            remote.append(url)
        }
        // Links that point straight at an image file go first.
        remote = remote.map(unwrapRedirect)
        let looksLikeImage = remote.filter { url in
            url.scheme == "data" || UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true
        }
        var orderedRemote: [URL] = []
        for url in looksLikeImage + remote where !orderedRemote.contains(url) { orderedRemote.append(url) }

        var result = files + encoded + promises + tiff + orderedRemote.map { .remote($0) }

        // 5. Anything else AppKit can draw (PDF, EPS, legacy formats).
        if result.isEmpty, let image = NSImage(pasteboard: pasteboard), let data = image.tiffRepresentation {
            result.append(.data(data, type: UTType.tiff.identifier))
        }
        return result
    }

    /// Tries each candidate in turn and returns the first image that decodes.
    static func resolve(_ candidates: [ImportCandidate], suggestedName: String?) async throws -> SourceImage {
        var lastError: Error = ImportError.nothingUsable
        for candidate in candidates {
            do {
                switch candidate {
                case .file(let url):
                    return try await decode { try SourceImage.load(contentsOf: url) }
                case .data(let data, _):
                    return try await decode { try SourceImage.load(data: data, name: suggestedName) }
                case .promise(let promised):
                    let url = try await promised.url()
                    return try await decode { try SourceImage.load(contentsOf: url) }
                case .remote(let url):
                    let (data, name) = try await download(url)
                    return try await decode { try SourceImage.load(data: data, name: name) }
                }
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    private static func decode(_ work: @escaping @Sendable () throws -> SourceImage) async throws -> SourceImage {
        try await Task.detached(priority: .userInitiated) { try work() }.value
    }

    // MARK: Downloads

    private static func download(_ url: URL) async throws -> (Data, String?) {
        if url.scheme == "data" {
            guard let data = decodeDataURL(url.absoluteString) else { throw ImportError.downloadFailed("The data link is malformed.") }
            return (data, nil)
        }
        let (data, response) = try await fetch(url)
        if isImage(data) { return (data, suggestedName(for: url, response: response)) }

        // A web page rather than an image: follow its preview image if it has one.
        if let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1),
           let pageImage = pagePreviewImage(inHTML: html, baseURL: response.url ?? url) {
            let (imageData, imageResponse) = try await fetch(pageImage)
            if isImage(imageData) { return (imageData, suggestedName(for: pageImage, response: imageResponse)) }
        }
        throw ImportError.downloadFailed("The link doesn’t point to an image.")
    }

    private static func fetch(_ url: URL) async throws -> (Data, URLResponse) {
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15",
                         forHTTPHeaderField: "User-Agent")
        request.setValue("image/avif,image/webp,image/heic,image/png,image/jpeg,image/*;q=0.9,*/*;q=0.5", forHTTPHeaderField: "Accept")
        if let scheme = url.scheme, let host = url.host() {
            request.setValue("\(scheme)://\(host)/", forHTTPHeaderField: "Referer")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw ImportError.downloadFailed("The server answered with status \(http.statusCode).")
        }
        return (data, response)
    }

    private static func isImage(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return false }
        return CGImageSourceGetType(source) != nil && CGImageSourceGetCount(source) > 0
    }

    private static func suggestedName(for url: URL, response: URLResponse?) -> String? {
        let name = (response?.suggestedFilename ?? url.lastPathComponent) as NSString
        let base = name.deletingPathExtension
        return base.isEmpty || base == "/" ? nil : base
    }

    // MARK: Parsing helpers

    /// Image search sites wrap the real image address in a redirect link.
    static func unwrapRedirect(_ url: URL) -> URL {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = components.host?.lowercased() else { return url }
        let items = components.queryItems ?? []
        func value(_ name: String) -> URL? {
            items.first(where: { $0.name == name })?.value.flatMap(URL.init(string:))
        }
        if host.contains("google.") {
            if components.path == "/imgres", let target = value("imgurl") { return target }
            if components.path == "/url", let target = value("url") ?? value("q") { return target }
        }
        if host.contains("bing.com"), components.path.contains("/images/search"), let target = value("mediaurl") { return target }
        return url
    }

    static func imageSources(inHTML html: String) -> [URL] {
        var urls: [URL] = []
        let patterns = [#"<img\b[^>]*?\bsrc\s*=\s*"([^"]+)""#, #"<img\b[^>]*?\bsrc\s*=\s*'([^']+)'"#,
                        #"<a\b[^>]*?\bhref\s*=\s*"([^"]+)""#]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
            let range = NSRange(html.startIndex..., in: html)
            for match in regex.matches(in: html, range: range) {
                guard let r = Range(match.range(at: 1), in: html) else { continue }
                let raw = String(html[r]).replacingOccurrences(of: "&amp;", with: "&")
                if let url = URL(string: raw), url.scheme != nil { urls.append(url) }
            }
        }
        return urls
    }

    private static func pagePreviewImage(inHTML html: String, baseURL: URL) -> URL? {
        let patterns = [
            #"<meta[^>]+property\s*=\s*["']og:image(?::url)?["'][^>]*content\s*=\s*["']([^"']+)["']"#,
            #"<meta[^>]+content\s*=\s*["']([^"']+)["'][^>]*property\s*=\s*["']og:image(?::url)?["']"#,
            #"<meta[^>]+name\s*=\s*["']twitter:image["'][^>]*content\s*=\s*["']([^"']+)["']"#,
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                  let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
                  let r = Range(match.range(at: 1), in: html) else { continue }
            let raw = String(html[r]).replacingOccurrences(of: "&amp;", with: "&")
            if let url = URL(string: raw, relativeTo: baseURL)?.absoluteURL { return url }
        }
        return nil
    }

    private static func decodeDataURL(_ string: String) -> Data? {
        guard let comma = string.firstIndex(of: ",") else { return nil }
        let header = string[..<comma]
        let payload = String(string[string.index(after: comma)...])
        if header.contains(";base64") {
            let cleaned = (payload.removingPercentEncoding ?? payload).filter { !$0.isWhitespace }
            return Data(base64Encoded: cleaned, options: .ignoreUnknownCharacters)
        }
        return payload.removingPercentEncoding?.data(using: .utf8)
    }
}

/// A file promised by a drag source. Receiving starts immediately; `url()` waits for it.
nonisolated final class PromisedFile: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<URL, Error>?
    private var waiters: [CheckedContinuation<URL, Error>] = []

    private static let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.qualityOfService = .userInitiated
        return queue
    }()

    init(receiver: NSFilePromiseReceiver) {
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("Straightener Drops", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        } catch {
            finish(.failure(error))
            return
        }
        // @Sendable: the reader runs on `queue`, not the main actor.
        receiver.receivePromisedFiles(atDestination: destination, options: [:], operationQueue: Self.queue) { @Sendable url, error in
            self.finish(error.map { .failure($0) } ?? .success(url))
        }
    }

    private func finish(_ outcome: Result<URL, Error>) {
        lock.lock()
        guard result == nil else {
            lock.unlock()
            return
        }
        result = outcome
        let pending = waiters
        waiters = []
        lock.unlock()
        pending.forEach { $0.resume(with: outcome) }
    }

    func url() async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if let result {
                lock.unlock()
                continuation.resume(with: result)
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }
}
