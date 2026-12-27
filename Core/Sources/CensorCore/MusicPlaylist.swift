import Foundation
import CoreFoundation

struct MusicPlaylist: Identifiable, Codable, Equatable, Sendable {
    let owner: String
    let kind: String
    let title: String
    let cover: URL?
    let count: Int
    var id: String { owner + ":" + kind }

    static func parse(_ value: [String: Any], owner fallback: String? = nil) -> MusicPlaylist? {
        let nested = value["playlist"] as? [String: Any]
        let playlist = nested ?? value
        let user = playlist["owner"] as? [String: Any] ?? [:]
        let wrapperUser = nested == nil ? [:] : value["owner"] as? [String: Any] ?? [:]
        let rawOwner = [user["uid"], user["id"], playlist["owner"], playlist["ownerUid"], playlist["ownerId"], playlist["uid"],
            wrapperUser["uid"], value["ownerUid"], value["ownerId"]].compactMap(identifier).first
        let rawKind = playlist["kind"] ?? (nested == nil ? nil : value["kind"])
        let composite = compositeID(rawKind) ?? compositeID(playlist["id"]) ?? (nested == nil ? nil : compositeID(value["id"]))
        let owner: String
        let kind: String
        if let composite = composite {
            guard rawOwner == nil || rawOwner == composite.owner else { return nil }
            owner = composite.owner; kind = composite.kind
        } else {
            guard let foundOwner = rawOwner ?? identifier(fallback), let foundKind = identifier(rawKind) else { return nil }
            owner = foundOwner; kind = foundKind
        }
        let cover = playlist["cover"] as? [String: Any] ?? [:]
        let uri = cover["uri"] as? String ?? (cover["itemsUri"] as? [String])?.first ?? playlist["coverUri"] as? String ?? ""
        let title = (playlist["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let count = identifier(playlist["trackCount"]).flatMap(Int.init) ?? 0
        return MusicPlaylist(owner: owner, kind: kind, title: title.isEmpty ? "Плейлист" : title,
            cover: MediaAddress.https(uri.replacingOccurrences(of: "%%", with: "400x400")), count: count)
    }

    static func parseList(_ result: Any, owner fallback: String? = nil) throws -> [MusicPlaylist] {
        guard let rows = result as? [Any] else { throw MusicPlaylistError.malformed }
        var parsed: [MusicPlaylist] = []
        var seen = Set<String>()
        for raw in rows {
            guard let row = raw as? [String: Any] else { throw MusicPlaylistError.malformed }
            // A deleted liked playlist may be represented explicitly by null.
            if row["playlist"] is NSNull { continue }
            guard let playlist = parse(row, owner: fallback) else { throw MusicPlaylistError.malformed }
            if seen.insert(playlist.id).inserted { parsed.append(playlist) }
        }
        return parsed
    }

    private static func compositeID(_ value: Any?) -> (owner: String, kind: String)? {
        guard let text = value as? String else { return nil }
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, let owner = identifier(String(parts[0])), let kind = identifier(String(parts[1])) else { return nil }
        return (owner, kind)
    }

    private static func identifier(_ value: Any?) -> String? {
        let raw: String
        if let text = value as? String { raw = text }
        else if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            raw = NSDecimalNumber(decimal: number.decimalValue).stringValue
        } else { return nil }
        let pieces = raw.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ".", omittingEmptySubsequences: false)
        guard (1...2).contains(pieces.count),
              pieces.count == 1 || !pieces[1].isEmpty && pieces[1].utf8.allSatisfy({ $0 == 48 }),
              let digits = pieces.first, !digits.isEmpty, digits.count <= 64,
              digits.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        let trimmed = digits.drop(while: { $0 == "0" })
        return trimmed.isEmpty ? "0" : String(trimmed)
    }
}

enum MusicPlaylistError: LocalizedError {
    case malformed
    var errorDescription: String? { "Яндекс вернул непонятный список плейлистов." }
}

/// Nil means the endpoint failed; an empty array means it succeeded and its
/// category is now empty. Never replace a failed category with an empty list.
struct MusicPlaylistSnapshot: Sendable {
    let own: [MusicPlaylist]?
    let liked: [MusicPlaylist]?
    let notice: String?

    func merged(with cached: [MusicPlaylist], owner: String) -> [MusicPlaylist] {
        let own = self.own ?? cached.filter { $0.owner == owner }
        let liked = self.liked ?? cached.filter { $0.owner != owner }
        var seen = Set<String>()
        return (own + liked).filter { seen.insert($0.id).inserted }
    }
}
