import Foundation
import Combine
import CryptoKit
import ImageIO

@MainActor
final class OfflineModel: ObservableObject {
    @Published private(set) var records: [OfflineRecord] = []
    @Published private(set) var transfers: [BackgroundDownload] = []
    @Published private(set) var queuedCount = 0
    @Published private(set) var currentTitle: String?
    @Published private(set) var waiting = false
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
        if let previous = previous { service.cancel(account: previous) }
        accountID = library.accountID; transfers = []; records = []; importing = []; blockedForSpace = []; cancelledImports = []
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
    func retry(_ id: UUID? = nil) { blockedForSpace = []; service.retry(id); refresh() }
    func pause(_ id: UUID) { service.pause(id); AppFeedback.tap() }
    func cancel(_ id: UUID) { cancelledImports.insert(id); service.cancel(id); AppFeedback.tap() }
    func cancel() { cancelledImports.formUnion(transfers.map(\.id)); if let account = accountID { service.cancel(account: account) }; refresh() }
    func enqueue(_ tracks: [YandexTrack]) {
        guard let library = library, let account = accountID, directory != nil else { message = "Сначала подключи аккаунт."; return }
        let mode = preferences?.downloads ?? .high
        let quality = mode.resolved(on: preferences?.connection ?? QualityConnection())
        var jobs: [BackgroundDownload] = []
        for track in tracks {
            let version = library.version(for: track.id), replacement = library.version(for: track.id) == .original ? nil : library.replacement(for: track)
            if version == .replacement && replacement == nil { message = "Для \(track.title) пока нет замены в базе."; continue }
            let job = BackgroundDownload(account: account, track: track, replacement: replacement, qualityMode: mode)
            if records.contains(where: { $0.id == job.key && $0.fingerprint == quality.downloadFingerprint(replacement: replacement?.audio) }) { continue }
            if !jobs.contains(where: { $0.key == job.key }) { jobs.append(job) }
        }
        let run = generation
        Task {
            do { try await service.enqueue(jobs); if run == generation { AppFeedback.success(); refresh() } }
            catch { if run == generation { message = "Не удалось добавить загрузки: \(error.localizedDescription)" } }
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
        guard let directory = directory, let media = job.metadata, let file = service.resultFile(job), FileManager.default.fileExists(atPath: file.path) else { return }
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
        } catch { if generation == run { message = "Не удалось сохранить \(job.track.title): \(error.localizedDescription)" } }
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
