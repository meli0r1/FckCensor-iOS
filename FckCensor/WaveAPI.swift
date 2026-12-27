import Foundation
import Combine
import SwiftUI

struct WaveBatch: Sendable {
    let tracks: [YandexTrack]
    let id: String
}

@MainActor
enum WaveAPI {
    static func stations() async throws -> [WaveStation] {
        let data = try await MusicAPI.data("rotor/stations/list", query: [URLQueryItem(name: "language", value: "ru")])
        guard let values = try MusicAPI.result(data) as? [[String: Any]] else { throw YandexError.malformed }
        var seen = Set<String>()
        return values.compactMap { value in
            guard let station = value["station"] as? [String: Any], let id = station["id"] as? [String: Any],
                  let type = id["type"] as? String, let tag = CatalogParser.identifier(id["tag"]),
                  let name = station["name"] as? String else { return nil }
            let key = type + ":" + tag
            guard seen.insert(key).inserted else { return nil }
            let settings = value["settings2"] as? [String: Any] ?? [:]
            return WaveStation(id: key, title: value["customName"] as? String ?? name,
                category: "\(type) \(station["idForFrom"] as? String ?? "") \(tag)",
                mood: settings["moodEnergy"] as? String, diversity: settings["diversity"] as? String, language: settings["language"] as? String)
        }
    }

    static func tracks(station: String, after: String? = nil) async throws -> WaveBatch {
        var query = [URLQueryItem(name: "settings2", value: "True")]
        if let after = after { query.append(URLQueryItem(name: "queue", value: after)) }
        let data = try await MusicAPI.data("rotor/station/\(station)/tracks", query: query)
        guard let result = try MusicAPI.result(data) as? [String: Any],
              let sequence = result["sequence"] as? [[String: Any]], let batch = result["batchId"] as? String else { throw YandexError.malformed }
        var seen = Set<String>()
        let tracks = sequence.compactMap { ($0["track"] as? [String: Any]).flatMap(YandexTrack.parse) }.filter { seen.insert($0.id).inserted }
        guard !tracks.isEmpty else { throw PlaybackFailure(detail: "Волна пока не вернула треки. Попробуйте другой сценарий или повторите позже.") }
        return WaveBatch(tracks: tracks, id: batch)
    }

    static func personalSettings() async throws -> (mood: String, diversity: String, language: String) {
        let data = try await MusicAPI.data("rotor/station/user:onyourwave/info")
        guard let rows = try MusicAPI.result(data) as? [[String: Any]],
              let settings = rows.first?["settings2"] as? [String: Any] else { throw YandexError.malformed }
        return (settings["moodEnergy"] as? String ?? "all", settings["diversity"] as? String ?? "default", settings["language"] as? String ?? "any")
    }

    static func settings(station: String, mood: String, diversity: String, language: String) async throws {
        let data = try await MusicAPI.data("rotor/station/\(station)/settings3", body: ["moodEnergy": mood, "diversity": diversity, "language": language, "type": "rotor"])
        guard try MusicAPI.result(data) as? String == "ok" else { throw YandexError.malformed }
    }

    static func feedback(station: String, batch: String?, type: String, track: String? = nil, played: Double = 0) async throws {
        var body: [String: Any] = ["type": type, "timestamp": ISO8601DateFormatter().string(from: Date()), "from": "mobile-radio-fckcensor"]
        if let track = track { body["trackId"] = track }
        if played > 0 { body["totalPlayedSeconds"] = played }
        let query = batch.map { [URLQueryItem(name: "batch-id", value: $0)] } ?? []
        let data = try await MusicAPI.data("rotor/station/\(station)/feedback", query: query, body: body)
        guard try MusicAPI.result(data) as? String == "ok" else { throw YandexError.malformed }
    }
}

@MainActor
final class WaveModel: ObservableObject {
    @Published var stations: [WaveStation] = []
    @Published var selected = WaveStation.personal
    @Published var mood = "all"
    @Published var diversity = "default"
    @Published var language = "any"
    @Published var starting = false
    @Published var loadingStations = false
    @Published var notice: String?
    private var settingsChanged = false

    func loadStations() async {
        guard !loadingStations else { return }
        loadingStations = true
        defer { loadingStations = false }
        do {
            stations = try await WaveAPI.stations()
            if !settingsChanged, let personal = stations.first(where: { $0.id == WaveStation.personal.id }) {
                mood = personal.mood ?? "all"; diversity = personal.diversity ?? "default"; language = personal.language ?? "any"
            } else if !settingsChanged, let settings = try? await WaveAPI.personalSettings() {
                mood = settings.mood; diversity = settings.diversity; language = settings.language
            }
            notice = nil
        } catch {
            if !Task.isCancelled, !RefreshCancellation.isCancelled(error) {
                notice = "Не удалось загрузить сценарии: \(error.localizedDescription)"
            }
        }
    }
    func changedSettings() { settingsChanged = true }

    func start(player: AudioPlayer, library: LibraryModel, station: WaveStation? = nil, applySettings: Bool = false) async {
        guard !starting else { return }
        guard library.connected else { library.message = "Подключи аккаунт в настройках, чтобы включить Мою волну."; return }
        starting = true
        defer { starting = false }
        let station = station ?? selected
        do {
            if try await player.startWave(station, library: library, settings: applySettings ? (mood, diversity, language) : nil) {
                selected = station; settingsChanged = false
            }
        } catch { library.message = "Не удалось включить волну: \(error.localizedDescription)" }
    }
}

@MainActor
struct SeedWaveButton: View {
    let kind: WaveStation.SeedKind
    let id: String
    let name: String
    @EnvironmentObject var player: AudioPlayer
    @EnvironmentObject var library: LibraryModel
    @State private var error: String?
    var body: some View {
        Button {
            Task {
                do { let station = try WaveStation.seeded(kind, id: id, title: name); _ = try await player.startWave(station, library: library) }
                catch { self.error = error.localizedDescription }
            }
        } label: { Label(kind == .track ? "Волна по треку" : "Волна исполнителя", systemImage: "waveform") }
            .disabled(player.startingWave || !library.connected)
            .alert("Не удалось включить волну", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("Понятно", role: .cancel) { error = nil }
            } message: { Text(error ?? "") }
    }
}
