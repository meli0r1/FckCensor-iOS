#if canImport(AVFoundation)
import AVFoundation

// AVPlayer raises an Objective-C exception if preroll starts before readyToPlay.
// Observe both objects: a playable asset alone does not mean its player is ready.
@MainActor
final class PlayerPreroll {
    private weak var player: AVPlayer?
    private weak var item: AVPlayerItem?
    private var observations: [NSKeyValueObservation] = []
    private var completion: ((Bool) -> Void)?
    private var cancelled = false
    private var finished = false
    private(set) var hasStarted = false

    init(player: AVPlayer, completion: @escaping (Bool) -> Void) {
        self.player = player
        item = player.currentItem
        self.completion = completion
        observations.append(player.observe(\.status, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.checkReadiness() }
        })
        observations.append(player.observe(\.rate, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.checkReadiness() }
        })
        if let item = item {
            observations.append(item.observe(\.status, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.checkReadiness() }
            })
        }
    }

    private func checkReadiness() {
        guard !cancelled, !finished, let player = player, let item = item else { return }
        guard player.currentItem === item else { finish(false); return }
        if player.status == .failed || item.status == .failed { finish(false); return }
        guard !hasStarted, player.status == .readyToPlay, item.status == .readyToPlay, player.rate == 0 else { return }
        hasStarted = true
        player.preroll(atRate: 1) { [weak self] ready in
            Task { @MainActor [weak self] in self?.finish(ready) }
        }
    }

    private func finish(_ ready: Bool) {
        guard !cancelled, !finished else { return }
        finished = true
        invalidateObservers()
        let callback = completion
        completion = nil
        callback?(ready)
    }

    func cancel() {
        guard !cancelled else { return }
        cancelled = true
        invalidateObservers()
        completion = nil
        if hasStarted && !finished { player?.cancelPendingPrerolls() }
    }

    private func invalidateObservers() {
        observations.forEach { $0.invalidate() }
        observations.removeAll()
    }
}
#endif
