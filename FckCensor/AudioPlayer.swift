import AVFoundation
import MediaPlayer
import Combine
import UIKit

@MainActor
final class AudioPlayer: ObservableObject {
    @Published var current: CensorTrack?
    @Published var playing = false
    @Published var position = 0.0
    @Published var duration = 0.0
    @Published var message: String?
    @Published var loading = false
    @Published var isReplacement = false
    @Published var waveTitle: String?
    @Published var waveNotice: String?
    @Published private(set) var equalizerNotice: String?
    @Published private(set) var startingWave = false
    @Published var autoContinue = UserDefaults.standard.object(forKey: "autoContinue") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(autoContinue, forKey: "autoContinue")
            if !autoContinue { cancelContinuation() }
            else if playing { planNext() }
        }
    }
    @Published private(set) var transitionDirection = 1
    var currentQueueID: UUID? { currentEntry?.id }
    var pendingQueueID: UUID? { loading ? selectedID : nil }
    var swipeNext: QueueItem? { loading ? nil : plannedNext ?? chooseNext(manual: true) }
    var swipePrevious: QueueItem? { loading ? nil : order.previous(before: currentQueueID) }
    @Published var shuffle = false { didSet { if !restoring, shuffle != oldValue { order.shuffleUpcoming(shuffle); planNext(); saveSession() } } }
    @Published var repeatMode = 0 { didSet { if !restoring, repeatMode != oldValue { cancelContinuation(); planNext(); saveSession() } } }
    @Published var crossfadeSeconds: Double = {
        guard UserDefaults.standard.object(forKey: "crossfadeSeconds") != nil else { return 3 }
        return min(8, max(0, UserDefaults.standard.double(forKey: "crossfadeSeconds")))
    }() { didSet { UserDefaults.standard.set(min(8, max(0, crossfadeSeconds)), forKey: "crossfadeSeconds") } }

    private typealias Entry = QueueItem
    @Published private(set) var order = PlaybackOrder()
    @Published private(set) var history: [PlaybackHistoryItem] = []
    @Published private(set) var sleepDeadline: Date?
    @Published private(set) var sleepAtEnd = false
    var currentOriginal: YandexTrack? { currentEntry?.track }
    private struct Prepared {
        let entry: Entry
        let track: CensorTrack
        let source: AudioSource
        let item: AVPlayerItem
        let replaced: Bool
        var requestedQuality: ResolvedAudioQuality? = nil
        var equalizer: PlayerEqualizer? = nil
    }
    private var player = AVPlayer()
    private var currentSource: AudioSource?
    private var currentEntry: Entry?
    private var selectedID: UUID?
    private weak var library: LibraryModel?
    private var libraryReactionSubscription: AnyCancellable?
    private var remoteLikeCommand: PlayerLikeCommand?
    private weak var offline: OfflineModel?
    private weak var preferences: AudioPreferences?
    private weak var equalizerModel: EqualizerModel?
    private var equalizerSubscription: AnyCancellable?
    private var currentEqualizer: PlayerEqualizer?
    private var outgoingEqualizer: PlayerEqualizer?
    private var outgoingEqualizerTrackID: String?
    private var currentEqualizerEnabled = false
    private var interruption = PlaybackInterruption()
    private var playingQuality: ResolvedAudioQuality?
    private var needsQualityReload = false
    private var waveRequestID = UUID()
    private var continuationID = UUID()
    private var continuationTask: Task<Void, Never>?
    private var continuationBatch: (station: WaveStation, batch: WaveBatch)?
    private var continuationStarting = false
    private var boundAccount: String?
    private var sessionDirectory: URL?
    private var restoredPosition: Double?
    private var restoring = false
    private var pendingLoad: (item: Entry, time: Double)?
    private var activationID = UUID()
    private var lastSaved = Date.distantPast
    private var persistenceTask: Task<Void, Never>?
    private var sleepTask: Task<Void, Never>?
    private var loadingTask: Task<Void, Never>?
    private var observation: NSKeyValueObservation?
    private var clock: (player: AVPlayer, token: Any)?
    private var notifications: [NSObjectProtocol] = []
    private var fallbackUsed = false

    private var plannedNext: Entry?
    private var nextPrepared: Prepared?
    private var nextPlayer: AVPlayer?
    private var nextPrerolled = false
    private var nextPreroll: PlayerPreroll?
    private var prefetchTask: Task<Void, Never>?
    private var planID = UUID()
    private var fadeTask: Task<Void, Never>?
    private var outgoingPlayer: AVPlayer?
    private var outgoingSource: AudioSource?

    // Sampled only by the visible wave artwork, without publishing 30 updates
    // per second through the entire player. Silent prerolls never contribute.
    var audioReactiveLevels: PlaybackAudioLevels {
        guard playing, !loading else { return .silence }
        let incoming = player.timeControlStatus == .playing ? currentEqualizer?.audioLevels ?? .silence : .silence
        let outgoing = outgoingPlayer?.timeControlStatus == .playing ? outgoingEqualizer?.audioLevels ?? .silence : .silence
        let incomingGain = Double(player.volume)
        let outgoingGain = Double(outgoingPlayer?.volume ?? 0)
        return PlaybackAudioLevels(
            energy: min(1, incoming.energy * incomingGain + outgoing.energy * outgoingGain),
            bass: min(1, incoming.bass * incomingGain + outgoing.bass * outgoingGain),
            beat: max(incoming.beat * incomingGain, outgoing.beat * outgoingGain),
            sequence: (incoming.sequence &* 16_777_619) ^ outgoing.sequence)
    }

    private var artwork: MPMediaItemArtwork?
    private var playbackEvents: [String] = []
    private var timeControlObservation: NSKeyValueObservation?
    private var artworkTask: Task<Void, Never>?
    private var artworkID = UUID()
    private var radioStation: WaveStation?
    private var radioBatches: [String: String] = [:]
    private var radioID = UUID()
    private var radioLoadTask: Task<Void, Never>?
    private var feedbackTask: Task<Void, Never>?
    private var radioPreviousID: String?
    private var radioRefillID: String?
    private var listenedSeconds = 0.0
    private var lastMediaTime = 0.0
    private var reportedStarted = false
    private var reportedEnd = false

    init() {
        notifications.append(NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main) { [weak self] note in
            guard let item = note.object as? AVPlayerItem else { return }
            Task { @MainActor [weak self] in
                guard let self = self, item === self.player.currentItem else { return }
                self.reportRadioEnd("trackFinished")
                if self.sleepAtEnd { self.cancelSleepTimer(); self.pause(); return }
                if self.repeatMode == 2 { self.seek(0); self.resume(userInitiated: false) } else { self.next(automatic: true) }
            }
        })
        notifications.append(NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let options = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let reason = note.userInfo?[AVAudioSessionInterruptionReasonKey] as? UInt
            let suspended = note.userInfo?[AVAudioSessionInterruptionWasSuspendedKey] as? Bool ?? false
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.recordPlaybackEvent("interruption type=\(type.map(String.init) ?? "?") options=\(options) reason=\(reason.map(String.init) ?? "?") suspended=\(suspended)")
                if type == AVAudioSession.InterruptionType.began.rawValue {
                    self.interruption.begin(entry: self.selectedID, intendedToPlay: self.playing || self.loading)
                    self.pause(preserveInterruptionResume: true)
                } else if type == AVAudioSession.InterruptionType.ended.rawValue {
                    if self.interruption.end(shouldResume: AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume), selectedEntry: self.selectedID) { self.resume(userInitiated: false) }
                }
            }
        })
        notifications.append(NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.recordPlaybackEvent("route change reason=\(reason.map(String.init) ?? "?")")
                if reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue { self.pause() }
            }
        })
        notifications.append(NotificationCenter.default.addObserver(forName: .AVPlayerItemPlaybackStalled, object: nil, queue: .main) { [weak self] note in
            guard let item = note.object as? AVPlayerItem else { return }
            Task { @MainActor [weak self] in
                guard let self = self, item === self.player.currentItem else { return }
                self.recordPlaybackEvent("playback stalled")
            }
        })
        let commands = MPRemoteCommandCenter.shared()
        commands.playCommand.addTarget { [weak self] _ in Task { @MainActor [weak self] in self?.resume() }; return .success }
        commands.pauseCommand.addTarget { [weak self] _ in Task { @MainActor [weak self] in self?.pause() }; return .success }
        commands.togglePlayPauseCommand.addTarget { [weak self] _ in Task { @MainActor [weak self] in self?.toggle() }; return .success }
        commands.nextTrackCommand.addTarget { [weak self] _ in Task { @MainActor [weak self] in self?.next() }; return .success }
        commands.previousTrackCommand.addTarget { [weak self] _ in Task { @MainActor [weak self] in self?.previous() }; return .success }
        commands.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let time = event.positionTime
            Task { @MainActor [weak self] in self?.seek(time) }
            return .success
        }
        remoteLikeCommand = PlayerLikeCommand { [weak self] track, accountID, desiredLiked in
            guard let self = self, let library = self.library, library.accountID == accountID else { return }
            _ = await library.setLiked(track, liked: desiredLiked)
            self.refreshRemoteLikeCommand()
        }
    }

    func play(_ track: CensorTrack, in tracks: [CensorTrack]) {
        cancelWaveRequest(); transitionDirection = 1
        leaveRadio()
        order.start(tracks.map { .replacement($0) }, at: track.id, shuffled: shuffle)
        if let entry = order.current { load(entry, userInitiated: true) }
    }
    func playLiked(_ track: YandexTrack, tracks: [YandexTrack], library: LibraryModel, at index: Int? = nil) {
        cancelWaveRequest(); transitionDirection = 1
        leaveRadio()
        self.library = library
        order.start(tracks.map { .yandex($0) }, at: track.id, shuffled: shuffle, selectedIndex: index)
        if let entry = order.current { load(entry, userInitiated: true) }
    }

    func playWave(_ batch: WaveBatch, station: WaveStation, library: LibraryModel, userInitiated: Bool = true) {
        stop(preserveSleepTimer: true)
        self.library = library
        radioStation = station; waveTitle = station.title; waveNotice = nil
        radioBatches = Dictionary(uniqueKeysWithValues: batch.tracks.map { ($0.id, batch.id) })
        let tracks = batch.tracks.filter { !library.disliked.contains($0.id) }
        order.start(tracks.map { .yandex($0) }, at: tracks.first?.id ?? "")
        shuffle = false; repeatMode = 0
        sendRadioFeedback(type: "radioStarted", track: nil, batch: batch.id)
        if let entry = order.current { load(entry, userInitiated: userInitiated) }
        else { message = "Волна пока не вернула подходящие треки. Попробуй включить её ещё раз." }
    }

    private func replacement(for entry: Entry) -> CensorTrack? {
        switch entry.entry {
        case .replacement(let track): return track
        case .yandex(let track): return library?.replacement(for: track)
        case .downloaded(let record): return record.replacement ? record.metadata : library?.replacement(for: record.track)
        }
    }
    private func version(for entry: Entry) -> TrackVersion {
        // A result explicitly selected from the replacement catalog keeps that source.
        entry.entry.resolvedVersion(preference: library?.version(for: entry.track.id) ?? .automatic)
    }
    private func prepare(_ entry: Entry) async throws -> Prepared {
        let track: CensorTrack
        let source: AudioSource
        let replaced: Bool
        let quality = preferences?.effectiveStreaming ?? .high
        var requestedQuality: ResolvedAudioQuality?
        let original = entry.track
        let version = self.version(for: entry)
        let replacement = replacement(for: entry)
        if case .downloaded(let record) = entry.entry {
            guard let saved = offline?.preparedRecord(record.id) else { throw PlaybackFailure(detail: "Загрузка удалена. Сохрани трек заново или включи его из коллекции.") }
            track = saved.track; source = saved.source; replaced = saved.replaced
        } else if let saved = offline?.prepared(original, version: version, replacement: replacement) {
            track = saved.track; source = saved.source; replaced = saved.replaced
        } else if version == .replacement && replacement == nil {
            throw PlaybackFailure(detail: "Для этого трека пока нет замены. Выбери оригинал или автоматический режим.")
        } else if version != .original, let replacement = replacement {
            track = replacement; replaced = true
            source = try await AudioSource.prepare(replacement.audio, protecting: currentSource?.localFile)
        } else {
            guard let token = TokenStore.read() else { throw YandexError.unauthorized }
            let result = try await StreamResolver.prepare(original, token: token, protecting: currentSource?.localFile, quality: quality)
            track = result.track; source = result.source; replaced = false
            requestedQuality = quality
        }
        var usable = source
        do {
            try Task.checkCancellation()
            if !(try await usable.asset.load(.isPlayable)) { throw PlaybackFailure(detail: "Неподдерживаемое аудио.") }
        } catch {
            source.cancel()
            try Task.checkCancellation()
            if case .stream = source {
                let file = try await AudioFiles.shared.prepare(track.audio, protecting: currentSource?.localFile)
                usable = .file(file)
                guard try await usable.asset.load(.isPlayable) else { throw PlaybackFailure(detail: "Загруженный аудиофайл не поддерживается iPhone.") }
            } else { throw error }
        }
        if Task.isCancelled { usable.cancel(); throw CancellationError() }
        return try await makePrepared(entry: entry, track: track, source: usable, replaced: replaced, quality: requestedQuality)
    }

    private func makePrepared(entry: Entry, track: CensorTrack, source: AudioSource, replaced: Bool, quality: ResolvedAudioQuality?) async throws -> Prepared {
        let item = AVPlayerItem(asset: source.asset); item.preferredForwardBufferDuration = 5
        let configuration = equalizerModel?.configuration(for: entry.track.id)
            ?? EQProcessingConfiguration(bands: [], preampDB: 0, enabled: false)
        let processor = try? await PlayerEqualizer.attach(to: item, configuration: configuration)
        if Task.isCancelled { source.cancel(); throw CancellationError() }
        return Prepared(entry: entry, track: track, source: source, item: item, replaced: replaced, requestedQuality: quality, equalizer: processor)
    }

    private func load(_ entry: Entry, resumeAt: Double = 0, userInitiated: Bool = false) {
        cancelContinuation()
        pendingLoad = (entry, resumeAt); activationID = UUID()
        loadingTask?.cancel()
        finishFade()
        player.pause()
        playing = false
        loading = true
        selectedID = entry.id
        refreshRemoteLikeCommand()
        if interruption.isInterrupted {
            guard userInitiated else { loading = false; return }
            interruption.requestPlay(entry: entry.id, userInitiated: userInitiated)
            guard recoverInterruptedSession() else { loading = false; return }
        }
        let pendingPrefetch = plannedNext?.id == entry.id ? prefetchTask : nil
        if plannedNext?.id != entry.id { clearNext() }
        loadingTask = Task { [weak self] in
            guard let self = self else { return }
            do {
                // Reuse even an in-flight prefetch rather than starting a second download on Next.
                if let pendingPrefetch = pendingPrefetch { await pendingPrefetch.value }
                try Task.checkCancellation()
                if let ready = self.nextPrepared, ready.entry.id == entry.id, self.prefetchIsCurrent(ready) {
                    let warmPlayer = self.takeNextPlayer()
                    self.activate(ready, warmPlayer: warmPlayer, fade: false, resumeAt: resumeAt)
                } else {
                    self.clearNext()
                    let prepared = try await self.prepare(entry)
                    if Task.isCancelled { prepared.source.cancel(); return }
                    self.activate(prepared, warmPlayer: nil, fade: false, resumeAt: resumeAt)
                }
            } catch {
                if !Task.isCancelled { self.loading = false; self.message = "Не удалось открыть трек \(entry.track.id).\n\n\(error.localizedDescription)" }
            }
        }
    }

    private func activate(_ prepared: Prepared, warmPlayer: AVPlayer?, fade: Bool, resumeAt: Double = 0) {
        needsQualityReload = false
        pendingLoad = nil; restoredPosition = nil; activationID = UUID()
        let startID = activationID
        if fade { reportRadioEnd("trackFinished") }
        let changedTrack = currentEntry?.id != prepared.entry.id
        if changedTrack {
            radioPreviousID = current?.id
            listenedSeconds = 0; lastMediaTime = 0; reportedStarted = false; reportedEnd = false
        }
        let oldPlayer = player
        let oldSource = currentSource
        if let clock = clock { clock.player.removeTimeObserver(clock.token); self.clock = nil }
        observation = nil
        clearNext()
        if !fade {
            finishFade()
            oldPlayer.pause(); oldPlayer.replaceCurrentItem(with: nil); oldSource?.cancel()
        } else {
            outgoingPlayer = oldPlayer
            outgoingSource = oldSource
            outgoingEqualizer = currentEqualizer; outgoingEqualizerTrackID = current?.id
        }
        player = warmPlayer ?? AVPlayer(playerItem: prepared.item)
        observeTimeControl()
        player.automaticallyWaitsToMinimizeStalling = true
        player.volume = fade ? 0 : 1
        currentSource = prepared.source
        currentEqualizer = prepared.equalizer
        offline?.currentFile = prepared.source.localFile
        currentEntry = prepared.entry
        playingQuality = prepared.requestedQuality
        order.select(prepared.entry.id)
        if changedTrack {
            history.insert(PlaybackHistoryItem(track: prepared.entry.track, played: Date()), at: 0)
            history = Array(history.prefix(100))
        }
        currentSource?.activate()
        let newArtwork = current?.id != prepared.track.id || current?.cover != prepared.track.cover
        current = prepared.track
        updateEqualizers()
        selectedID = prepared.entry.id
        isReplacement = prepared.replaced
        position = 0
        duration = (prepared.track.durationMs ?? 0) / 1000
        loading = false
        fallbackUsed = false
        if newArtwork { loadArtwork(prepared.track) }
        observe(prepared.item, track: prepared.track)
        attachClock()
        if resumeAt > 0, resumeAt.isFinite {
            loading = true; position = resumeAt
            let startingPlayer = player
            startingPlayer.seek(to: CMTime(seconds: resumeAt, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak startingPlayer] _ in
                Task { @MainActor [weak self, weak startingPlayer] in
                    guard let self = self, let startingPlayer = startingPlayer, self.player === startingPlayer, self.activationID == startID else { return }
                    self.loading = false; self.resume(userInitiated: false); self.planNext(); self.saveSession()
                }
            }
        } else {
            resume(userInitiated: false)
            if fade { runFade() } else { planNext() }
            saveSession()
        }
    }

    private func observe(_ item: AVPlayerItem, track: CensorTrack) {
        observation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            guard item.status == .failed else { return }
            let ns = item.error.map { $0 as NSError }
            let detail = "\(ns?.domain ?? "AVFoundation"), код \(ns?.code ?? 0)"
            Task { @MainActor [weak self] in
                guard let self = self, item === self.player.currentItem else { return }
                if let source = self.currentSource, case .stream = source, !self.fallbackUsed {
                    self.recoverWithDownload(track)
                } else {
                    self.message = "Не удалось воспроизвести трек \(track.id).\n\(detail)"; self.pause()
                }
            }
        }
    }

    private func recoverWithDownload(_ track: CensorTrack) {
        let resumeAt = position
        if let entry = currentEntry { pendingLoad = (entry, resumeAt) }
        fallbackUsed = true
        loadingTask?.cancel()
        finishFade(); clearNext()
        observation = nil
        player.pause(); player.replaceCurrentItem(with: nil)
        currentSource?.cancel()
        loading = true; playing = false
        loadingTask = Task { [weak self] in
            guard let self = self else { return }
            do {
                let recoveredTrack: CensorTrack
                let source: AudioSource
                if !self.isReplacement, let original = self.currentEntry?.track, let token = TokenStore.read() {
                    let fresh = try await StreamResolver.prepare(original, token: token, protecting: nil, preferStreaming: false, quality: self.playingQuality ?? self.preferences?.effectiveStreaming ?? .high)
                    recoveredTrack = fresh.track; source = fresh.source
                } else {
                    let file = try await AudioFiles.shared.prepare(track.audio, protecting: self.currentSource?.localFile)
                    recoveredTrack = track; source = .file(file)
                }
                try Task.checkCancellation()
                guard try await source.asset.load(.isPlayable) else { throw PlaybackFailure(detail: "Неподдерживаемое аудио.") }
                try Task.checkCancellation()
                guard let entry = self.currentEntry else { return }
                let prepared = try await self.makePrepared(entry: entry, track: recoveredTrack, source: source, replaced: self.isReplacement, quality: self.playingQuality)
                self.activate(prepared, warmPlayer: nil, fade: false, resumeAt: resumeAt)
                self.fallbackUsed = true
            } catch {
                if !Task.isCancelled { self.loading = false; self.message = "Резервная загрузка трека \(track.id): \(error.localizedDescription)" }
            }
        }
    }

    private func attachClock() {
        let observed = player
        let token = observed.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { [weak self, weak observed] _ in
            Task { @MainActor [weak self, weak observed] in
                guard let self = self, let observed = observed, self.player === observed else { return }; self.tick()
            }
        }
        clock = (observed, token)
    }
    private func tick() {
        guard !loading else { return }
        updateEqualizerAvailability()
        let time = player.currentTime().seconds
        let length = player.currentItem?.duration.seconds ?? 0
        position = time.isFinite ? max(0, time) : 0
        if player.timeControlStatus == .playing {
            let delta = position - lastMediaTime
            if delta >= 0 && delta <= 1 { listenedSeconds += delta }
            if !reportedStarted {
                reportedStarted = true
                sendRadioFeedback(type: "trackStarted", track: current?.id)
                refillRadio()
            }
        }
        lastMediaTime = position
        if length.isFinite && length > 0 { duration = length }
        updateNowPlaying()
        if Date().timeIntervalSince(lastSaved) >= 5 { saveSession() }
        let remaining = duration - position
        let fadeLength = min(max(0, crossfadeSeconds), duration / 2)
        if playing, !loading, !sleepAtEnd, outgoingPlayer == nil, repeatMode != 2, fadeLength > 0,
           duration > 2, remaining > 0, remaining <= fadeLength,
           let ready = nextPrepared, nextPrerolled, ready.item.status == .readyToPlay {
            guard prefetchIsCurrent(ready) else { planNext(); return }
            let warm = takeNextPlayer()
            transitionDirection = 1
            activate(ready, warmPlayer: warm, fade: true)
        }
    }

    private func chooseNext(manual: Bool = false) -> Entry? {
        order.next(repeatMode: repeatMode, manual: manual)
    }
    private func prefetchIsCurrent(_ prepared: Prepared) -> Bool {
        if let quality = prepared.requestedQuality, quality != (preferences?.effectiveStreaming ?? .high) { return false }
        if case .downloaded(let record) = prepared.entry.entry { return offline?.preparedRecord(record.id)?.track.audio == prepared.track.audio }
        let original = prepared.entry.track
        let version = self.version(for: prepared.entry)
        let replacement = version == .original ? nil : replacement(for: prepared.entry)
        if prepared.track.audio.isFileURL {
            return offline?.prepared(original, version: version, replacement: replacement)?.track.audio == prepared.track.audio
        }
        return (replacement != nil) == prepared.replaced && (replacement == nil || replacement?.audio == prepared.track.audio)
    }
    private func planNext() {
        clearNext()
        if continuationStarting && !canContinue { cancelContinuation() }
        guard outgoingPlayer == nil, !loading else { return }
        guard let entry = chooseNext() else { prepareContinuation(); return }
        cancelContinuation()
        plannedNext = entry // Shuffle is chosen exactly once and this same entry is used by Next and crossfade.
        let generation = planID
        prefetchTask = Task { [weak self] in
            guard let self = self else { return }
            do {
                // Let the active track obtain its startup buffer before starting the second connection.
                try await Task.sleep(nanoseconds: 1_500_000_000)
                while self.playing && self.player.timeControlStatus != .playing {
                    try await Task.sleep(nanoseconds: 200_000_000)
                }
                try Task.checkCancellation()
                let prepared = try await self.prepare(entry)
                guard !Task.isCancelled, self.planID == generation else { prepared.source.cancel(); return }
                self.nextPrepared = prepared
                prepared.source.limitPrefetch()
                let warm = AVPlayer(playerItem: prepared.item)
                warm.volume = 0
                self.nextPlayer = warm
                self.nextPreroll = PlayerPreroll(player: warm) { [weak self, weak warm] ready in
                    guard let self = self, let warm = warm,
                          self.planID == generation, self.nextPlayer === warm else { return }
                    self.nextPreroll = nil
                    self.nextPrerolled = ready
                    if !ready {
                        // Discard only the failed warm player; the current track keeps playing.
                        warm.pause(); warm.replaceCurrentItem(with: nil)
                        self.nextPlayer = nil
                        self.nextPrepared?.source.cancel(); self.nextPrepared = nil
                    }
                }
            } catch { /* Retry normally if the user reaches a track whose prefetch failed. */ }
        }
    }
    private func takeNextPlayer() -> AVPlayer? {
        planID = UUID()
        nextPreroll?.cancel(); nextPreroll = nil
        let warm = nextPlayer
        nextPlayer = nil; nextPrepared = nil; nextPrerolled = false
        prefetchTask = nil; plannedNext = nil
        return warm
    }
    private func clearNext() {
        planID = UUID()
        prefetchTask?.cancel(); prefetchTask = nil
        nextPreroll?.cancel(); nextPreroll = nil
        nextPlayer?.pause(); nextPlayer?.replaceCurrentItem(with: nil); nextPlayer = nil
        nextPrepared?.source.cancel(); nextPrepared = nil
        nextPrerolled = false; plannedNext = nil
    }

    private func runFade() {
        guard let old = outgoingPlayer else { return }
        fadeTask = Task { [weak self] in
            guard let self = self else { return }
            // Never fade away audible music until the incoming player actually starts.
            while self.playing && self.player.timeControlStatus != .playing {
                if Task.isCancelled { return }
                if old.currentItem?.status == .failed { break }
                do { try await Task.sleep(nanoseconds: 50_000_000) } catch { return }
            }
            let oldDuration = old.currentItem?.duration.seconds ?? 0
            let remaining = oldDuration - old.currentTime().seconds
            let length = remaining.isFinite ? min(self.crossfadeSeconds, max(0, remaining)) : 0
            var elapsed = 0.0
            while elapsed < length {
                if Task.isCancelled { return }
                if self.player.timeControlStatus == .playing {
                    let gains = CrossfadeCurve.gains(elapsed: elapsed, duration: length)
                    old.volume = gains.outgoing; self.player.volume = gains.incoming
                    elapsed += 0.05
                }
                do { try await Task.sleep(nanoseconds: 50_000_000) } catch { return }
            }
            self.finishFade(); self.planNext()
        }
    }
    private func finishFade() {
        fadeTask?.cancel(); fadeTask = nil
        outgoingPlayer?.pause(); outgoingPlayer?.replaceCurrentItem(with: nil); outgoingPlayer = nil
        outgoingSource?.cancel(); outgoingSource = nil
        outgoingEqualizer = nil; outgoingEqualizerTrackID = nil
        player.volume = 1
    }

    private func activateAudioSession() throws {
        let session = AVAudioSession.sharedInstance()
        if session.category != .playback || session.mode != .default || !session.categoryOptions.isEmpty {
            try session.setCategory(.playback, mode: .default)
        }
        try session.setActive(true)
    }

    private func recoverInterruptedSession() -> Bool {
        do {
            // A begin notification is not guaranteed to have a matching end.
            // Only explicit user intent may probe activation before that end.
            try activateAudioSession()
            interruption.explicitActivationSucceeded()
            recordPlaybackEvent("explicit session recovery succeeded")
            return true
        } catch {
            let value = error as NSError
            recordPlaybackEvent("explicit session recovery failed \(value.domain)/\(value.code)")
            message = "Не удалось возобновить звук: \(error.localizedDescription)"
            return false
        }
    }

    func resume(userInitiated: Bool = true) {
        recordPlaybackEvent("play request explicit=\(userInitiated)")
        guard !loading else { return }
        if let deadline = sleepDeadline, deadline <= Date() { cancelSleepTimer(); pause(); return }
        var recoveredSession = false
        if interruption.isInterrupted {
            guard userInitiated, current != nil || pendingLoad != nil else { return }
            interruption.requestPlay(entry: selectedID, userInitiated: userInitiated)
            guard recoverInterruptedSession() else { return }
            recoveredSession = true
        }
        if let pending = pendingLoad { load(pending.item, resumeAt: pending.time, userInitiated: userInitiated); return }
        guard current != nil else { return }
        if let position = restoredPosition, let entry = currentEntry { load(entry, resumeAt: position, userInitiated: userInitiated); return }
        if needsQualityReload { needsQualityReload = false; reloadVersion(userInitiated: userInitiated); return }
        if player.currentItem == nil, let entry = currentEntry { load(entry, resumeAt: position, userInitiated: userInitiated); return }
        do {
            if !recoveredSession { try activateAudioSession() }
            player.play(); playing = true; updateNowPlaying()
            if plannedNext == nil { planNext() }
        } catch {
            let value = error as NSError
            recordPlaybackEvent("session activation failed \(value.domain)/\(value.code)")
            message = error.localizedDescription
        }
    }
    func pause(preserveInterruptionResume: Bool = false) {
        recordPlaybackEvent("pause preserveResume=\(preserveInterruptionResume)")
        if !preserveInterruptionResume { interruption.cancelResume() }
        cancelContinuation()
        cancelWaveRequest()
        activationID = UUID()
        loadingTask?.cancel(); loading = false
        let wasFading = outgoingPlayer != nil
        finishFade(); player.pause(); playing = false; updateNowPlaying(); saveSession()
        if wasFading { planNext() }
    }
    func stop(preserveSleepTimer: Bool = false) {
        if !preserveSleepTimer { cancelSleepTimer() }
        pause(); clearNext()
        leaveRadio()
        observation = nil
        timeControlObservation = nil
        if let clock = clock { clock.player.removeTimeObserver(clock.token); self.clock = nil }
        player.replaceCurrentItem(with: nil); currentSource?.cancel(); currentSource = nil; currentEntry = nil
        currentEqualizer = nil; equalizerNotice = nil
        currentEqualizerEnabled = false
        offline?.currentFile = nil
        artworkTask?.cancel(); artworkTask = nil; artwork = nil; artworkID = UUID()
        current = nil; selectedID = nil; order = PlaybackOrder(); position = 0; duration = 0; restoredPosition = nil; pendingLoad = nil
        refreshRemoteLikeCommand()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
    func toggle() { playing ? pause() : resume() }
    func seek(_ seconds: Double) {
        guard !loading else { return }
        currentEqualizer?.reset()
        if let pending = pendingLoad, pending.item.id == currentEntry?.id { pendingLoad = (pending.item, max(0, min(seconds, duration))) }
        let wasFading = outgoingPlayer != nil
        finishFade()
        player.seek(to: CMTime(seconds: max(0, min(seconds, duration)), preferredTimescale: 600))
        if restoredPosition != nil { restoredPosition = max(0, min(seconds, duration)); position = restoredPosition ?? 0 }
        saveSession()
        if wasFading { planNext() }
    }
    func next(automatic: Bool = false) {
        transitionDirection = 1
        if !automatic { cancelWaveRequest() }
        if !automatic { reportRadioEnd("skip") }
        if loading, let selectedID = selectedID, selectedID != currentEntry?.id,
           let entry = order.next(repeatMode: repeatMode, manual: true, after: selectedID) {
            load(entry, userInitiated: !automatic); return
        }
        if let entry = plannedNext ?? chooseNext(manual: !automatic) { load(entry, userInitiated: !automatic) }
        else if radioStation != nil {
            loading = true
            refillRadio(force: true)
            let pending = radioLoadTask
            loadingTask?.cancel()
            loadingTask = Task { [weak self] in
                await pending?.value
                guard let self = self, !Task.isCancelled else { return }
                self.loading = false
                if let entry = self.chooseNext() { self.load(entry, userInitiated: !automatic) }
                else { self.message = self.waveNotice ?? "Волна пока не вернула следующий трек. Попробуйте включить её заново."; self.pause() }
            }
        } else if canContinue { continueWithWave(userInitiated: !automatic) }
        else { pause() }
    }
    func previous() {
        cancelWaveRequest()
        if position > 3 && !loading { seek(0); return }
        previousTrack()
    }
    func previousTrack() {
        cancelWaveRequest(); transitionDirection = -1
        guard let entry = order.previous(before: selectedID) else { seek(0); return }
        reportRadioEnd("skip")
        load(entry, userInitiated: true)
    }

    private func reportRadioEnd(_ type: String) {
        guard radioStation != nil, reportedStarted, !reportedEnd else { return }
        reportedEnd = true
        sendRadioFeedback(type: type, track: current?.id, played: listenedSeconds)
    }
    private func sendRadioFeedback(type: String, track: String?, played: Double = 0, batch: String? = nil) {
        guard let station = radioStation else { return }
        let batch = batch ?? track.flatMap { radioBatches[$0] }
        if track != nil && batch == nil { return }
        let generation = radioID
        let preceding = feedbackTask
        feedbackTask = Task { [weak self] in
            await preceding?.value
            guard let self = self, !Task.isCancelled, self.radioID == generation else { return }
            do { try await WaveAPI.feedback(station: station.id, batch: batch, type: type, track: track, played: played) }
            catch { if self.radioID == generation { self.waveNotice = "Яндекс не принял событие прослушивания: \(error.localizedDescription)" } }
        }
    }
    private func refillRadio(force: Bool = false) {
        guard let station = radioStation, let id = current?.id, radioLoadTask == nil,
              force || radioRefillID != id else { return }
        radioRefillID = id
        let generation = radioID
        let after = radioPreviousID ?? id
        let events = feedbackTask
        radioLoadTask = Task { [weak self] in
            await events?.value
            guard let self = self, !Task.isCancelled, self.radioID == generation else { return }
            defer { if self.radioID == generation { self.radioLoadTask = nil } }
            do {
                let batch = try await WaveAPI.tracks(station: station.id, after: after)
                guard !Task.isCancelled, self.radioID == generation else { return }
                let existing = Set(self.order.items.map { $0.entry.id })
                for track in batch.tracks where !existing.contains(track.id) && !(self.library?.disliked.contains(track.id) ?? false) {
                    self.order.append([.yandex(track)]); self.radioBatches[track.id] = batch.id
                }
                self.order.trimPast(keeping: 30)
                let retained = Set(self.order.items.map { $0.entry.id })
                self.radioBatches = self.radioBatches.filter { retained.contains($0.key) }
                self.saveSession()
                if self.plannedNext == nil { self.planNext() }
            } catch { if self.radioID == generation { self.waveNotice = "Не удалось продолжить волну: \(error.localizedDescription)" } }
        }
    }
    private func leaveRadio() {
        radioID = UUID(); radioStation = nil; waveTitle = nil; waveNotice = nil
        radioLoadTask?.cancel(); radioLoadTask = nil
        feedbackTask?.cancel(); feedbackTask = nil
        radioBatches = [:]; radioPreviousID = nil; radioRefillID = nil
    }

    private var canContinue: Bool {
        PlaybackContinuation.eligible(enabled: autoContinue, hasCurrent: currentOriginal != nil,
            hasNext: order.next(repeatMode: repeatMode, manual: true) != nil,
            repeatMode: repeatMode, sleepAtEnd: sleepAtEnd, isRadio: radioStation != nil) && library?.connected == true
    }
    private func cancelContinuation() {
        continuationID = UUID(); continuationTask?.cancel(); continuationTask = nil; continuationBatch = nil
        if continuationStarting {
            continuationStarting = false; loadingTask?.cancel(); loading = false
        }
    }
    private func prepareContinuation() {
        guard canContinue, playing, continuationTask == nil, continuationBatch == nil,
              let track = currentOriginal, let origin = currentQueueID, let library = library else { return }
        let generation = continuationID, account = library.accountID
        continuationTask = Task { [weak self] in
            guard let self = self else { return }
            defer { if self.continuationID == generation { self.continuationTask = nil } }
            do {
                try await Task.sleep(nanoseconds: 1_500_000_000)
                let station = try WaveStation.seeded(.track, id: track.id, title: track.title)
                let batch = try await WaveAPI.tracks(station: station.id)
                guard !Task.isCancelled, self.continuationID == generation, self.currentQueueID == origin,
                      library.accountID == account, self.canContinue else { return }
                let filtered = PlaybackContinuation.candidates(batch.tracks, seed: track.id, disliked: library.disliked)
                if !filtered.isEmpty { self.continuationBatch = (station, WaveBatch(tracks: filtered, id: batch.id)) }
            } catch { /* Retry when the queue actually ends; a speculative request shows no alert. */ }
        }
    }
    private func continueWithWave(userInitiated: Bool) {
        guard canContinue, let origin = currentQueueID, let track = currentOriginal, let library = library else { pause(); return }
        prepareContinuation()
        let pending = continuationTask, generation = continuationID, account = library.accountID
        loadingTask?.cancel(); playing = false; loading = true; continuationStarting = true
        loadingTask = Task { [weak self] in
            await pending?.value
            guard let self = self, !Task.isCancelled, self.continuationID == generation,
                  self.currentQueueID == origin, library.accountID == account, self.canContinue else { return }
            defer {
                if self.continuationID == generation { self.continuationStarting = false; self.loading = false }
            }
            do {
                let ready: (station: WaveStation, batch: WaveBatch)
                if let prepared = self.continuationBatch {
                    let tracks = PlaybackContinuation.candidates(prepared.batch.tracks, seed: track.id, disliked: library.disliked)
                    guard !tracks.isEmpty else { throw PlaybackFailure(detail: "Волна пока не нашла подходящие треки.") }
                    ready = (prepared.station, WaveBatch(tracks: tracks, id: prepared.batch.id))
                }
                else {
                    let station = try WaveStation.seeded(.track, id: track.id, title: track.title)
                    let batch = try await WaveAPI.tracks(station: station.id)
                    let tracks = PlaybackContinuation.candidates(batch.tracks, seed: track.id, disliked: library.disliked)
                    guard !tracks.isEmpty else { throw PlaybackFailure(detail: "Волна пока не нашла продолжение. Попробуй другой трек.") }
                    ready = (station, WaveBatch(tracks: tracks, id: batch.id))
                }
                guard !Task.isCancelled, self.continuationID == generation, self.currentQueueID == origin,
                      library.accountID == account, self.canContinue else { return }
                self.playWave(ready.batch, station: ready.station, library: library, userInitiated: userInitiated)
            } catch {
                if !Task.isCancelled, self.continuationID == generation {
                    self.loading = false; self.message = "Не удалось продолжить музыку: \(error.localizedDescription)"; self.pause()
                }
            }
        }
    }

    func bind(library: LibraryModel, offline: OfflineModel, preferences: AudioPreferences, equalizer: EqualizerModel? = nil) {
        self.offline = offline; self.preferences = preferences
        if self.library !== library {
            self.library = library
            libraryReactionSubscription = library.objectWillChange
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in self?.refreshRemoteLikeCommand() }
        }
        refreshRemoteLikeCommand()
        if equalizerModel !== equalizer {
            equalizerModel = equalizer
            equalizerSubscription = equalizer?.$settings.receive(on: RunLoop.main).sink { [weak self] _ in self?.updateEqualizers() }
        }
        guard boundAccount != library.accountID else { self.library = library; return }
        stop()
        self.library = library; boundAccount = library.accountID; sessionDirectory = library.userDirectory; history = []
        if let file = library.userFile("history.json"), let data = try? Data(contentsOf: file) {
            history = Array(((try? JSONDecoder().decode([PlaybackHistoryItem].self, from: data)) ?? []).prefix(100))
        }
        guard let file = library.userFile("playback.json"), let data = try? Data(contentsOf: file),
              let saved = try? JSONDecoder().decode(PlaybackSnapshot.self, from: data), saved.order.isValid,
              let entry = saved.order.current else { return }
        order = saved.order; currentEntry = entry; selectedID = entry.id
        // Set the flag before restoring controls so didSet cannot prepare audio on launch.
        loading = true; restoring = true
        shuffle = saved.shuffle; repeatMode = min(2, max(0, saved.repeatMode))
        restoring = false
        radioStation = saved.station; waveTitle = saved.station?.title; radioBatches = saved.batches
        let original = entry.track
        let version = self.version(for: entry)
        let replacement = version == .original ? nil : replacement(for: entry)
        let local: (track: CensorTrack, source: AudioSource, replaced: Bool)?
        if case .downloaded(let record) = entry.entry { local = offline.preparedRecord(record.id) }
        else { local = offline.prepared(original, version: version, replacement: replacement) }
        current = local?.track ?? replacement ?? CensorTrack(id: original.id, title: original.title, artist: original.artist, cover: original.cover,
            audio: original.webURL, durationMs: original.durationMs, artistID: original.artistID, albumID: original.albumID)
        isReplacement = local?.replaced ?? (replacement != nil)
        duration = (current?.durationMs ?? 0) / 1000
        position = saved.position.isFinite ? max(0, min(saved.position, duration > 0 ? duration : saved.position)) : 0
        restoredPosition = position; loading = false; playing = false
        if let track = current { loadArtwork(track) }; updateNowPlaying()
    }
    private func updateEqualizers() {
        guard let model = equalizerModel else { return }
        if let id = current?.id {
            let configuration = model.configuration(for: id)
            currentEqualizerEnabled = configuration.enabled
            currentEqualizer?.update(configuration)
            updateEqualizerAvailability()
        }
        if let ready = nextPrepared { ready.equalizer?.update(model.configuration(for: ready.entry.track.id)) }
        if let id = outgoingEqualizerTrackID { outgoingEqualizer?.update(model.configuration(for: id)) }
    }
    private func updateEqualizerAvailability() {
        let notice = currentEqualizerEnabled && (currentEqualizer == nil || currentEqualizer?.isUnsupported == true) ? "Для этого источника эквалайзер недоступен." : nil
        if equalizerNotice != notice { equalizerNotice = notice }
    }
    func saveSession() {
        guard !restoring, !loading, order.current != nil, currentEntry?.id == order.current?.id,
              let directory = sessionDirectory else { return }
        let file = directory.appendingPathComponent("playback.json"), historyFile = directory.appendingPathComponent("history.json")
        lastSaved = Date()
        let snapshot = PlaybackSnapshot(order: order, position: position, shuffle: shuffle, repeatMode: repeatMode, station: radioStation, batches: radioBatches)
        let history = history
        let previous = persistenceTask
        previous?.cancel()
        persistenceTask = Task.detached(priority: .utility) {
            await previous?.value
            guard !Task.isCancelled else { return }
            do {
                let data = try JSONEncoder().encode(snapshot), historyData = try JSONEncoder().encode(history)
                try Task.checkCancellation()
                try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                try historyData.write(to: historyFile, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            } catch { /* A failed snapshot must never interrupt audio. */ }
        }
    }
    func clearHistory() {
        history = []
        if let file = sessionDirectory?.appendingPathComponent("history.json") {
            let previous = persistenceTask; previous?.cancel()
            persistenceTask = Task.detached(priority: .utility) {
                await previous?.value
                guard !Task.isCancelled else { return }
                try? Data("[]".utf8).write(to: file, options: .atomic)
            }
        }
        saveSession()
    }
    func playDownloaded(_ record: OfflineRecord, records: [OfflineRecord], library: LibraryModel) {
        cancelWaveRequest(); transitionDirection = 1
        leaveRadio(); self.library = library
        order.start(records.map { .downloaded($0) }, at: record.track.id, selectedIndex: records.firstIndex { $0.id == record.id })
        if let entry = order.current { load(entry, userInitiated: true) }
    }
    func enqueue(_ track: YandexTrack, next: Bool, library: LibraryModel) {
        self.library = library
        if current == nil { playLiked(track, tracks: [track], library: library); return }
        order.enqueue(.yandex(track), next: next); planNext(); saveSession()
    }
    func moveQueue(from offsets: IndexSet, to destination: Int) { order.moveUpcoming(from: offsets, to: destination); planNext(); saveSession() }
    func removeQueue(_ keys: Set<UUID>) { order.removeUpcoming(keys); planNext(); saveSession() }
    func playQueueItem(_ item: QueueItem) { cancelWaveRequest(); transitionDirection = 1; reportRadioEnd("skip"); load(item, userInitiated: true) }
    func previewTrack(_ item: QueueItem) -> YandexTrack {
        if case .downloaded(let record) = item.entry {
            let display = offline?.displayTrack(record) ?? record.track
            return YandexTrack(id: display.id, title: record.metadata.title, artist: record.metadata.artist, cover: display.cover,
                artistID: display.artistID, albumID: display.albumID, durationMs: record.metadata.durationMs)
        }
        let original = item.track
        let version = self.version(for: item)
        let replacement = replacement(for: item)
        if let saved = offline?.prepared(original, version: version, replacement: replacement) {
            let media = saved.track
            return YandexTrack(id: original.id, title: media.title, artist: media.artist, cover: media.cover,
                artistID: media.artistID, albumID: media.albumID, durationMs: media.durationMs)
        }
        guard version != .original, let replacement = replacement else { return original }
        return YandexTrack(id: original.id, title: replacement.title, artist: replacement.artist, cover: replacement.cover ?? original.cover,
            artistID: replacement.artistID ?? original.artistID, albumID: replacement.albumID ?? original.albumID, durationMs: replacement.durationMs)
    }
    @discardableResult
    func swipeTrack(from origin: UUID, to destination: UUID, direction: TrackSwipeDirection) -> Bool {
        guard currentQueueID == origin, !loading else { return false }
        let expected = direction == .next ? swipeNext : swipePrevious
        guard expected?.id == destination else { return false }
        // Keep the ordinary skip/feedback and prefetch paths; never choose a different shuffle result.
        if direction == .next { next() } else { previousTrack() }
        return true
    }
    func qualityChanged(reloadCurrent: Bool = false) {
        if !playing && !loading {
            if reloadCurrent { needsQualityReload = !isReplacement && current?.audio.isFileURL == false }
            clearNext(); return
        }
        if reloadCurrent, loading, let pending = pendingLoad { load(pending.item, resumeAt: pending.time, userInitiated: true) }
        else if reloadCurrent, playing, !isReplacement, current?.audio.isFileURL == false { reloadVersion(userInitiated: true) }
        else { planNext() }
    }
    private func cancelWaveRequest() { waveRequestID = UUID(); startingWave = false }
    func startWave(_ station: WaveStation, library: LibraryModel, settings: (mood: String, diversity: String, language: String)? = nil) async throws -> Bool {
        guard library.connected else { throw YandexError.unauthorized }
        cancelContinuation()
        let request = UUID(), account = library.accountID
        waveRequestID = request; startingWave = true
        defer { if waveRequestID == request { startingWave = false } }
        do {
            if let settings = settings, station.id == WaveStation.personal.id {
                try await WaveAPI.settings(station: station.id, mood: settings.mood, diversity: settings.diversity, language: settings.language)
            }
            guard waveRequestID == request, account == library.accountID, !Task.isCancelled else { return false }
            let batch = try await WaveAPI.tracks(station: station.id)
            guard waveRequestID == request, account == library.accountID, !Task.isCancelled else { return false }
            transitionDirection = 1
            playWave(batch, station: station, library: library)
            return true
        } catch {
            guard waveRequestID == request, account == library.accountID, !Task.isCancelled else { return false }
            throw error
        }
    }
    func reloadVersion(userInitiated: Bool = false) {
        guard var entry = currentEntry else { clearNext(); return }
        switch entry.entry {
        case .downloaded, .replacement:
            entry = QueueItem(id: entry.id, entry: .yandex(entry.track)); order.replace(entry)
        case .yandex: break
        }
        let time = position
        load(entry, resumeAt: time, userInitiated: userInitiated)
    }
    func versionChanged(for id: String) { if current?.id == id { reloadVersion(userInitiated: true) } else { planNext() } }
    func didDislike(_ trackID: String) {
        removeQueue(Set(order.upcoming.filter { $0.track.id == trackID }.map(\.id)))
        if current?.id == trackID { next() }
    }
    func setSleepTimer(minutes: Int? = nil, endOfTrack: Bool = false) {
        cancelSleepTimer()
        sleepAtEnd = endOfTrack
        if endOfTrack { cancelContinuation() }
        if let minutes = minutes { sleepDeadline = Date().addingTimeInterval(Double(max(1, minutes)) * 60) }
        guard sleepDeadline != nil else { return }
        sleepTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self = self, let deadline = self.sleepDeadline else { return }
                if Date() >= deadline { self.cancelSleepTimer(); self.pause(); return }
                do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
            }
        }
    }
    func cancelSleepTimer() { sleepTask?.cancel(); sleepTask = nil; sleepDeadline = nil; sleepAtEnd = false }

    private func loadArtwork(_ track: CensorTrack) {
        artworkTask?.cancel(); artwork = nil; artworkID = UUID()
        let generation = artworkID
        artworkTask = Task { [weak self] in
            let image = await NowPlayingArtwork.load(track.cover)
            guard let self = self, !Task.isCancelled, self.artworkID == generation, self.current?.id == track.id else { return }
            self.artwork = image
            self.updateNowPlaying()
        }
    }
    private func refreshRemoteLikeCommand() {
        let track = currentOriginal
        let liked = track.map { track in library?.liked.contains(where: { $0.id == track.id }) == true } ?? false
        let enabled = current != nil && !loading && library?.connected == true && library?.syncing == false
            && track.map { library?.reactionBusy.contains($0.id) == false } == true
        remoteLikeCommand?.update(track: track, accountID: library?.accountID, liked: liked, enabled: enabled)
    }
    private func updateNowPlaying() {
        refreshRemoteLikeCommand()
        guard let track = current else { return }
        var info: [String: Any] = [MPMediaItemPropertyTitle: track.title, MPMediaItemPropertyArtist: track.artist,
            MPMediaItemPropertyPlaybackDuration: duration, MPNowPlayingInfoPropertyElapsedPlaybackTime: position,
            MPNowPlayingInfoPropertyPlaybackRate: player.timeControlStatus == .playing ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
            MPNowPlayingInfoPropertyIsLiveStream: false,
            MPNowPlayingInfoPropertyExternalContentIdentifier: track.id]
        if let artwork = artwork { info[MPMediaItemPropertyArtwork] = artwork }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func observeTimeControl() {
        timeControlObservation = player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] observed, _ in
            let status = observed.timeControlStatus.rawValue
            let waiting = observed.reasonForWaitingToPlay?.rawValue ?? "none"
            Task { @MainActor [weak self, weak observed] in
                guard let self = self, let observed = observed, self.player === observed else { return }
                self.recordPlaybackEvent("timeControl=\(status) waiting=\(waiting)")
            }
        }
    }

    func noteApplicationPhase(_ phase: String) {
        recordPlaybackEvent("application=\(phase)")
    }

    private func tapDiagnostics() -> String {
        guard let processor = currentEqualizer else { return "tap=none" }
        let value = processor.audioMeterDiagnostics
        return "tap blocks=\(value.processedBlocks) errors=\(value.sourceErrors) lastError=\(value.lastSourceError) prepare=\(value.prepareCount) unprepare=\(value.unprepareCount)"
    }

    private func recordPlaybackEvent(_ event: String) {
        let time = String(format: "%.3f", ProcessInfo.processInfo.systemUptime)
        let mediaTime = player.currentTime().seconds
        let position = mediaTime.isFinite ? String(format: "%.3f", mediaTime) : "?"
        playbackEvents.append("\(time) \(event) | control=\(player.timeControlStatus.rawValue) intended=\(playing) loading=\(loading) interrupted=\(interruption.isInterrupted) position=\(position) \(tapDiagnostics())")
        if playbackEvents.count > 80 { playbackEvents.removeFirst(playbackEvents.count - 80) }
    }

    func playbackDiagnostics() -> String {
        recordPlaybackEvent("report requested")
        let session = AVAudioSession.sharedInstance()
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let outputs = session.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ",")
        let lines = ["F_ckCensor \(version) · iOS \(UIDevice.current.systemVersion)",
            "Audio events use system uptime in seconds; no account, track, URL or token is recorded.",
            "category=\(session.category.rawValue) mode=\(session.mode.rawValue) output=\(outputs)",
            "sampleRate=\(session.sampleRate) buffer=\(session.ioBufferDuration)"]
        return (lines + playbackEvents).joined(separator: "\n")
    }
}
