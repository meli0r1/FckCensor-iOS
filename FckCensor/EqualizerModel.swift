import Foundation
import Combine

@MainActor
final class EqualizerModel: ObservableObject {
    @Published private(set) var settings = EqualizerSettings()
    private struct GlobalStorage: Codable { var enabled: Bool; var gains: [Double] }
    private let defaults: UserDefaults
    private var trackFile: URL?
    private var boundDirectory: URL?
    private var hasBound = false
    private var saveTask: Task<Void, Never>?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: "equalizer-global-v1"), let saved = try? JSONDecoder().decode(GlobalStorage.self, from: data) {
            settings.globalEnabled = saved.enabled; settings.globalGains = saved.gains
            settings = settings.normalized()
        }
    }
    func bind(accountDirectory: URL?) {
        guard !hasBound || boundDirectory != accountDirectory else { return }
        saveTask?.cancel(); saveTracksNow()
        boundDirectory = accountDirectory; hasBound = true
        let guest = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("FckCensor", isDirectory: true)
        trackFile = (accountDirectory ?? guest).appendingPathComponent(accountDirectory == nil ? "equalizer-guest-tracks.json" : "equalizer-tracks.json")
        var next = settings; next.tracks = [:]
        if let file = trackFile, let data = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode([String: EQTrackProfile].self, from: data) { next.tracks = saved }
        settings = next.normalized()
    }
    func configuration(for trackID: String) -> EQProcessingConfiguration { settings.configuration(for: trackID) }
    func flush() { saveTask?.cancel(); saveTracksNow() }
    func profile(for trackID: String) -> EQTrackProfile { settings.tracks[trackID] ?? EQTrackProfile() }
    func setGlobalEnabled(_ enabled: Bool) { var next = settings; next.globalEnabled = enabled; commit(next, global: true) }
    func setGlobalGain(_ gain: Double, at index: Int) {
        guard EqualizerSettings.frequencies.indices.contains(index) else { return }
        var next = settings; next.globalGains[index] = EQLimits.clamp(gain, -12...12, fallback: 0); commit(next, global: true)
    }
    func setPreset(_ preset: EQPreset) { var next = settings; next.globalEnabled = true; next.globalGains = preset.gains; commit(next, global: true) }
    func resetGlobal() { var next = settings; next.globalGains = [Double](repeating: 0, count: EqualizerSettings.frequencies.count); commit(next, global: true) }
    func setTrackEnabled(_ enabled: Bool, trackID: String) { var profile = profile(for: trackID); profile.enabled = enabled; setProfile(profile, trackID: trackID) }
    @discardableResult
    func addBand(trackID: String, frequency: Double = 1000, gain: Double = 0) -> UUID? {
        var profile = profile(for: trackID)
        guard profile.bands.count < 8 else { return nil }
        let band = EQBand(frequency: frequency, gain: gain).normalized()
        profile.enabled = true; profile.bands.append(band); setProfile(profile, trackID: trackID)
        return band.id
    }
    func updateBand(_ id: UUID, trackID: String, update: (inout EQBand) -> Void) {
        var profile = profile(for: trackID)
        guard let index = profile.bands.firstIndex(where: { $0.id == id }) else { return }
        update(&profile.bands[index]); profile.bands[index] = profile.bands[index].normalized()
        setProfile(profile, trackID: trackID)
    }
    func removeBand(_ id: UUID, trackID: String) { var profile = profile(for: trackID); profile.bands.removeAll { $0.id == id }; setProfile(profile, trackID: trackID) }
    func resetTrack(_ trackID: String) { var next = settings; next.tracks.removeValue(forKey: trackID); commit(next, global: false) }
    private func setProfile(_ profile: EQTrackProfile, trackID: String) {
        guard !trackID.isEmpty, trackID.count <= 200 else { return }
        var next = settings; next.tracks[trackID] = profile.normalized(); commit(next, global: false)
    }
    private func commit(_ next: EqualizerSettings, global: Bool) {
        guard settings != next else { return }; settings = next
        if global {
            if let data = try? JSONEncoder().encode(GlobalStorage(enabled: next.globalEnabled, gains: next.globalGains)) { defaults.set(data, forKey: "equalizer-global-v1") }
        } else {
            saveTask?.cancel()
            let file = trackFile, profiles = next.tracks
            saveTask = Task {
                do { try await Task.sleep(nanoseconds: 200_000_000) } catch { return }
                guard !Task.isCancelled, let file = file else { return }; Self.write(profiles, to: file)
            }
        }
    }
    private func saveTracksNow() { if let file = trackFile { Self.write(settings.tracks, to: file) } }
    private static func write(_ profiles: [String: EQTrackProfile], to file: URL) {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(profiles).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch { /* A settings write failure never stops audio. */ }
    }
}
