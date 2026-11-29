import Foundation
import CryptoKit

// Authenticated requests stay on api.music.yandex.net. Media requests contain no account token.
enum StreamResolver {
    static func downloadCandidates(_ track: YandexTrack, token: String, quality: ResolvedAudioQuality, allowsCellular: Bool) async throws -> (metadata: CensorTrack, urls: [URL]) {
        guard !track.id.isEmpty, track.id.utf8.allSatisfy({ (48...57).contains($0) }) else { throw YandexError.malformed }
        let config = URLSessionConfiguration.ephemeral; config.allowsCellularAccess = allowsCellular
        let session = URLSession(configuration: config); defer { session.invalidateAndCancel() }
        var urls: [URL] = []; var failure: Error = YandexError.malformed
        do { urls = try await modernURLs(track.id, token: token, session: session, quality: quality) }
        catch { try Task.checkCancellation(); failure = error }
        do {
            let url = URL(string: "https://api.music.yandex.net/tracks/\(track.id)/download-info")!
            let data = try await apiData(url, token: token, session: session)
            if let root = try JSONSerialization.jsonObject(with: data) as? [String: Any], let values = root["result"] as? [[String: Any]] {
                for variant in quality.orderedLegacyVariants(values).prefix(2) {
                    do { let url = try await legacyURL(variant, session: session); if !urls.contains(url) { urls.append(url) } }
                    catch { try Task.checkCancellation(); failure = error }
                }
            }
        } catch { try Task.checkCancellation(); failure = error }
        guard !urls.isEmpty else { throw failure }
        // Signed media links live only in the protected transfer ledger, never in the offline index.
        return (mediaTrack(track, url: track.webURL), Array(urls.prefix(5)))
    }
    static func prepare(_ track: YandexTrack, token: String, protecting currentFile: URL?, preferStreaming: Bool = true, allowsCellular: Bool = true, quality: ResolvedAudioQuality = .high) async throws -> (track: CensorTrack, source: AudioSource) {
        guard !track.id.isEmpty, track.id.allSatisfy({ $0.isNumber }) else { throw YandexError.malformed }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        var failures: [String] = []

        // Try the current API's alternate CDN hosts before using the legacy route.
        do {
            let urls = try await modernURLs(track.id, token: token, session: session, quality: quality)
            for url in urls.prefix(3) {
                do {
                    let source: AudioSource
                    if preferStreaming { source = try await AudioSource.prepare(url, protecting: currentFile) }
                    else { source = .file(try await AudioFiles.shared.prepare(url, protecting: currentFile, allowsCellular: allowsCellular)) }
                    return (mediaTrack(track, url: url), source)
                } catch {
                    try Task.checkCancellation()
                    failures.append(error.localizedDescription)
                }
            }
        } catch {
            try Task.checkCancellation()
            // A 401 from get-file-info can also mean its request signature changed.
            // Let the legacy authenticated endpoint distinguish that from an expired token.
            failures.append(error.localizedDescription)
        }

        do {
            let url = URL(string: "https://api.music.yandex.net/tracks/\(track.id)/download-info")!
            let data = try await apiData(url, token: token, session: session)
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let variants = root["result"] as? [[String: Any]] else { throw YandexError.malformed }
            let full = quality.orderedLegacyVariants(variants)
            guard !full.isEmpty else {
                throw PlaybackFailure(detail: "Яндекс не предоставил полную версию трека. Проверьте подписку и доступность трека в аккаунте.")
            }
            for variant in full.prefix(3) {
                do {
                    let audio = try await legacyURL(variant, session: session)
                    let source: AudioSource
                    if preferStreaming { source = try await AudioSource.prepare(audio, protecting: currentFile) }
                    else { source = .file(try await AudioFiles.shared.prepare(audio, protecting: currentFile, allowsCellular: allowsCellular)) }
                    return (mediaTrack(track, url: audio), source)
                } catch {
                    try Task.checkCancellation()
                    failures.append(error.localizedDescription)
                }
            }
        } catch {
            try Task.checkCancellation()
            if let apiError = error as? YandexError, case .unauthorized = apiError { throw apiError }
            failures.append(error.localizedDescription)
        }
        let first = failures.first ?? "Не удалось получить аудиофайл."
        let last = failures.last ?? first
        throw PlaybackFailure(detail: first == last ? first : first + "\n\n" + last)
    }

    private static func mediaTrack(_ original: YandexTrack, url: URL) -> CensorTrack {
        CensorTrack(id: original.id, title: original.title, artist: original.artist, cover: original.cover, audio: url, durationMs: original.durationMs,
            artistID: original.artistID, albumID: original.albumID)
    }

    private static func modernURLs(_ id: String, token: String, session: URLSession, quality: ResolvedAudioQuality) async throws -> [URL] {
        // Protocol reference: MarshalX/yandex-music-api, utils/sign_request.py and _client/tracks.py.
        let timestamp = String(Int(Date().timeIntervalSince1970))
        let url = MusicFileRequest.url(trackID: id, timestamp: timestamp, quality: quality)
        let data = try await apiData(url, token: token, session: session, client: "YandexMusicDesktopAppWindows/5.95.0")
        return try MediaAddress.fileInfoURLs(data)
    }

    private static func apiData(_ url: URL, token: String, session: URLSession, client: String? = nil) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 25
        request.setValue("OAuth " + token, forHTTPHeaderField: "Authorization")
        if let client = client { request.setValue(client, forHTTPHeaderField: "X-Yandex-Music-Client") }
        let result: (Data, URLResponse)
        do { result = try await session.data(for: request) }
        catch {
            try Task.checkCancellation()
            throw PlaybackFailure.network(error, stage: "Получение ссылки Яндекса", url: url)
        }
        let (data, response) = result
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 { throw YandexError.unauthorized }
        guard status == 200 else { throw PlaybackFailure(detail: "Получение ссылки · \(url.host ?? "")\nHTTP \(status). Проверьте подписку и доступность трека.") }
        return data
    }

    private static func legacyURL(_ variant: [String: Any], session: URLSession) async throws -> URL {
        guard let address = variant["downloadInfoUrl"] as? String, let infoURL = MediaAddress.https(address) else { throw YandexError.malformed }
        if variant["direct"] as? Bool == true { return infoURL }
        let result: (Data, URLResponse)
        do { result = try await session.data(for: URLRequest(url: infoURL, timeoutInterval: 25)) }
        catch {
            try Task.checkCancellation()
            throw PlaybackFailure.network(error, stage: "Описание аудиофайла Яндекса", url: infoURL)
        }
        let (data, response) = result
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw PlaybackFailure(detail: "Описание аудиофайла · \(infoURL.host ?? "")\nHTTP \((response as? HTTPURLResponse)?.statusCode ?? 0).")
        }
        let document = try DownloadDocument.parse(data)
        let message = "XGRlBW9FXlekgbPrRHuSiA" + String(document.path.dropFirst()) + document.salt
        let sign = Insecure.MD5.hash(data: Data(message.utf8)).map { String(format: "%02x", $0) }.joined()
        guard let url = MediaAddress.https("https://\(document.host)/get-mp3/\(sign)/\(document.timestamp)\(document.path)") else { throw YandexError.malformed }
        return url
    }
}
