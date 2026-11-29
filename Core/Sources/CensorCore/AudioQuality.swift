import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

struct QualityConnection: Equatable, Sendable {
    var known = false
    var connected = false
    var unmetered = false
    var expensive = false
    var constrained = false
}
enum ResolvedAudioQuality: String, Codable, Hashable, Sendable {
    case economy = "nq", high = "hq"
    var title: String { self == .economy ? "Экономия" : "Высокое" }
    func downloadFingerprint(replacement: URL?) -> String { replacement?.absoluteString ?? "original:" + rawValue }
    func orderedLegacyVariants(_ values: [[String: Any]]) -> [[String: Any]] {
        values.filter { $0["codec"] as? String == "mp3" && $0["preview"] as? Bool == false }.sorted {
            let left = $0["bitrateInKbps"] as? Int ?? 0, right = $1["bitrateInKbps"] as? Int ?? 0
            if left <= 0 || right <= 0 { return left > 0 && right <= 0 }
            return self == .economy ? left < right : left > right
        }
    }
}
enum AudioQualityMode: String, CaseIterable, Codable, Identifiable, Hashable, Sendable {
    case automatic, economy, high
    var id: String { rawValue }
    var title: String { switch self { case .automatic: return "Авто"; case .economy: return "Экономия"; case .high: return "Высокое" } }
    func resolved(on connection: QualityConnection) -> ResolvedAudioQuality {
        switch self {
        case .economy: return .economy
        case .high: return .high
        case .automatic:
            return connection.known && connection.connected && connection.unmetered && !connection.expensive && !connection.constrained ? .high : .economy
        }
    }
}

#if canImport(CryptoKit)
enum MusicFileRequest {
    static func url(trackID: String, timestamp: String, quality: ResolvedAudioQuality) -> URL {
        let message = timestamp + trackID + quality.rawValue + "mp3raw"
        let key = SymmetricKey(data: Data("kzqU4XhfCaY6B6JTHODeq5".utf8))
        let digest = HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: key)
        let signature = String(Data(digest).base64EncodedString().dropLast())
        return MusicRequest.url(path: "get-file-info", query: [URLQueryItem(name: "ts", value: timestamp),
            URLQueryItem(name: "trackId", value: trackID), URLQueryItem(name: "quality", value: quality.rawValue),
            URLQueryItem(name: "codecs", value: "mp3"), URLQueryItem(name: "transports", value: "raw"), URLQueryItem(name: "sign", value: signature)])
    }
}
#endif
