import AVFoundation
import UniformTypeIdentifiers

private struct FullAudioDownloadRequired: Error {}

enum AudioSource: Sendable {
    case file(URL)
    case stream(AudioStream)

    var asset: AVURLAsset {
        switch self { case .file(let url): return AVURLAsset(url: url); case .stream(let stream): return stream.asset }
    }
    var localFile: URL? { if case .file(let url) = self { return url }; return nil }
    func cancel() { if case .stream(let stream) = self { stream.cancel() } }
    func limitPrefetch() { if case .stream(let stream) = self { stream.limitPrefetch() } }
    func activate() { if case .stream(let stream) = self { stream.activate() } }

    static func prepare(_ url: URL, protecting currentFile: URL?) async throws -> AudioSource {
        if let file = try await AudioFiles.shared.cachedFile(for: url) { return .file(file) }
        do { return .stream(try await AudioStream.open(url)) }
        catch is FullAudioDownloadRequired {
            try Task.checkCancellation()
            return .file(try await AudioFiles.shared.prepare(url, protecting: currentFile))
        }
    }
}

// All mutable state is confined to workQueue, also used by URLSession's serial delegate queue.
// Only the immutable asset and the thread-safe cancel/failure accessors leave that queue.
final class AudioStream: NSObject, AVAssetResourceLoaderDelegate, URLSessionDataDelegate, @unchecked Sendable {
    let asset: AVURLAsset
    private let remoteURL: URL
    private let workQueue = DispatchQueue(label: "FckCensor.AudioStream")
    private let chunkSize: Int64 = 256 * 1024
    private var session: URLSession!
    private var readiness: CheckedContinuation<AudioStream, Error>?
    private var cancelled = false
    private var storedFailure: Error?
    private var contentLength: Int64?
    private var contentType: String?
    private var pending: [ObjectIdentifier: AVAssetResourceLoadingRequest] = [:]
    private var chunks: [Int64: Data] = [:]
    private var recentChunks: [Int64] = []
    private var transfers: [Int: Transfer] = [:]
    private var tasks: [Int64: URLSessionDataTask] = [:]
    private var prefetchBudget: Int?

    private final class Transfer {
        let offset: Int64
        let end: Int64
        var range: AudioByteRange?
        var bytes = Data()
        init(offset: Int64, end: Int64) { self.offset = offset; self.end = end }
    }

    private init(url: URL) {
        remoteURL = url
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        components.scheme = "fckaudio"
        asset = AVURLAsset(url: components.url!)
        super.init()
        let delegates = OperationQueue()
        delegates.maxConcurrentOperationCount = 1
        delegates.underlyingQueue = workQueue
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 25
        configuration.timeoutIntervalForResource = 60
        configuration.httpMaximumConnectionsPerHost = 2
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: delegates)
        asset.resourceLoader.setDelegate(self, queue: workQueue)
    }

    static func open(_ url: URL) async throws -> AudioStream {
        let stream = AudioStream(url: url)
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                stream.workQueue.async {
                    guard !stream.cancelled else { continuation.resume(throwing: CancellationError()); return }
                    stream.readiness = continuation
                    stream.fetch(offset: 0)
                }
            }
        }, onCancel: { stream.cancel() })
    }

    var failure: Error? { workQueue.sync { storedFailure } }
    func cancel() { workQueue.async { [self] in stop(CancellationError()) } }
    func limitPrefetch() { workQueue.async { [self] in prefetchBudget = 2 } }
    func activate() { workQueue.async { [self] in prefetchBudget = nil; respond() } }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        guard !cancelled else { request.finishLoading(with: storedFailure ?? CancellationError()); return true }
        pending[ObjectIdentifier(request)] = request
        respond()
        return true
    }
    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel request: AVAssetResourceLoadingRequest) {
        pending.removeValue(forKey: ObjectIdentifier(request))
    }

    private func fetch(offset: Int64) {
        guard !cancelled, tasks[offset] == nil else { return }
        if let budget = prefetchBudget {
            guard budget > 0 else { return }
            prefetchBudget = budget - 1
        }
        let end = contentLength.map { min($0 - 1, offset + chunkSize - 1) } ?? (offset + chunkSize - 1)
        var request = URLRequest(url: remoteURL)
        request.setValue("bytes=\(offset)-\(end)", forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let task = session.dataTask(with: request)
        transfers[task.taskIdentifier] = Transfer(offset: offset, end: end)
        tasks[offset] = task
        task.resume()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard !cancelled, let transfer = transfers[dataTask.taskIdentifier], let http = response as? HTTPURLResponse else {
            completionHandler(.cancel); return
        }
        // Reject an ignored Range at the header stage, before downloading the whole body into memory.
        guard http.statusCode == 206 else {
            completionHandler(.cancel)
            if http.statusCode == 200 { stop(FullAudioDownloadRequired()) }
            else { stop(PlaybackFailure(detail: "Потоковое аудио · \(remoteURL.host ?? "")\nHTTP \(http.statusCode).")) }
            return
        }
        guard let header = http.value(forHTTPHeaderField: "Content-Range"), let range = AudioByteRange.parse(header),
              range.start == transfer.offset, range.end <= transfer.end,
              range.total <= 200 * 1024 * 1024, contentLength == nil || contentLength == range.total else {
            completionHandler(.cancel); stop(FullAudioDownloadRequired()); return
        }
        transfer.range = range
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !cancelled, let transfer = transfers[dataTask.taskIdentifier] else { return }
        guard transfer.bytes.count + data.count <= Int(chunkSize) else { stop(FullAudioDownloadRequired()); return }
        transfer.bytes.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard !cancelled, let transfer = transfers.removeValue(forKey: task.taskIdentifier) else { return }
        tasks.removeValue(forKey: transfer.offset)
        if let error = error { stop(PlaybackFailure.network(error, stage: "Потоковое аудио", url: remoteURL)); return }
        guard let range = transfer.range, transfer.bytes.count == Int(range.count),
              range.end == min(range.total - 1, transfer.end) else { stop(FullAudioDownloadRequired()); return }
        do {
            if contentType == nil {
                let ext = try AudioFormat.fileExtension(transfer.bytes.prefix(32))
                guard let identifier = UTType(filenameExtension: ext)?.identifier else { throw FullAudioDownloadRequired() }
                contentType = identifier
                contentLength = range.total
            }
            chunks[transfer.offset] = transfer.bytes
            recentChunks.removeAll { $0 == transfer.offset }
            recentChunks.append(transfer.offset)
            // Bound in-memory audio to 8 chunks (2 MiB), including seek operations.
            while recentChunks.count > 8 { chunks.removeValue(forKey: recentChunks.removeFirst()) }
            if let continuation = readiness { readiness = nil; continuation.resume(returning: self) }
            respond()
        } catch { stop(error) }
    }

    private func respond() {
        guard let total = contentLength, let type = contentType else { return }
        for request in Array(pending.values) {
            if let info = request.contentInformationRequest {
                info.contentType = type
                info.contentLength = total
                info.isByteRangeAccessSupported = true
            }
            guard let data = request.dataRequest else {
                request.finishLoading(); pending.removeValue(forKey: ObjectIdentifier(request)); continue
            }
            var offset = max(data.requestedOffset, data.currentOffset)
            let end = data.requestsAllDataToEndOfResource ? total : min(total, data.requestedOffset + Int64(data.requestedLength))
            while offset < end {
                guard let window = AudioByteRange.chunk(containing: offset, total: total, size: chunkSize) else { break }
                guard let bytes = chunks[window.start] else { fetch(offset: window.start); break }
                let lower = Int(offset - window.start)
                let upper = min(bytes.count, lower + Int(end - offset))
                guard lower < upper else { stop(FullAudioDownloadRequired()); return }
                data.respond(with: bytes.subdata(in: lower..<upper))
                offset += Int64(upper - lower)
            }
            if offset >= end { request.finishLoading(); pending.removeValue(forKey: ObjectIdentifier(request)) }
        }
    }

    private func stop(_ error: Error) {
        guard !cancelled else { return }
        cancelled = true
        storedFailure = error
        session.invalidateAndCancel()
        if let continuation = readiness { readiness = nil; continuation.resume(throwing: error) }
        for request in pending.values { request.finishLoading(with: error) }
        pending.removeAll()
        tasks.removeAll()
        transfers.removeAll()
        chunks.removeAll()
        recentChunks.removeAll()
    }
}
