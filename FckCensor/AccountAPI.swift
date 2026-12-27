import Foundation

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
    static func playlists(uid: String, force: Bool = false, token: String? = nil) async throws -> [MusicPlaylist] {
        let snapshot = try await playlistSnapshot(uid: uid, force: force, token: token)
        // Diagnostics requesting a complete list must not report a partial read
        // as a successful synchronization. LibraryModel merges partial reads.
        if let notice = snapshot.notice { throw PlaybackFailure(detail: notice) }
        return snapshot.merged(with: [], owner: uid)
    }
    static func playlistSnapshot(uid: String, force: Bool = false, token suppliedToken: String? = nil) async throws -> MusicPlaylistSnapshot {
        guard let token = suppliedToken ?? TokenStore.read() else { throw YandexError.unauthorized }
        async let ownResult = playlistEndpoint("users/\(uid)/playlists/list", owner: uid, force: force, token: token)
        async let likedResult = playlistEndpoint("users/\(uid)/likes/playlists", owner: nil, force: force, token: token)
        let (own, liked) = await (ownResult, likedResult)
        try Task.checkCancellation()
        var ownPlaylists: [MusicPlaylist]?, likedPlaylists: [MusicPlaylist]?
        var failures: [String] = []
        switch own {
        case .success(let playlists): ownPlaylists = playlists
        case .failure(let error):
            if RefreshCancellation.isCancelled(error) { throw CancellationError() }
            failures.append("Свои плейлисты: \(error.localizedDescription)")
        }
        switch liked {
        case .success(let playlists): likedPlaylists = playlists
        case .failure(let error):
            if RefreshCancellation.isCancelled(error) { throw CancellationError() }
            failures.append("Понравившиеся плейлисты: \(error.localizedDescription)")
        }
        let notice = failures.isEmpty ? nil : failures.joined(separator: "\n")
        guard ownPlaylists != nil || likedPlaylists != nil else { throw PlaybackFailure(detail: notice ?? "Не удалось обновить плейлисты.") }
        return MusicPlaylistSnapshot(own: ownPlaylists, liked: likedPlaylists, notice: notice)
    }
    private static func playlistEndpoint(_ path: String, owner: String?, force: Bool, token: String) async -> Result<[MusicPlaylist], Error> {
        do {
            let data = try await MusicAPI.data(path, token: token, force: force)
            try Task.checkCancellation()
            return .success(try MusicPlaylist.parseList(MusicAPI.result(data), owner: owner))
        } catch { return .failure(error) }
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
