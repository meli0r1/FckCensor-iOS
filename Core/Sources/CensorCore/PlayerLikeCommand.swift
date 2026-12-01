import Foundation

/// A fixed target admitted by the remote command callback before it crosses
/// to the main actor. Moving to another track must not redirect this request.
struct PlayerLikeRequest: Sendable {
    let id: UUID
    let generation: UUID
    let track: YandexTrack
    let accountID: String
    let desiredLiked: Bool
}

enum PlayerLikeClaim {
    case noContent, unavailable, alreadySet
    case request(PlayerLikeRequest)
}

struct PlayerLikeCommandState {
    private(set) var track: YandexTrack?
    private(set) var accountID: String?
    private(set) var liked = false
    private(set) var enabled = false
    private var generation = UUID()
    private var pending: UUID?

    var isEnabled: Bool {
        enabled && track != nil && accountID != nil && pending == nil
    }

    mutating func update(track: YandexTrack?, accountID: String?, liked: Bool, enabled: Bool) {
        let accountID = accountID.flatMap { $0.isEmpty ? nil : $0 }
        if self.accountID != accountID {
            generation = UUID()
            pending = nil
        }
        self.track = track
        self.accountID = accountID
        self.liked = track == nil ? false : liked
        self.enabled = enabled
    }

    mutating func claim(desiredLiked: Bool) -> PlayerLikeClaim {
        guard let track = track, let accountID = accountID else { return .noContent }
        guard enabled, pending == nil else { return .unavailable }
        guard liked != desiredLiked else { return .alreadySet }
        let id = UUID()
        pending = id
        return .request(PlayerLikeRequest(id: id, generation: generation,
            track: track, accountID: accountID, desiredLiked: desiredLiked))
    }

    mutating func claimFeedback(isNegative: Bool) -> PlayerLikeClaim {
        // The native favorite star is a toggle. Some system surfaces send a
        // positive event for both taps, so derive the frozen target state here.
        // An explicitly negative event always means remove, never add.
        claim(desiredLiked: isNegative ? false : !liked)
    }

    func canPerform(_ request: PlayerLikeRequest) -> Bool {
        enabled && pending == request.id && generation == request.generation && accountID == request.accountID
    }

    mutating func complete(_ request: PlayerLikeRequest) {
        // Completion changes availability only. The library remains the sole
        // authority for liked state, including a failed network operation.
        if generation == request.generation && pending == request.id { pending = nil }
    }
}

// MPRemoteCommand may invoke its callback outside the main actor. This box
// protects a small value snapshot and is never accessed on the audio thread.
private final class PlayerLikeCommandBox: @unchecked Sendable {
    private let lock = NSLock()
    private var state = PlayerLikeCommandState()

    func update(track: YandexTrack?, accountID: String?, liked: Bool, enabled: Bool) {
        lock.lock(); defer { lock.unlock() }
        state.update(track: track, accountID: accountID, liked: liked, enabled: enabled)
    }
    func claimFeedback(isNegative: Bool) -> PlayerLikeClaim {
        lock.lock(); defer { lock.unlock() }
        return state.claimFeedback(isNegative: isNegative)
    }
    func canPerform(_ request: PlayerLikeRequest) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return state.canPerform(request)
    }
    func complete(_ request: PlayerLikeRequest) {
        lock.lock(); defer { lock.unlock() }
        state.complete(request)
    }
    func presentation() -> (enabled: Bool, liked: Bool) {
        lock.lock(); defer { lock.unlock() }
        return (state.isEnabled, state.liked)
    }
}

#if canImport(MediaPlayer)
import MediaPlayer

@MainActor
final class PlayerLikeCommand {
    private let command: MPFeedbackCommand
    private let box = PlayerLikeCommandBox()
    private let handler: @MainActor (YandexTrack, String, Bool) async -> Void
    private var registration: Any?

    init(command: MPFeedbackCommand? = nil,
        handler: @escaping @MainActor (YandexTrack, String, Bool) async -> Void) {
        self.command = command ?? MPRemoteCommandCenter.shared().likeCommand
        self.handler = handler
        let box = self.box
        registration = self.command.addTarget { [weak self] event in
            guard let feedback = event as? MPFeedbackCommandEvent else { return .commandFailed }
            // Do not retain the framework event across a concurrency boundary.
            let isNegative = feedback.isNegative
            switch box.claimFeedback(isNegative: isNegative) {
            case .noContent: return .noSuchContent
            case .unavailable: return .commandFailed
            case .alreadySet: return .success
            case .request(let request):
                Task { @MainActor [weak self] in
                    guard let self = self else { box.complete(request); return }
                    guard box.canPerform(request) else { box.complete(request); self.refresh(); return }
                    self.refresh()
                    await self.handler(request.track, request.accountID, request.desiredLiked)
                    box.complete(request)
                    self.refresh()
                }
                return .success
            }
        }
        refresh()
    }

    deinit {
        if let registration = registration { command.removeTarget(registration) }
    }

    func update(track: YandexTrack?, accountID: String?, liked: Bool, enabled: Bool) {
        box.update(track: track, accountID: accountID, liked: liked, enabled: enabled)
        refresh()
    }

    private func refresh() {
        let state = box.presentation()
        command.isActive = state.liked
        command.localizedTitle = state.liked ? "Убрать из «Мне нравится»" : "Мне нравится"
        command.localizedShortTitle = state.liked ? "Убрать лайк" : "Нравится"
        command.isEnabled = state.enabled
    }
}
#endif
