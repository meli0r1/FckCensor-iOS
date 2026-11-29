import Foundation
import UIKit
import Network

// Mutable transfer state and all delegates are confined to queue. UI receives snapshots only.
final class BackgroundDownloads: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    static let shared = BackgroundDownloads()
    static let changed = Notification.Name("FckCensor.BackgroundDownloadsChanged")
    private let queue = DispatchQueue(label: "FckCensor.BackgroundDownloads")
    private let root: URL
    private var jobs: [UUID: BackgroundDownload] = [:]
    private var sessions: [String: URLSession] = [:]
    private var native: [UUID: URLSessionDownloadTask] = [:]
    private var resolvers: [UUID: Task<Void, Never>] = [:]
    private var completions: [String: () -> Void] = [:]
    private var drained = Set<String>()
    private var restored = false
    private var restoringSessions = 2
    private var backgroundResolutionBudget = 0
    private var pausing = Set<UUID>()
    private var resumeAfterPause = Set<UUID>()
    private var foreground = false
    private var connection = QualityConnection()
    private var lastPublish = Date.distantPast
    private var lastPersist = Date.distantPast
    private let monitor = NWPathMonitor()

    private override init() {
        root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FckCensor/BackgroundTransfers", isDirectory: true)
        super.init()
        queue.async { self.bootstrap() }
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self = self else { return }
            let old = self.connection.connected
            self.connection = QualityConnection(known: true, connected: path.status == .satisfied,
                unmetered: path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet), expensive: path.isExpensive, constrained: path.isConstrained)
            if self.connection.connected && !old { self.retryNetworkFailures() }
            self.pump(); self.publish()
        }
        monitor.start(queue: queue)
    }

    private var activeAccount: String? { UserDefaults.standard.string(forKey: "yandexAccountID") }
    private var wifiOnly: Bool { UserDefaults.standard.object(forKey: "offlineWiFiOnly") as? Bool ?? true }
    private var limit: Int64 { Int64(max(128, UserDefaults.standard.object(forKey: "offlineLimitMB") as? Int ?? 1000)) * 1_000_000 }
    private var wifiSession: String { (Bundle.main.bundleIdentifier ?? "FckCensor") + ".downloads.wifi" }
    private var mobileSession: String { (Bundle.main.bundleIdentifier ?? "FckCensor") + ".downloads.mobile" }
    private func folder(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }
    private func resumeFile(_ id: UUID) -> URL { folder(id).appendingPathComponent("resume.data") }

    func setForeground(_ value: Bool) {
        queue.async {
            self.foreground = value
            if value { self.retryNetworkFailures() }
            self.pump()
        }
    }
    func handleEvents(identifier: String, completion: @escaping () -> Void) {
        queue.async {
            guard identifier == self.wifiSession || identifier == self.mobileSession else { DispatchQueue.main.async(execute: completion); return }
            self.completions[identifier] = completion
            self.backgroundResolutionBudget = 16
            self.pump(); self.finishEvents()
        }
    }
    func snapshot(account: String) async -> [BackgroundDownload] {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.jobs.values.filter { $0.account == account }.sorted { $0.created < $1.created }) }
        }
    }
    func resultFile(_ job: BackgroundDownload) -> URL? {
        job.resultName.flatMap { OfflineRecord.safeFile($0, in: folder(job.id)) }
    }
    func enqueue(_ values: [BackgroundDownload]) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                let previous = self.jobs
                do {
                    for var job in values {
                        guard BackgroundDownload.validAccount(job.account), job.account == self.activeAccount else { throw YandexError.unauthorized }
                        guard !self.jobs.values.contains(where: { $0.account == job.account && $0.key == job.key }) else { continue }
                        if let replacement = job.replacement { job.metadata = replacement; job.urls = [replacement.audio] }
                        self.jobs[job.id] = job
                    }
                    try self.persist(); continuation.resume(); self.pump(); self.publish()
                } catch { self.jobs = previous; continuation.resume(throwing: error) }
            }
        }
    }
    func cancel(account: String) { queue.async { for job in Array(self.jobs.values) where job.account == account { self.remove(job.id) }; self.pump(); self.publish() } }
    func cancel(_ id: UUID) { queue.async { self.remove(id); self.pump(); self.publish() } }
    func acknowledge(_ id: UUID) { cancel(id) }
    func pause(_ id: UUID) { queue.async { self.pauseOnQueue(id, restart: false) } }
    func retry(_ id: UUID? = nil) {
        queue.async {
            for value in Array(self.jobs.values) where value.account == self.activeAccount && (id == nil || value.id == id) {
                if self.pausing.contains(value.id) { self.resumeAfterPause.insert(value.id); continue }
                guard value.state == .paused || value.state == .failed else { continue }
                var job = value; job.state = .queued; job.retryCount = 0; job.error = nil
                if job.failure == .http || job.failure == .account { job.urls = []; job.urlIndex = 0; try? FileManager.default.removeItem(at: self.resumeFile(job.id)) }
                job.failure = nil; self.jobs[job.id] = job
            }
            try? self.persist(); self.pump(); self.publish()
        }
    }
    func settingsChanged() {
        queue.async {
            for job in Array(self.jobs.values) where job.hasNativeTask {
                let desired = self.wifiOnly ? self.wifiSession : self.mobileSession
                if job.sessionID != desired { self.pauseOnQueue(job.id, restart: true) }
            }
            self.pump(); self.publish()
        }
    }

    private func bootstrap() {
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            var location = root; var attributes = URLResourceValues(); attributes.isExcludedFromBackup = true; try location.setResourceValues(attributes)
            if let data = try? Data(contentsOf: root.appendingPathComponent("jobs.json")) {
                let saved = try JSONDecoder().decode([BackgroundDownload].self, from: data)
                for var job in saved where BackgroundDownload.validAccount(job.account) {
                    if job.state == .preparing { job.state = .queued }
                    jobs[job.id] = job
                }
            }
        } catch { /* Existing native tasks are reconciled below; never delete media on a ledger read error. */ }
        let delegates = OperationQueue(); delegates.maxConcurrentOperationCount = 1; delegates.underlyingQueue = queue
        for (identifier, cellular) in [(wifiSession, false), (mobileSession, true)] {
            let config = URLSessionConfiguration.background(withIdentifier: identifier)
            config.sessionSendsLaunchEvents = true; config.isDiscretionary = false
            config.allowsCellularAccess = cellular; config.waitsForConnectivity = true
            config.httpMaximumConnectionsPerHost = 2; config.timeoutIntervalForResource = 24 * 60 * 60
            config.httpShouldSetCookies = false; config.httpCookieStorage = nil
            let session = URLSession(configuration: config, delegate: self, delegateQueue: delegates)
            sessions[identifier] = session
            session.getAllTasks { tasks in
                self.queue.async {
                    for task in tasks {
                        guard let download = task as? URLSessionDownloadTask, let text = task.taskDescription, let id = UUID(uuidString: text),
                              var job = self.jobs[id], job.account == self.activeAccount, job.state != .paused && job.state != .ready,
                              self.native[id] == nil else { task.cancel(); continue }
                        job.sessionID = identifier; job.taskID = task.taskIdentifier; job.state = .downloading
                        job.received = task.countOfBytesReceived; job.expected = task.countOfBytesExpectedToReceive
                        self.jobs[id] = job; self.native[id] = download
                    }
                    self.restoringSessions -= 1
                    if self.restoringSessions == 0 {
                        for value in Array(self.jobs.values) where value.hasNativeTask && self.native[value.id] == nil {
                            var job = value; job.sessionID = nil; job.taskID = nil
                            if job.state != .paused && job.state != .ready { job.state = .queued }
                            self.jobs[job.id] = job
                        }
                        self.restored = true; try? self.persist(); self.pump(); self.publish(); self.finishEvents()
                    }
                }
            }
        }
    }
    private func persist() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try JSONEncoder().encode(Array(jobs.values)).write(to: root.appendingPathComponent("jobs.json"), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        lastPersist = Date()
    }
    private func publish() {
        lastPublish = Date()
        DispatchQueue.main.async { NotificationCenter.default.post(name: Self.changed, object: nil) }
    }
    private func offlineRecords(_ account: String) -> [OfflineRecord] {
        let file = root.deletingLastPathComponent().appendingPathComponent("users/\(account)/Offline/index.json")
        return (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([OfflineRecord].self, from: $0) } ?? []
    }
    private func availableSpace(_ account: String) -> Int64 {
        let records = offlineRecords(account)
        let used = records.reduce(Int64(0)) { $0 + $1.bytes }
        let staged = jobs.values.filter { job in job.account == account && job.state == .ready && !records.contains { $0.id == job.key && $0.fingerprint == job.fingerprint } }.reduce(Int64(0)) { $0 + $1.received }
        return max(0, limit - used - staged)
    }
    private func pump() {
        guard restored, let account = activeAccount, BackgroundDownload.validAccount(account) else { finishEvents(); return }
        let records = offlineRecords(account)
        func reservation(_ job: BackgroundDownload) -> Int64 {
            let replacing = records.first { $0.id == job.key }?.bytes ?? 0
            return max(0, max(job.expected, job.estimatedBytes) + 1_000_000 - replacing)
        }
        var remainingSpace = max(0, availableSpace(account) - jobs.values.filter {
            $0.account == account && ($0.hasNativeTask || resolvers[$0.id] != nil)
        }.reduce(Int64(0)) { $0 + reservation($1) })
        // Queue a batch with the system while foregrounded; avoid waking the app for every song.
        for value in jobs.values.sorted(by: { $0.created < $1.created }) where value.account == account {
            guard native.count + resolvers.count < 80 else { break }
            guard (value.state == .queued || value.state == .waiting), !value.hasNativeTask, resolvers[value.id] == nil else { continue }
            var job = value
            let reserved = reservation(job)
            if remainingSpace == 0 || (reserved > remainingSpace && (!native.isEmpty || !resolvers.isEmpty)) {
                job.state = .waiting; job.error = remainingSpace == 0 ? "Освободи место в загрузках или увеличь лимит." : "Ожидаем завершения предыдущих загрузок"
                jobs[job.id] = job; continue
            }
            if job.urls.isEmpty {
                guard resolvers.count < 3, foreground || (!completions.isEmpty && backgroundResolutionBudget > 0) else { continue }
                guard connection.connected && (!wifiOnly || connection.unmetered && !connection.expensive) else {
                    job.state = .waiting; job.error = wifiOnly ? "Ожидаем Wi-Fi" : "Ожидаем сеть"; jobs[job.id] = job; continue
                }
                if !foreground { backgroundResolutionBudget -= 1 }
                resolve(job)
            } else { start(job) }
            remainingSpace = max(0, remainingSpace - reserved)
        }
        finishEvents()
    }
    private func resolve(_ value: BackgroundDownload) {
        var job = value; job.state = .preparing; job.error = nil; job.attempt = UUID()
        job.quality = job.qualityMode.resolved(on: connection); jobs[job.id] = job
        let preparing = job, cellular = !wifiOnly
        resolvers[job.id] = Task { @MainActor [weak self] in
            guard let self = self else { return }
            var token = UIBackgroundTaskIdentifier.invalid
            token = UIApplication.shared.beginBackgroundTask(withName: "Prepare music download") { [weak self] in
                guard let self = self else { return }
                self.queue.async {
                    guard var current = self.jobs[preparing.id], current.attempt == preparing.attempt else { return }
                    self.resolvers.removeValue(forKey: preparing.id)?.cancel(); current.state = .queued; current.attempt = UUID(); self.jobs[preparing.id] = current
                    try? self.persist(); self.publish(); self.finishEvents()
                }
            }
            defer { if token != .invalid { UIApplication.shared.endBackgroundTask(token) } }
            do {
                let metadata: CensorTrack, urls: [URL]
                if let replacement = preparing.replacement { metadata = replacement; urls = [replacement.audio] }
                else {
                    guard UserDefaults.standard.string(forKey: "yandexAccountID") == preparing.account, let access = TokenStore.read() else { throw YandexError.unauthorized }
                    let resolved = try await StreamResolver.downloadCandidates(preparing.track, token: access, quality: preparing.quality, allowsCellular: cellular)
                    metadata = resolved.metadata; urls = resolved.urls
                }
                try Task.checkCancellation()
                self.queue.async {
                    guard var current = self.jobs[preparing.id], current.attempt == preparing.attempt else { return }
                    self.resolvers.removeValue(forKey: preparing.id)
                    current.metadata = metadata; current.urls = urls; current.urlIndex = 0; current.state = .queued
                    self.jobs[current.id] = current; try? self.persist(); self.pump(); self.publish()
                }
            } catch {
                let cancelled = Task.isCancelled
                self.queue.async {
                    guard var current = self.jobs[preparing.id], current.attempt == preparing.attempt else { return }
                    self.resolvers.removeValue(forKey: preparing.id)
                    current.state = cancelled ? .queued : .failed
                    current.error = "Не удалось получить аудио: \(error.localizedDescription)"
                    current.failure = error is YandexError ? .account : .network
                    self.jobs[current.id] = current; try? self.persist(); self.pump(); self.publish()
                }
            }
        }
        try? persist(); publish()
    }
    private func start(_ value: BackgroundDownload) {
        var job = value
        guard job.urls.indices.contains(job.urlIndex) else { job.urls = []; job.state = .queued; jobs[job.id] = job; return }
        let identifier = wifiOnly ? wifiSession : mobileSession
        guard let session = sessions[identifier] else { return }
        do {
            try FileManager.default.createDirectory(at: folder(job.id), withIntermediateDirectories: true)
            let resume = try? Data(contentsOf: resumeFile(job.id))
            let task: URLSessionDownloadTask
            if let resume = resume { task = session.downloadTask(withResumeData: resume); job.usedResumeData = true }
            else {
                var request = URLRequest(url: job.urls[job.urlIndex]); request.allowsCellularAccess = !wifiOnly
                request.setValue("audio/*, application/octet-stream;q=0.9", forHTTPHeaderField: "Accept")
                task = session.downloadTask(with: request); job.received = 0; job.expected = 0; job.usedResumeData = false
            }
            task.taskDescription = job.id.uuidString; task.countOfBytesClientExpectsToReceive = job.estimatedBytes
            job.sessionID = identifier; job.taskID = task.taskIdentifier; job.state = .downloading; job.error = nil
            jobs[job.id] = job
            do { try persist() } catch { task.cancel(); throw error }
            native[job.id] = task; task.resume(); publish()
        } catch {
            job.sessionID = nil; job.taskID = nil; job.state = .failed; job.failure = .file; job.error = "Не удалось сохранить загрузку: \(error.localizedDescription)"
            jobs[job.id] = job; publish()
        }
    }
    private func job(for task: URLSessionTask, session: URLSession) -> BackgroundDownload? {
        guard let text = task.taskDescription, let id = UUID(uuidString: text), let job = jobs[id],
              job.taskID == task.taskIdentifier, job.sessionID == session.configuration.identifier else { return nil }
        return job
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard var job = job(for: downloadTask, session: session) else { return }
        job.received = totalBytesWritten; job.expected = totalBytesExpectedToWrite; job.state = .downloading; job.error = nil; jobs[job.id] = job
        if totalBytesWritten > DownloadBudget.maxFileBytes { fail(job, message: "Аудиофайл превышает 200 МБ.", kind: .file); downloadTask.cancel(); return }
        if Date().timeIntervalSince(lastPersist) > 2 { try? persist() }
        if Date().timeIntervalSince(lastPublish) > 0.25 { publish() }
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didResumeAtOffset fileOffset: Int64, expectedTotalBytes: Int64) {
        guard var job = job(for: downloadTask, session: session) else { return }
        job.received = fileOffset; job.expected = expectedTotalBytes; jobs[job.id] = job
        try? persist(); publish()
    }
    func urlSession(_ session: URLSession, taskIsWaitingForConnectivity task: URLSessionTask) {
        guard var job = job(for: task, session: session) else { return }
        job.state = .waiting; job.error = wifiOnly ? "Ожидаем Wi-Fi" : "Ожидаем сеть"; jobs[job.id] = job; try? persist(); publish()
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard var job = job(for: downloadTask, session: session) else { return }
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 || status == 206 else { retryOrFail(job, status: status); return }
        do {
            let size = Int64(try location.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
            guard size > 0, size <= DownloadBudget.maxFileBytes else { throw PlaybackFailure(detail: "Аудиофайл пуст или превышает 200 МБ.") }
            let handle = try FileHandle(forReadingFrom: location); defer { try? handle.close() }
            let ext = try AudioFormat.fileExtension(try handle.read(upToCount: 32) ?? Data())
            try FileManager.default.createDirectory(at: folder(job.id), withIntermediateDirectories: true)
            let name = "result." + ext, destination = folder(job.id).appendingPathComponent("result." + ext)
            if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
            try FileManager.default.moveItem(at: location, to: destination)
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: destination.path)
            native.removeValue(forKey: job.id); job.taskID = nil; job.sessionID = nil; job.state = .ready; job.resultName = name
            job.received = size; job.expected = size; job.error = nil; jobs[job.id] = job
            try persist(); try? FileManager.default.removeItem(at: resumeFile(job.id)); pump(); publish()
        } catch { fail(job, message: error.localizedDescription, kind: .file) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard var job = job(for: task, session: session), let error = error else { return }
        native.removeValue(forKey: job.id); job.taskID = nil; job.sessionID = nil
        let ns = error as NSError
        let resume = ns.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        if let data = resume {
            try? data.write(to: resumeFile(job.id), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } else if job.usedResumeData { try? FileManager.default.removeItem(at: resumeFile(job.id)) }
        if job.retryCount < 3 && ns.code != NSURLErrorCancelled {
            // If resumption is unavailable, try an alternate CDN rather than retrying a broken hostname forever.
            if resume == nil, !job.usedResumeData, job.urlIndex + 1 < job.urls.count { job.urlIndex += 1 }
            job.retryCount += 1; job.state = .queued; jobs[job.id] = job; try? persist(); pump(); publish()
        } else { fail(job, message: "Загрузка прервана. Можно продолжить её или повторить после восстановления сети.", kind: .network) }
    }
    private func retryOrFail(_ value: BackgroundDownload, status: Int) {
        var job = value; native.removeValue(forKey: job.id); job.sessionID = nil; job.taskID = nil
        try? FileManager.default.removeItem(at: resumeFile(job.id))
        if job.urlIndex + 1 < job.urls.count { job.urlIndex += 1; job.state = .queued; jobs[job.id] = job; try? persist(); pump(); publish() }
        else if job.replacement == nil && job.retryCount < 2 {
            job.retryCount += 1; job.urls = []; job.urlIndex = 0; job.state = .queued; jobs[job.id] = job; try? persist(); pump(); publish()
        } else { fail(job, message: "Сервер аудио ответил HTTP \(status). Нажми «Повторить», чтобы получить новую ссылку.", kind: .http) }
    }
    private func fail(_ value: BackgroundDownload, message: String, kind: DownloadFailure) {
        var job = value; native.removeValue(forKey: job.id); job.sessionID = nil; job.taskID = nil
        job.state = .failed; job.failure = kind; job.error = String(message.prefix(600)); jobs[job.id] = job
        try? persist(); pump(); publish()
    }
    private func pauseOnQueue(_ id: UUID, restart: Bool) {
        guard var job = jobs[id], job.isActive, !pausing.contains(id) else { return }
        resolvers.removeValue(forKey: id)?.cancel()
        job.attempt = UUID(); let attempt = job.attempt
        let task = native.removeValue(forKey: id)
        job.taskID = nil; job.sessionID = nil; job.state = .paused; jobs[id] = job; try? persist(); publish()
        guard let task = task else {
            if restart { job.state = .queued; jobs[id] = job; try? persist(); pump() }; return
        }
        pausing.insert(id)
        task.cancel(byProducingResumeData: { data in
            self.queue.async {
                guard var current = self.jobs[id], current.attempt == attempt else { return }
                self.pausing.remove(id)
                if let data = data, !restart { try? data.write(to: self.resumeFile(id), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) }
                else { try? FileManager.default.removeItem(at: self.resumeFile(id)); current.received = 0; current.expected = 0 }
                let requestedResume = self.resumeAfterPause.remove(id) != nil
                if restart || requestedResume { current.state = .queued }
                self.jobs[id] = current; try? self.persist(); self.pump(); self.publish()
            }
        })
    }
    private func remove(_ id: UUID) {
        guard jobs.removeValue(forKey: id) != nil else { return }
        pausing.remove(id); resumeAfterPause.remove(id)
        resolvers.removeValue(forKey: id)?.cancel(); native.removeValue(forKey: id)?.cancel()
        try? persist(); try? FileManager.default.removeItem(at: folder(id))
    }
    private func retryNetworkFailures() {
        for value in Array(jobs.values) where value.account == activeAccount && value.state == .failed && value.failure == .network {
            var job = value; job.state = .queued; job.retryCount = 0; job.error = nil; jobs[job.id] = job
        }
    }
    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        if let id = session.configuration.identifier { drained.insert(id) }
        finishEvents()
    }
    private func finishEvents() {
        guard restored, resolvers.isEmpty else { return }
        for id in Array(drained) {
            guard let callback = completions.removeValue(forKey: id) else { continue }
            drained.remove(id); DispatchQueue.main.async(execute: callback)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        _ = BackgroundDownloads.shared; return true
    }
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
        BackgroundDownloads.shared.handleEvents(identifier: identifier, completion: completionHandler)
    }
    func applicationDidBecomeActive(_ application: UIApplication) { BackgroundDownloads.shared.setForeground(true) }
    func applicationDidEnterBackground(_ application: UIApplication) { BackgroundDownloads.shared.setForeground(false) }
}
