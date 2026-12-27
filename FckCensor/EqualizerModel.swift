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
    private var tracksDirty = false
    private var writeTask: Task<Void, Never>?
    private struct TrackSave: Sendable {
        let id = UUID()
        let profiles: [String: EQTrackProfile]
        var retryNeeded = false
    }
    private var pendingWrites: [URL: TrackSave] = [:]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: "equalizer-global-v1"), let saved = try? JSONDecoder().decode(GlobalStorage.self, from: data) {
            settings.globalEnabled = saved.enabled; settings.globalGains = saved.gains
            settings = settings.normalized()
        }
    }
    func bind(accountDirectory: URL?) {
        guard !hasBound || boundDirectory != accountDirectory else { return }
        flush()
        boundDirectory = accountDirectory; hasBound = true
        let guest = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("FckCensor", isDirectory: true)
        trackFile = (accountDirectory ?? guest).appendingPathComponent(accountDirectory == nil ? "equalizer-guest-tracks.json" : "equalizer-tracks.json")
        var next = settings; next.tracks = [:]
        tracksDirty = false
        if let file = trackFile, let pending = pendingWrites[file] {
            // A quick account switch may return before its queued write finishes.
            next.tracks = pending.profiles; tracksDirty = pending.retryNeeded
        } else if let file = trackFile, let data = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode([String: EQTrackProfile].self, from: data) { next.tracks = saved }
        settings = next.normalized()
    }
    func configuration(for trackID: String) -> EQProcessingConfiguration { settings.configuration(for: trackID) }
    func flush() { saveTask?.cancel(); saveTask = nil; enqueueTrackSave() }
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
            tracksDirty = true
            saveTask?.cancel()
            saveTask = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: 200_000_000) } catch { return }
                guard !Task.isCancelled, let self = self else { return }
                self.saveTask = nil; self.enqueueTrackSave()
            }
        }
    }
    private func enqueueTrackSave() {
        guard tracksDirty, let file = trackFile else { return }
        let snapshot = TrackSave(profiles: settings.tracks)
        tracksDirty = false; pendingWrites[file] = snapshot
        let previous = writeTask
        // Never cancel an enqueued write. Immutable paths/snapshots and this
        // dependency keep writes ordered even across account changes and flushes.
        writeTask = Task.detached(priority: .utility) { [weak self] in
            await previous?.value
            let succeeded = Self.write(snapshot.profiles, to: file)
            await self?.finishedTrackSave(snapshot.id, file: file, succeeded: succeeded)
        }
    }
    private func finishedTrackSave(_ id: UUID, file: URL, succeeded: Bool) {
        guard pendingWrites[file]?.id == id else { return }
        if succeeded { pendingWrites.removeValue(forKey: file) }
        else {
            pendingWrites[file]?.retryNeeded = true
            if trackFile == file { tracksDirty = true }
        }
    }
    nonisolated private static func write(_ profiles: [String: EQTrackProfile], to file: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(profiles).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return true
        } catch { return false /* A settings write failure never stops audio. */ }
    }
}
