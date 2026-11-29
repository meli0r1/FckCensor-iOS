import Foundation

struct MusicPlaylist: Identifiable, Codable, Sendable {
    let owner: String
    let kind: String
    let title: String
    let cover: URL?
    let count: Int
    var id: String { owner + ":" + kind }
    static func parse(_ value: [String: Any], owner fallback: String? = nil) -> MusicPlaylist? {
        let user = value["owner"] as? [String: Any] ?? [:]
        guard let owner = CatalogParser.identifier(user["uid"] ?? value["uid"]) ?? fallback,
              let kind = CatalogParser.identifier(value["kind"]), !owner.isEmpty, !kind.isEmpty else { return nil }
        let cover = value["cover"] as? [String: Any] ?? [:]
        let uri = cover["uri"] as? String ?? (cover["itemsUri"] as? [String])?.first ?? ""
        return MusicPlaylist(owner: owner, kind: kind, title: value["title"] as? String ?? "Плейлист",
            cover: MediaAddress.https(uri.replacingOccurrences(of: "%%", with: "400x400")), count: value["trackCount"] as? Int ?? 0)
    }
}

@MainActor
enum AccountAPI {
    static func react(uid: String, track: String, dislike: Bool, remove: Bool, token: String) async throws {
        let action = AccountReaction(uid: uid, trackID: track, dislike: dislike, remove: remove)
        let data = try await MusicAPI.data(action.path, form: action.form, token: token)
        guard AccountReaction.acknowledged(try MusicAPI.result(data)) else { throw YandexError.malformed }
    }
    static func dislikes(uid: String) async throws -> Set<String> {
        let data = try await MusicAPI.data("users/\(uid)/dislikes/tracks")
        guard let result = try MusicAPI.result(data) as? [String: Any], let library = result["library"] as? [String: Any],
              let rows = library["tracks"] as? [[String: Any]] else { throw YandexError.malformed }
        return Set(rows.compactMap { CatalogParser.identifier($0["id"]) })
    }
    static func playlists(uid: String) async throws -> [MusicPlaylist] {
        let ownData = try await MusicAPI.data("users/\(uid)/playlists/list")
        guard let own = try MusicAPI.result(ownData) as? [[String: Any]] else { throw YandexError.malformed }
        let likedData = try await MusicAPI.data("users/\(uid)/likes/playlists")
        guard let liked = try MusicAPI.result(likedData) as? [[String: Any]] else { throw YandexError.malformed }
        var seen = Set<String>()
        return (own.compactMap { MusicPlaylist.parse($0, owner: uid) } + liked.compactMap {
            ($0["playlist"] as? [String: Any]).flatMap { MusicPlaylist.parse($0) }
        }).filter { seen.insert($0.id).inserted }
    }
    static func playlistTracks(_ playlist: MusicPlaylist) async throws -> [YandexTrack] {
        let data = try await MusicAPI.data("users/\(playlist.owner)/playlists/\(playlist.kind)")
        guard let result = try MusicAPI.result(data) as? [String: Any], let rows = result["tracks"] as? [[String: Any]] else { throw YandexError.malformed }
        var tracks: [String: YandexTrack] = [:]
        let ids = rows.compactMap { row -> String? in
            if let object = row["track"] as? [String: Any], let track = YandexTrack.parse(object) { tracks[track.id] = track; return track.id }
            return CatalogParser.identifier(row["id"])
        }
        let missing = Array(Set(ids.filter { tracks[$0] == nil }))
        for start in stride(from: 0, to: missing.count, by: 100) {
            try Task.checkCancellation()
            let batch = missing[start..<min(start + 100, missing.count)]
            let data = try await MusicAPI.data("tracks", query: [URLQueryItem(name: "track-ids", value: batch.joined(separator: ","))])
            guard let values = try MusicAPI.result(data) as? [[String: Any]] else { throw YandexError.malformed }
            for value in values { if let track = YandexTrack.parse(value) { tracks[track.id] = track } }
        }
        return ids.compactMap { tracks[$0] }
    }
}
