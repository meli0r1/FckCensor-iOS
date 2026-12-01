import Foundation
import Combine
import CryptoKit
import ImageIO

enum DownloadPresentationPhase: Equatable {
    case idle, preparing, downloading, waiting, paused, saving, ready, failed
    var busy: Bool { self == .preparing || self == .downloading || self == .waiting || self == .saving }
}

struct DownloadPresentation: Equatable {
    var phase: DownloadPresentationPhase = .idle
    var progress: Double?
    var transferID: UUID?
    var savedCount = 0
    var totalCount = 1
    var detail: String?
    var percent: Int? { progress.map { Int((min(1, max(0, $0)) * 100).rounded(.down)) } }
    var caption: String {
        switch phase {
        case .idle: return "Скачать"
        case .preparing: return "Готовим загрузку"
        case .downloading: return percent.map { "Скачивается: \($0)%" } ?? "Скачивается"
        case .waiting: return detail ?? "Ожидаем загрузку"
        case .paused: return percent.map { "На паузе: \($0)%" } ?? "На паузе"
        case .saving: return detail ?? "Скачано, сохраняем"
        case .ready: return "Скачано"
        case .failed: return "Не удалось скачать — повторить"
        }
    }
}

@MainActor
final class OfflineModel: ObservableObject {
    @Published private(set) var records: [OfflineRecord] = []
    @Published private(set) var transfers: [BackgroundDownload] = []
    @Published private(set) var queuedCount = 0
    @Published private(set) var currentTitle: String?
    @Published private(set) var waiting = false
    // Visible immediately, before the background service sends its first snapshot.
    @Published private(set) var pendingDownloadKeys = Set<String>()
    @Published var message: String?
    @Published var wifiOnly = UserDefaults.standard.object(forKey: "offlineWiFiOnly") as? Bool ?? true {
        didSet { UserDefaults.standard.set(wifiOnly, forKey: "offlineWiFiOnly"); service.settingsChanged() }
    }
    @Published var limitMB = UserDefaults.standard.object(forKey: "offlineLimitMB") as? Int ?? 1000 {
        didSet { UserDefaults.standard.set(limitMB, forKey: "offlineLimitMB"); service.settingsChanged(); refresh() }
    }
    private struct LegacyRequest: Decodable { let track: YandexTrack; let replacement: CensorTrack?; var qualityMode: AudioQualityMode? }
    private let service = BackgroundDownloads.shared
    private weak var library: LibraryModel?
    private weak var preferences: AudioPreferences?
    private var accountID: String?
    private var directory: URL?
    private var generation = UUID()
    private var observer: NSObjectProtocol?
    private var refreshTask: Task<Void, Never>?
    private var importing = Set<UUID>()
    private var blockedForSpace = Set<UUID>()
    private var cancelledImports = Set<UUID>()
    private var pendingDownloadIDs: [String: UUID] = [:]
    private var enqueueTasks: [UUID: Task<Void, Never>] = [:]
    var currentFile: URL?

    init() {
        observer = NotificationCenter.default.addObserver(forName: BackgroundDownloads.changed, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refresh() }
        }
    }
    var usedBytes: Int64 { records.reduce(0) { $0 + $1.bytes } }
    var usage: String { ByteCountFormatter.string(fromByteCount: usedBytes, countStyle: .file) }
    func bind(_ library: LibraryModel, preferences: AudioPreferences) {
        self.library = library; self.preferences = preferences
        guard accountID != library.accountID else { refresh(); return }
        let previous = accountID
        generation = UUID(); refreshTask?.cancel(); refreshTask = nil
        enqueueTasks.values.forEach { $0.cancel() }; enqueueTasks = [:]; pendingDownloadIDs = [:]
        if let previous = previous { service.cancel(account: previous) }
        accountID = library.accountID; transfers = []; records = []; importing = []; blockedForSpace = []; cancelledImports = []; pendingDownloadKeys = []
        queuedCount = 0; currentTitle = nil; waiting = false
        directory = library.userDirectory?.appendingPathComponent("Offline", isDirectory: true)
        guard let directory = directory, let account = accountID else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var folder = directory; var values = URLResourceValues(); values.isExcludedFromBackup = true; try folder.setResourceValues(values)
            if let data = try? Data(contentsOf: directory.appendingPathComponent("index.json")) {
                records = (try JSONDecoder().decode([OfflineRecord].self, from: data)).filter { $0.media(in: directory) != nil }
            }
            pruneOrphans(in: directory)
            let pendingFile = directory.appendingPathComponent("pending.json")
            if let data = try? Data(contentsOf: pendingFile), let legacy = try? JSONDecoder().decode([LegacyRequest].self, from: data), !legacy.isEmpty {
                let jobs = legacy.map { BackgroundDownload(account: account, track: $0.track, replacement: $0.replacement, qualityMode: $0.qualityMode ?? .high) }
                let run = generation
                Task {
                    do { try await service.enqueue(jobs); if run == generation { try? FileManager.default.removeItem(at: pendingFile); refresh() } }
                    catch { if run == generation { message = "Не удалось восстановить очередь загрузок: \(error.localizedDescription)" } }
                }
            }
            refresh()
        } catch { message = "Загрузки: \(error.localizedDescription)" }
    }
    func prepared(_ track: YandexTrack, version: TrackVersion, replacement: CensorTrack?) -> (track: CensorTrack, source: AudioSource, replaced: Bool)? {
        let useReplacement = version == .replacement || (version == .automatic && replacement != nil)
        return preparedRecord(track.id + (useReplacement ? ":replacement" : ":original"))
    }
    func preparedRecord(_ key: String) -> (track: CensorTrack, source: AudioSource, replaced: Bool)? {
        guard let directory = directory, let record = records.first(where: { $0.id == key }), let media = record.media(in: directory) else { return nil }
        return (media, .file(media.audio), record.replacement)
    }
    func displayTrack(_ record: OfflineRecord) -> YandexTrack {
        var track = record.track
        if let directory = directory { track.cover = record.media(in: directory)?.cover ?? track.cover }
        return track
    }
    func has(_ id: String) -> Bool { records.contains { $0.track.id == id } }
    func downloadPresentation(for track: YandexTrack, forceReplacement: Bool = false) -> DownloadPresentation {
        guard let selection = downloadSelection(for: track, forceReplacement: forceReplacement) else { return DownloadPresentation() }
        if records.contains(where: { $0.id == selection.key && $0.fingerprint == selection.fingerprint }) {
            return DownloadPresentation(phase: .ready, progress: 1, savedCount: 1)
        }
        if pendingDownloadKeys.contains(selection.key) { return DownloadPresentation(phase: .preparing) }
        guard let job = transfers.first(where: { $0.key == selection.key }) else { return DownloadPresentation() }
        let phase: DownloadPresentationPhase
        switch job.state {
        case .queued, .preparing: phase = .preparing
        case .downloading: phase = .downloading
        case .waiting: phase = .waiting
        case .paused: phase = .paused
        case .ready: phase = .saving
        case .failed: phase = .failed
        }
        return DownloadPresentation(phase: phase, progress: job.state == .ready ? 1 : job.progress, transferID: job.id,
            detail: job.state == .ready && blockedForSpace.contains(job.id) ? "Скачано — нужно освободить место" : job.error)
    }
    func downloadPresentation(for tracks: [YandexTrack]) -> DownloadPresentation {
        var seen = Set<String>()
        let values = tracks.compactMap { track -> DownloadPresentation? in
            guard let selection = downloadSelection(for: track), seen.insert(selection.key).inserted else { return nil }
            return downloadPresentation(for: track)
        }
        guard !values.isEmpty else { return DownloadPresentation(totalCount: 0) }
        let saved = values.filter { $0.phase == .ready }.count
        if saved == values.count { return DownloadPresentation(phase: .ready, progress: 1, savedCount: saved, totalCount: values.count) }
        // Each song contributes one equal share. Unknown lengths contribute no partial
        // progress until the system reports it; this never invents downloaded bytes.
        let hasMeasuredProgress = values.contains { $0.progress != nil }
        let progress = hasMeasuredProgress ? values.reduce(0.0) { $0 + ($1.progress ?? 0) } / Double(values.count) : nil
        let phase: DownloadPresentationPhase
        if values.contains(where: { $0.phase == .downloading }) { phase = .downloading }
        else if values.contains(where: { $0.phase == .preparing }) { phase = .preparing }
        else if values.contains(where: { $0.phase == .waiting }) { phase = .waiting }
        else if values.contains(where: { $0.phase == .saving }) { phase = .saving }
        else if values.contains(where: { $0.phase == .paused }) { phase = .paused }
        else if values.contains(where: { $0.phase == .failed }) { phase = .failed }
        else { phase = .idle }
        return DownloadPresentation(phase: phase, progress: progress, savedCount: saved, totalCount: values.count,
            detail: phase == .waiting ? values.first(where: { $0.phase == .waiting })?.detail : nil)
    }
    private struct DownloadSelection {
        let key: String
        let replacement: CensorTrack?
        let fingerprint: String
        let mode: AudioQualityMode
    }
    private func downloadSelection(for track: YandexTrack, forceReplacement: Bool = false) -> DownloadSelection? {
        guard let library = library else { return nil }
        let version = forceReplacement ? TrackVersion.replacement : library.version(for: track.id)
        var replacement = version == .original ? nil : library.replacement(for: track)
        if version == .replacement && replacement == nil {
            replacement = records.first(where: { $0.id == track.id + ":replacement" })?.metadata
        }
        guard version != .replacement || replacement != nil else { return nil }
        let mode = preferences?.downloads ?? .high
        let quality = mode.resolved(on: preferences?.connection ?? QualityConnection())
        return DownloadSelection(key: track.id + (replacement == nil ? ":original" : ":replacement"), replacement: replacement,
            fingerprint: quality.downloadFingerprint(replacement: replacement?.audio), mode: mode)
    }
    func retry(_ id: UUID? = nil) {
        blockedForSpace = []
        for job in transfers where (id == nil || id == job.id) && (job.state == .failed || job.state == .paused) {
            pendingDownloadKeys.insert(job.key); pendingDownloadIDs[job.key] = job.id
        }
        service.retry(id); refresh()
    }
    func pause(_ id: UUID) {
        if let key = transfers.first(where: { $0.id == id })?.key { pendingDownloadKeys.remove(key); pendingDownloadIDs.removeValue(forKey: key) }
        service.pause(id); AppFeedback.tap()
    }
    func cancel(_ id: UUID) {
        refreshTask?.cancel()
        cancelledImports.insert(id)
        if let key = transfers.first(where: { $0.id == id })?.key { pendingDownloadKeys.remove(key); pendingDownloadIDs.removeValue(forKey: key) }
        service.cancel(id); AppFeedback.tap()
    }
    func cancel() {
        cancelledImports.formUnion(transfers.map(\.id)); pendingDownloadKeys = []; pendingDownloadIDs = [:]
        enqueueTasks.values.forEach { $0.cancel() }; enqueueTasks = [:]
        if let account = accountID { service.cancel(account: account) }; refresh()
    }
    func enqueue(_ tracks: [YandexTrack]) {
        guard library != nil, let account = accountID, directory != nil else { message = "Сначала подключи аккаунт."; return }
        var jobs: [BackgroundDownload] = []
        var retryIDs: [UUID] = []
        for track in tracks {
            guard let selection = downloadSelection(for: track) else { message = "Для \(track.title) пока нет замены в базе."; continue }
            guard !pendingDownloadKeys.contains(selection.key), !jobs.contains(where: { $0.key == selection.key }) else { continue }
            if records.contains(where: { $0.id == selection.key && $0.fingerprint == selection.fingerprint }) { continue }
            if let current = transfers.first(where: { $0.key == selection.key }) {
                if current.state != .failed && current.state != .paused { continue }
                if current.qualityMode == selection.mode && current.replacement?.audio == selection.replacement?.audio {
                    pendingDownloadKeys.insert(selection.key); pendingDownloadIDs[selection.key] = current.id; retryIDs.append(current.id); continue
                }
                cancelledImports.insert(current.id); service.cancel(current.id)
            }
            let job = BackgroundDownload(account: account, track: track, replacement: selection.replacement, qualityMode: selection.mode)
            pendingDownloadKeys.insert(selection.key); pendingDownloadIDs[selection.key] = job.id; jobs.append(job)
        }
        guard !jobs.isEmpty || !retryIDs.isEmpty else { return }
        refreshTask?.cancel()
        for id in retryIDs { service.retry(id) }
        let run = generation, requestID = UUID(), requestedJobs = jobs
        enqueueTasks[requestID] = Task {
            defer { enqueueTasks.removeValue(forKey: requestID) }
            do {
                try Task.checkCancellation()
                try await service.enqueue(requestedJobs)
                try Task.checkCancellation()
                if run == generation { AppFeedback.success(); refresh() }
            } catch {
                if run == generation {
                    for job in requestedJobs where pendingDownloadIDs[job.key] == job.id {
                        pendingDownloadKeys.remove(job.key); pendingDownloadIDs.removeValue(forKey: job.key)
                    }
                    if !Task.isCancelled { message = "Не удалось добавить загрузки: \(error.localizedDescription)" }
                    refresh()
                }
            }
        }
    }
    func remove(_ record: OfflineRecord) {
        guard let directory = directory, record.media(in: directory)?.audio != currentFile else { return }
        do {
            let previous = records
            records.removeAll { $0.id == record.id }
            do { try save() } catch { records = previous; throw error }
            for name in [record.fileName, record.coverName].compactMap({ $0 }) {
                if let url = OfflineRecord.safeFile(name, in: directory) { try? FileManager.default.removeItem(at: url) }
            }
            AppFeedback.tap(); service.settingsChanged(); refresh()
        } catch { message = "Не удалось удалить загрузку: \(error.localizedDescription)" }
    }
    private func save() throws {
        guard let directory = directory else { return }
        try JSONEncoder().encode(records).write(to: directory.appendingPathComponent("index.json"), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
    private func refresh() {
        guard let account = accountID else { return }
        // Progress notifications may arrive while importing a file. Imports are idempotent per job.
        refreshTask?.cancel()
        let run = generation
        refreshTask = Task { [weak self] in
            guard let self = self else { return }
            let jobs = await self.service.snapshot(account: account)
            guard !Task.isCancelled, self.generation == run else { return }
            self.transfers = jobs
            for job in jobs where self.pendingDownloadIDs[job.key] == job.id && job.state != .paused {
                self.pendingDownloadKeys.remove(job.key); self.pendingDownloadIDs.removeValue(forKey: job.key)
            }
            self.queuedCount = jobs.count
            self.currentTitle = jobs.first(where: { $0.state == .downloading || $0.state == .preparing })?.track.title
            self.waiting = jobs.contains { $0.state == .waiting }
            for job in jobs where job.state == .ready && !self.importing.contains(job.id) {
                self.importing.insert(job.id)
                // Keep this task independent of later progress snapshots.
                Task { [weak self] in
                    guard let self = self else { return }
                    await self.importFile(job, run: run)
                    if self.generation == run { self.importing.remove(job.id) }
                }
            }
        }
    }
    private func importFile(_ job: BackgroundDownload, run: UUID) async {
        guard generation == run, !cancelledImports.contains(job.id), let directory = directory, let media = job.metadata,
              let file = service.resultFile(job), FileManager.default.fileExists(atPath: file.path) else { return }
        if records.contains(where: { $0.id == job.key && $0.fingerprint == job.fingerprint }) { service.acknowledge(job.id); return }
        let previous = records.first { $0.id == job.key }
        guard DownloadBudget.fits(file: job.received, used: usedBytes, replacing: previous?.bytes ?? 0, limit: Int64(max(128, limitMB)) * 1_000_000) else {
            if blockedForSpace.insert(job.id).inserted { message = "Файл загружен. Освободи место в загрузках или увеличь лимит, чтобы сохранить \(job.track.title)." }
            return
        }
        let stem = SHA256.hash(data: Data((job.key + job.fingerprint).utf8)).map { String(format: "%02x", $0) }.joined()
        let name = stem + "." + file.pathExtension, destination = directory.appendingPathComponent(stem + "." + file.pathExtension)
        let staging = directory.appendingPathComponent(stem + "-" + UUID().uuidString + ".part")
        defer { try? FileManager.default.removeItem(at: staging) }
        do {
            try await Task.detached(priority: .utility) {
                try FileManager.default.copyItem(at: file, to: staging)
                try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: staging.path)
            }.value
            guard generation == run, accountID == job.account, !cancelledImports.contains(job.id) else { return }
            var cover = try? await saveCover(media.cover, stem: stem, directory: directory)
            guard generation == run, accountID == job.account, !cancelledImports.contains(job.id) else { return }
            // Another file can have finished while this cover was loading; check the quota again.
            let previous = records.first { $0.id == job.key }
            guard DownloadBudget.fits(file: job.received, used: usedBytes, replacing: previous?.bytes ?? 0, limit: Int64(max(128, limitMB)) * 1_000_000) else { return }
            if let candidate = cover, !DownloadBudget.fits(file: job.received + candidate.bytes, used: usedBytes, replacing: previous?.bytes ?? 0, limit: Int64(max(128, limitMB)) * 1_000_000) {
                try? FileManager.default.removeItem(at: directory.appendingPathComponent(candidate.name)); cover = nil
            }
            let record = OfflineRecord(id: job.key, track: job.track, metadata: media, fileName: name, coverName: cover?.name,
                bytes: job.received + (cover?.bytes ?? 0), replacement: job.replacement != nil, fingerprint: job.fingerprint, saved: Date(), requestedQuality: job.replacement == nil ? job.quality : nil)
            let created = !FileManager.default.fileExists(atPath: destination.path)
            if created { try FileManager.default.moveItem(at: staging, to: destination) }
            let oldRecords = records
            records.removeAll { $0.id == job.key }; records.append(record)
            do { try save() }
            catch { records = oldRecords; if created { try? FileManager.default.removeItem(at: destination) }; throw error }
            if let previous = previous, previous.fileName != name, let old = OfflineRecord.safeFile(previous.fileName, in: directory), old != currentFile { try? FileManager.default.removeItem(at: old) }
            if let previous = previous, let oldName = previous.coverName, oldName != cover?.name, OfflineRecord.safeFile(previous.fileName, in: directory) != currentFile,
               let old = OfflineRecord.safeFile(oldName, in: directory) { try? FileManager.default.removeItem(at: old) }
            blockedForSpace.remove(job.id); service.acknowledge(job.id)
        } catch { if generation == run, !cancelledImports.contains(job.id) { message = "Не удалось сохранить \(job.track.title): \(error.localizedDescription)" } }
    }
    private func saveCover(_ url: URL?, stem: String, directory: URL) async throws -> (name: String, bytes: Int64)? {
        guard var url = url else { return nil }
        if url.host?.hasSuffix("yandex.net") == true || url.host?.hasSuffix("yandex.ru") == true { url = URL(string: url.absoluteString.replacingOccurrences(of: "/400x400", with: "/1000x1000")) ?? url }
        let config = URLSessionConfiguration.ephemeral; config.allowsCellularAccess = !wifiOnly
        let session = URLSession(configuration: config); defer { session.invalidateAndCancel() }
        let (temporary, response) = try await session.download(for: URLRequest(url: url, timeoutInterval: 5))
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard (response as? HTTPURLResponse)?.statusCode == 200, let count = try temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              count <= 5 * 1024 * 1024, CGImageSourceCreateWithURL(temporary as CFURL, nil) != nil else { return nil }
        let name = stem + ".cover", destination = directory.appendingPathComponent(stem + ".cover")
        if !FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.copyItem(at: temporary, to: destination) }
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: destination.path)
        return (name, Int64(count))
    }
    private func pruneOrphans(in directory: URL) {
        let referenced = Set(records.flatMap { [$0.fileName, $0.coverName].compactMap { $0 } })
        let pattern = #"^[a-f0-9]{64}(?:-[A-Fa-f0-9-]{36})?\.(mp3|m4a|aac|flac|wav|cover|part)$"#
        for file in (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])) ?? [] {
            guard !referenced.contains(file.lastPathComponent), file.lastPathComponent.range(of: pattern, options: .regularExpression) != nil,
                  let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]), values.isRegularFile == true, values.isSymbolicLink != true else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }
}
