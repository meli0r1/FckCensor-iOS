import Foundation
import AVFoundation
import UIKit

@MainActor
enum ConnectionDiagnostics {
    static func run(preferences: AudioPreferences? = nil) async -> String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        var lines = ["F_ckCensor \(version) · iOS \(UIDevice.current.systemVersion)"]
        let quality = preferences?.effectiveStreaming ?? .high
        lines.append("Запрошенный режим аудио: \(quality.title)")
        var accountID: String?
        do {
            let data = try await MusicAPI.data("account/status")
            guard let result = try MusicAPI.result(data) as? [String: Any], result["account"] != nil else { throw YandexError.malformed }
            lines.append("Аккаунт: доступен")
            accountID = (result["account"] as? [String: Any]).flatMap { CatalogParser.identifier($0["uid"]) }
        } catch { lines.append("Аккаунт: \(safe(error))") }
        if let uid = accountID {
            do {
                let data = try await MusicAPI.data("users/\(uid)/likes/tracks")
                guard let result = try MusicAPI.result(data) as? [String: Any], let library = result["library"] as? [String: Any], let tracks = library["tracks"] as? [Any] else { throw YandexError.malformed }
                lines.append("Лайки Яндекса: \(tracks.count), чтение доступно")
            } catch { lines.append("Лайки: \(safe(error))") }
            do { let playlists = try await AccountAPI.playlists(uid: uid); lines.append("Плейлисты: \(playlists.count), чтение доступно") }
            catch { lines.append("Плейлисты: \(safe(error))") }
        }
        do {
            let result = try await MusicAPI.search("Валентин Стрыкало")
            lines.append("Поиск: доступен, \(result.artists.count) исполнителей, \(result.tracks.count) треков")
        } catch { lines.append("Поиск: \(safe(error))") }
        do {
            let stations = try await WaveAPI.stations()
            lines.append("Сценарии: \(stations.count), занятия: \(stations.filter(\.isActivity).count)")
        } catch { lines.append("Сценарии: \(safe(error))") }
        do {
            let batch = try await WaveAPI.tracks(station: WaveStation.personal.id)
            lines.append("Моя волна: \(batch.tracks.count) треков")
            if let track = batch.tracks.first, let token = TokenStore.read() {
                let prepared = try await StreamResolver.prepare(track, token: token, protecting: nil, quality: quality)
                defer { prepared.source.cancel() }
                let playable = try await prepared.source.asset.load(.isPlayable)
                switch prepared.source {
                case .stream: lines.append("Частичная загрузка: доступна")
                case .file: lines.append("Использована резервная полная загрузка")
                }
                lines.append(playable ? "Аудио: распознано плеером" : "Аудио: не распознано плеером")
            }
        } catch { lines.append("Волна/аудио: \(safe(error))") }
        return lines.joined(separator: "\n")
    }
    private static func safe(_ error: Error) -> String {
        if let known = error as? PlaybackFailure { return known.detail }
        if let known = error as? YandexError { return known.localizedDescription }
        let ns = error as NSError
        return "\(ns.domain), код \(ns.code)"
    }
}
