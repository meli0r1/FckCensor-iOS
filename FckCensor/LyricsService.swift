import Foundation
import CryptoKit

struct LyricsDocument: Codable, Sendable {
    let lines: [LyricsLine]
    let attribution: String?
    let originalForReplacement: Bool
}
enum LyricsError: LocalizedError {
    case unavailable, replacementMissing
    var errorDescription: String? {
        switch self {
        case .unavailable: return "Текст этой песни пока недоступен."
        case .replacementMissing: return "Для этой версии без цензуры в базе пока нет текста. Можно открыть текст оригинала без подсветки строк."
        }
    }
}

@MainActor
enum LyricsService {
    static func load(_ track: CensorTrack, replaced: Bool, original: Bool, library: LibraryModel) async throws -> LyricsDocument {
        let key = track.id + (replaced && !original ? ":replacement:" + (track.lyricsURL?.absoluteString ?? "none") : original ? ":plain-original" : ":original")
        let hash = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        let cache = library.userDirectory?.appendingPathComponent("Lyrics", isDirectory: true)
        if let cache = cache { try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true) }
        let file = cache?.appendingPathComponent(hash + ".json")
        if let file = file, let data = try? Data(contentsOf: file), let document = try? JSONDecoder().decode(LyricsDocument.self, from: data) { return document }
        let text: String; let attribution: String?
        if replaced && !original {
            guard let url = track.lyricsURL else { throw LyricsError.replacementMissing }
            text = try await fetch(url); attribution = "База замен"
        } else {
            let formats = original ? ["TEXT"] : ["LRC", "TEXT"]
            var found: (String, String?)?
            var lastError: Error = LyricsError.unavailable
            for format in formats {
                do {
                    let timestamp = String(Int(Date().timeIntervalSince1970))
                    let key = SymmetricKey(data: Data("p93jhgh689SBReK6ghtw62".utf8))
                    let signature = Data(HMAC<SHA256>.authenticationCode(for: Data((track.id + timestamp).utf8), using: key)).base64EncodedString()
                    let data = try await MusicAPI.data("tracks/\(track.id)/lyrics", query: [URLQueryItem(name: "format", value: format), URLQueryItem(name: "timeStamp", value: timestamp), URLQueryItem(name: "sign", value: signature)])
                    guard let result = try MusicAPI.result(data) as? [String: Any], let raw = result["downloadUrl"] as? String, let url = MediaAddress.https(raw) else { throw LyricsError.unavailable }
                    let writers = (result["writers"] as? [String] ?? []).joined(separator: ", ")
                    let major = result["major"] as? [String: Any] ?? [:]
                    let source = major["prettyName"] as? String ?? major["name"] as? String ?? "Яндекс Музыка"
                    found = (try await fetch(url), writers.isEmpty ? source : source + " · " + writers); break
                } catch { try Task.checkCancellation(); lastError = error }
            }
            guard let found = found else { throw lastError }
            text = found.0; attribution = found.1
        }
        var lines = LyricsParser.parse(text)
        guard !lines.isEmpty else { throw LyricsError.unavailable }
        if replaced && original { lines = lines.map { LyricsLine(id: $0.id, time: nil, text: $0.text) } }
        let document = LyricsDocument(lines: lines, attribution: attribution, originalForReplacement: replaced && original)
        if let file = file { try? JSONEncoder().encode(document).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) }
        return document
    }
    private static func fetch(_ url: URL) async throws -> String {
        let (data, response) = try await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 20))
        guard (response as? HTTPURLResponse)?.statusCode == 200, data.count <= 2 * 1024 * 1024,
              let text = String(data: data, encoding: .utf8) else { throw LyricsError.unavailable }
        return text
    }
}
