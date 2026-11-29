import Foundation

struct CensorTrack: Identifiable, Codable, Equatable, Sendable {
    let id: String
    var title: String
    var artist: String
    var cover: URL?
    let audio: URL
    var durationMs: Double?
    var artistID: String? = nil
    var albumID: String? = nil
    var lyricsURL: URL? = nil
    var albumTitle: String? = nil
    var albumYear: Int? = nil
    var albumPosition: Int? = nil

    var searchText: String { "\(id) \(title) \(artist)" }
}

enum CatalogError: LocalizedError {
    case malformed, empty
    var errorDescription: String? {
        switch self {
        case .malformed: return "Непонятный формат базы замен."
        case .empty: return "В базе нет совместимых аудиозамен."
        }
    }
}

// Mirrors parseListV2 in assets/inject.js. No Electron or account credentials required.
enum CatalogParser {
    static let source = URL(string: "https://raw.githubusercontent.com/fcensor-data/FkCensorData/refs/heads/main/list_v2.json")!
    static let compatibilityVersion = "2.0.0"
    typealias Object = [String: Any]

    static func parse(_ data: Data) throws -> [CensorTrack] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? Object,
              let sources = root["sources"] as? [Object] else { throw CatalogError.malformed }
        var metadata: [String: Object] = [:]
        var albums: [String: Object] = [:]
        var storages: [Object] = []
        for source in sources where supported(source["supportedVersions"]) {
            for (id, value) in source["tracks"] as? Object ?? [:] where metadata[id] == nil {
                if let object = value as? Object { metadata[id] = object }
            }
            for (id, value) in source["albums"] as? Object ?? [:] where albums[id] == nil {
                if let object = value as? Object { albums[id] = object }
            }
            storages = (source["tracksStorages"] as? [Object] ?? []) + storages
        }
        // Restored tracks can inherit their album artwork.
        for (albumID, album) in albums.sorted(by: { $0.key < $1.key }) {
            var position = 0
            for volume in album["volumes"] as? [[Any]] ?? [] {
                for item in volume {
                    defer { position += 1 }
                    guard let id = identifier((item as? Object)?["id"] ?? item) else { continue }
                    var track = metadata[id] ?? [:]
                    if track["coverUri"] == nil { track["coverUri"] = album["coverUri"] }
                    if track["albumId"] == nil { track["albumId"] = albumID }
                    if track["artists"] == nil { track["artists"] = album["artists"] }
                    if identifier(track["albumId"]) == albumID && track["__localAlbumPosition"] == nil { track["__localAlbumPosition"] = position }
                    metadata[id] = track
                }
            }
        }
        var result: [String: CensorTrack] = [:]
        func add(_ id: String, raw: Any?, details: Object, template: String?, templateID: Bool = false) {
            guard result[id] == nil, let raw = raw else { return }
            let text = identifier(raw) ?? ""
            let address: String
            if templateID || !text.contains("://") {
                guard let template = template else { return }
                address = template.replacingOccurrences(of: "%%", with: text)
            } else { address = text }
            guard var url = secureURL(address) else { return }
            if let version = identifier(details["v"]), !version.isEmpty,
               var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                components.queryItems = (components.queryItems ?? []) + [URLQueryItem(name: "v", value: version)]
                if let versioned = components.url { url = versioned }
            }
            let meta = metadata[id] ?? [:]
            let albumID = identifier(meta["albumId"])
            let album = albumID.flatMap { albums[$0] } ?? [:]
            let artists = meta["artists"] as? [Object] ?? []
            let artist = artists.compactMap { $0["name"] as? String }.joined(separator: ", ")
            var title = meta["title"] as? String ?? "Трек \(id)"
            let lyrics = (meta["__fckCensor"] as? Object)?["lyrics"] as? String
            if let version = meta["version"] as? String, !version.isEmpty { title += " (\(version))" }
            result[id] = CensorTrack(id: id, title: title, artist: artist.isEmpty ? "Исполнитель не указан" : artist,
                cover: secureURL((meta["coverUri"] as? String ?? "").replacingOccurrences(of: "%%", with: "400x400")),
                audio: url, durationMs: details["durationMs"] as? Double ?? meta["durationMs"] as? Double,
                artistID: identifier(artists.first?["id"]), albumID: albumID,
                lyricsURL: lyrics.flatMap(secureURL), albumTitle: album["title"] as? String,
                albumYear: album["year"] as? Int ?? (album["releaseDate"] as? String).flatMap { Int($0.prefix(4)) },
                albumPosition: meta["__localAlbumPosition"] as? Int)
        }
        for storage in storages {
            let template = storage["urlTemplate"] as? String
            for (id, value) in storage["tracks"] as? Object ?? [:] {
                let details = value as? Object ?? [:]
                add(id, raw: details["url"] ?? value, details: details, template: template)
            }
            for item in storage["trackIds"] as? [Any] ?? [] {
                let details = item as? Object ?? [:]
                guard let id = identifier(details["id"] ?? item) else { continue }
                add(id, raw: id, details: details, template: template, templateID: true)
            }
        }
        guard !result.isEmpty else { throw CatalogError.empty }
        return result.values.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    static func identifier(_ value: Any?) -> String? {
        if let text = value as? String { return text }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }

    static func secureURL(_ text: String) -> URL? {
        guard !text.isEmpty else { return nil }
        let address = text.contains("://") ? text : "https://" + text
        guard let url = URL(string: address), url.scheme?.lowercased() == "https", url.host != nil else { return nil }
        return url
    }

    static func supported(_ value: Any?) -> Bool {
        guard let value = value else { return true }
        let constraints = value as? [String] ?? (value as? String ?? "").components(separatedBy: "&")
        return constraints.allSatisfy { satisfies(compatibilityVersion, $0) }
    }

    static func satisfies(_ actual: String, _ constraint: String) -> Bool {
        let pattern = #"^(>=|<=|!=|[><=^~])?\s*(\d+(?:\.\d+)*)$"#
        let input = constraint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: input, range: NSRange(input.startIndex..., in: input)) else { return true }
        func group(_ index: Int) -> String {
            guard let range = Range(match.range(at: index), in: input) else { return "" }
            return String(input[range])
        }
        let op = group(1).isEmpty ? ">=" : group(1)
        let version = group(2)
        let cmp = compare(actual, version)
        switch op {
        case ">": return cmp > 0
        case ">=": return cmp >= 0
        case "<": return cmp < 0
        case "<=": return cmp <= 0
        case "=": return cmp == 0
        case "!=": return cmp != 0
        case "^", "~":
            let parts = version.split(separator: ".").compactMap { Int($0) }
            let major = parts.first ?? 0, minor = parts.count > 1 ? parts[1] : 0, patch = parts.count > 2 ? parts[2] : 0
            let upper: String
            if op == "~" { upper = parts.count == 1 ? "\(major + 1).0.0" : "\(major).\(minor + 1).0" }
            else if major > 0 || parts.count == 1 { upper = "\(major + 1).0.0" }
            else if minor > 0 || parts.count == 2 { upper = "0.\(minor + 1).0" }
            else { upper = "0.0.\(patch + 1)" }
            return cmp >= 0 && compare(actual, upper) < 0
        default: return false
        }
    }

    static func compare(_ a: String, _ b: String) -> Int {
        let lhs = a.split(separator: ".").map { Int($0) ?? 0 }
        let rhs = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(lhs.count, rhs.count) {
            let x = i < lhs.count ? lhs[i] : 0, y = i < rhs.count ? rhs[i] : 0
            if x != y { return x < y ? -1 : 1 }
        }
        return 0
    }
}
