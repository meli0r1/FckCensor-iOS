import Foundation

struct MusicSearchResult: Sendable {
    let artists: [MusicArtist]
    let tracks: [YandexTrack]
}

@MainActor
enum MusicAPI {
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        return URLSession(configuration: configuration)
    }()
    static func data(_ path: String, query: [URLQueryItem] = [], body: [String: Any]? = nil, form: [URLQueryItem]? = nil, token suppliedToken: String? = nil, force: Bool = false) async throws -> Data {
        guard let token = suppliedToken ?? TokenStore.read() else { throw YandexError.unauthorized }
        var request = try MusicRequest.request(path: path, token: token, query: query, body: body, form: form)
        if force {
            request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            request.setValue("no-cache", forHTTPHeaderField: "Pragma")
        }
        let result: (Data, URLResponse)
        do { result = try await session.data(for: request) }
        catch {
            try Task.checkCancellation()
            if RefreshCancellation.isCancelled(error) { throw CancellationError() }
            throw PlaybackFailure.network(error, stage: "Яндекс Музыка", url: request.url!)
        }
        let status = (result.1 as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 { throw YandexError.unauthorized }
        guard status == 200 else { throw YandexError.response(status) }
        return result.0
    }

    static func result(_ data: Data) throws -> Any {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any], let result = object["result"] else { throw YandexError.malformed }
        return result
    }

    static func search(_ text: String) async throws -> MusicSearchResult {
        guard let query = MusicRequest.searchQuery(text) else { return MusicSearchResult(artists: [], tracks: []) }
        let data = try await self.data("search", query: query)
        guard let result = try Self.result(data) as? [String: Any] else { throw YandexError.malformed }
        let artists = result["artists"] as? [String: Any] ?? [:]
        let tracks = result["tracks"] as? [String: Any] ?? [:]
        return MusicSearchResult(artists: MusicArtist.searchResults(artists["results"] as? [[String: Any]] ?? [], query: text),
            tracks: (tracks["results"] as? [[String: Any]] ?? []).compactMap(YandexTrack.parse))
    }
}

extension YandexTrack {
    static func parse(_ value: [String: Any]) -> YandexTrack? {
        guard let id = CatalogParser.identifier(value["id"]) else { return nil }
        let artists = value["artists"] as? [[String: Any]] ?? []
        var title = value["title"] as? String ?? "Трек \(id)"
        if let version = value["version"] as? String, !version.isEmpty { title += " (\(version))" }
        return YandexTrack(id: id, title: title, artist: artists.compactMap { $0["name"] as? String }.joined(separator: ", "),
            cover: MediaAddress.https((value["coverUri"] as? String ?? "").replacingOccurrences(of: "%%", with: "400x400")),
            artistID: CatalogParser.identifier(artists.first?["id"]),
            albumID: CatalogParser.identifier((value["albums"] as? [[String: Any]])?.first?["id"]), durationMs: value["durationMs"] as? Double)
    }
}
