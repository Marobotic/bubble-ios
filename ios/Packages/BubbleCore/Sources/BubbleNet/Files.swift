import AVFoundation
import BubbleCore
import Foundation
import UniformTypeIdentifiers

/// Attachment files, found by id: what I sent is kept, downloads live in a cache the system may purge.
public struct FileStore: Sendable {
    let keep: URL
    let cache: URL

    public init(keep: URL, cache: URL) {
        self.keep = keep
        self.cache = cache
        for directory in [keep, cache] {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }

    /// nil when the id is not a plain id: it comes from the network and becomes a path.
    static func fileName(_ attachment: Attachment) -> String? {
        guard !attachment.id.isEmpty, attachment.id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else { return nil }
        let fromName = attachment.name.map { ($0 as NSString).pathExtension } ?? ""
        let ext = !fromName.isEmpty && fromName.count <= 8 && fromName.allSatisfy({ $0.isLetter || $0.isNumber })
            ? fromName
            : UTType(mimeType: attachment.mime)?.preferredFilenameExtension ?? "bin"
        return "\(attachment.id).\(ext.lowercased())"
    }

    func existing(_ attachment: Attachment) -> URL? {
        guard let name = Self.fileName(attachment) else { return nil }
        return [keep, cache].map { $0.appendingPathComponent(name) }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    func keepCopy(of source: URL, as attachment: Attachment) throws {
        guard let name = Self.fileName(attachment) else { throw BubbleError.notAllowed }
        let target = keep.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: target)
        try FileManager.default.copyItem(at: source, to: target)
    }

    /// After an upload the server's id names the file.
    func rename(_ old: Attachment, to new: Attachment) {
        guard let from = existing(old), let name = Self.fileName(new) else { return }
        try? FileManager.default.moveItem(at: from, to: keep.appendingPathComponent(name))
    }

    public func wipe() {
        for directory in [keep, cache] {
            for file in (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [] {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }
}

/// Downloads into the cache, and streams what has not been downloaded.
public final class AttachmentStore: NSObject, AttachmentSource, @unchecked Sendable {
    private static let scheme = "bubble-stream"

    private let files: FileStore
    private let transport: any BubbleTransport
    private let queue = DispatchQueue(label: "bubble.attachments")
    private var streaming: [Int: AVAssetResourceLoadingRequest] = [:]
    private var tasks: [Int: URLSessionDataTask] = [:]
    private var session: URLSession!
    private let downloads = Downloads()

    public init(files: FileStore, transport: any BubbleTransport) {
        self.files = files
        self.transport = transport
        super.init()
        let delegateQueue = OperationQueue()
        delegateQueue.underlyingQueue = queue
        delegateQueue.maxConcurrentOperationCount = 1
        session = URLSession(configuration: .default, delegate: self, delegateQueue: delegateQueue)
    }

    private func local(_ attachment: Attachment) -> URL? {
        if let url = attachment.url, url.isFileURL, FileManager.default.fileExists(atPath: url.path) { return url }
        return files.existing(attachment)
    }

    public func file(for attachment: Attachment) async throws -> URL {
        if let url = local(attachment) { return url }
        guard let name = FileStore.fileName(attachment) else { throw BubbleError.notAllowed }
        let request = try transport.attachmentRequest(id: attachment.id)
        let target = files.cache.appendingPathComponent(name)
        // Two views asking for the same picture share one download.
        return try await downloads.run(name) {
            let (temporary, response) = try await URLSession.shared.download(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw BubbleError.unavailable }
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.moveItem(at: temporary, to: target)
            return target
        }
    }

    public func asset(for attachment: Attachment) -> AVURLAsset? {
        if let url = local(attachment) { return AVURLAsset(url: url) }
        guard let name = FileStore.fileName(attachment),
              let url = URL(string: "\(Self.scheme)://attachment/\(name)") else { return nil }
        let asset = AVURLAsset(url: url)
        asset.resourceLoader.setDelegate(self, queue: queue)
        return asset
    }
}

private actor Downloads {
    private var running: [String: Task<URL, any Error>] = [:]

    func run(_ key: String, _ work: @escaping @Sendable () async throws -> URL) async throws -> URL {
        if let task = running[key] { return try await task.value }
        let task = Task { try await work() }
        running[key] = task
        defer { running[key] = nil }
        return try await task.value
    }
}

/// Plays while it downloads: each range AVFoundation asks for is fetched with the auth header
/// and handed over as it arrives.
extension AttachmentStore: AVAssetResourceLoaderDelegate, URLSessionDataDelegate {
    public func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                               shouldWaitForLoadingOfRequestedResource loading: AVAssetResourceLoadingRequest) -> Bool {
        guard let url = loading.request.url, url.scheme == Self.scheme,
              var request = try? transport.attachmentRequest(id: url.deletingPathExtension().lastPathComponent) else { return false }
        if let data = loading.dataRequest {
            let start = data.currentOffset
            let end = data.requestsAllDataToEndOfResource ? "" : String(data.requestedOffset + Int64(data.requestedLength) - 1)
            request.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
        }
        let task = session.dataTask(with: request)
        streaming[task.taskIdentifier] = loading
        tasks[task.taskIdentifier] = task
        task.resume()
        return true
    }

    public func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel loading: AVAssetResourceLoadingRequest) {
        for (id, request) in streaming where request === loading {
            tasks[id]?.cancel()
            streaming[id] = nil
            tasks[id] = nil
        }
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                           completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let loading = streaming[dataTask.taskIdentifier],
              let http = response as? HTTPURLResponse, http.statusCode == 206 || http.statusCode == 200 else {
            return completionHandler(.cancel)
        }
        if let info = loading.contentInformationRequest {
            info.contentType = http.mimeType.flatMap { UTType(mimeType: $0)?.identifier }
            info.isByteRangeAccessSupported = true
            // "bytes 0-1/12345" for a range; the plain length otherwise.
            let total = http.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last.flatMap { Int64($0) }
            info.contentLength = total ?? http.expectedContentLength
        }
        completionHandler(.allow)
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        streaming[dataTask.taskIdentifier]?.dataRequest?.respond(with: data)
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        tasks[task.taskIdentifier] = nil
        guard let loading = streaming.removeValue(forKey: task.taskIdentifier) else { return }
        if let error { loading.finishLoading(with: error) } else { loading.finishLoading() }
    }
}
