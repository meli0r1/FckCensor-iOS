import Foundation

enum DownloadState: String, Codable, Sendable { case queued, preparing, downloading, waiting, paused, ready, failed }
enum DownloadFailure: String, Codable, Sendable { case network, http, file, account }

struct BackgroundDownload: Identifiable, Codable, Sendable {
    var id = UUID()
    let account: String
    let track: YandexTrack
    let replacement: CensorTrack?
    let qualityMode: AudioQualityMode
    var quality: ResolvedAudioQuality = .high
    var metadata: CensorTrack?
    var urls: [URL] = []
    var urlIndex = 0
    var state = DownloadState.queued
    var received: Int64 = 0
    var expected: Int64 = 0
    var retryCount = 0
    var failure: DownloadFailure?
    var error: String?
    var sessionID: String?
    var taskID: Int?
    var usedResumeData = false
    var resultName: String?
    var attempt = UUID()
    var created = Date()
    var key: String { track.id + (replacement == nil ? ":original" : ":replacement") }
    var fingerprint: String { quality.downloadFingerprint(replacement: replacement?.audio) }
    var progress: Double? { expected > 0 ? min(1, max(0, Double(received) / Double(expected))) : nil }
    var isActive: Bool { state != .failed && state != .paused && state != .ready }
    var hasNativeTask: Bool { sessionID != nil && taskID != nil }
    var estimatedBytes: Int64 {
        let duration = (track.durationMs ?? 240000) / 1000
        let seconds = duration.isFinite ? max(30, min(7200, duration)) : 240
        return Int64(seconds * (quality == .high ? 40000 : 16000))
    }
    static func validAccount(_ value: String) -> Bool { !value.isEmpty && value.utf8.count <= 32 && value.utf8.allSatisfy { (48...57).contains($0) } }
}

enum DownloadBudget {
    static let maxFileBytes: Int64 = 200 * 1024 * 1024
    static func fits(file: Int64, used: Int64, replacing: Int64, limit: Int64) -> Bool {
        guard file > 0, file <= maxFileBytes, used >= 0, replacing >= 0, replacing <= used, limit >= 0 else { return false }
        let retained = used - replacing
        return retained <= limit && file <= limit - retained
    }
}
