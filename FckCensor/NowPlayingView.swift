import SwiftUI
import UIKit

@MainActor
struct NowPlayingView: View {
    @EnvironmentObject var player: AudioPlayer
    @EnvironmentObject var library: LibraryModel
    @EnvironmentObject var offline: OfflineModel
    let morphNamespace: Namespace.ID
    let transitioning: Bool
    let closePlayer: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var seeking = false
    @State private var seekValue = 0.0
    @State private var palette = PlayerPalette.fallback
    @State private var albumSheet: MusicAlbum?
    @State private var proposal: ReplacementProposal?
    @State private var showQueue = false
    @State private var showLyrics = false
    @State private var showEqualizer = false
    @State private var coverCloseOffset: CGFloat = 0
    @State private var coverHorizontalInteraction = false
    @State private var coverChangingTrack = false
    @GestureState private var closeOffset: CGFloat = 0

    var body: some View {
        GeometryReader { geometry in
            let closeDistance = max(closeOffset, coverCloseOffset)
            ZStack {
                PlayerBackdrop(palette: palette, animated: player.playing && scenePhase == .active && !reduceMotion && !transitioning)
                    .playerMorph("player-surface", in: morphNamespace, enabled: !reduceMotion)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.8), value: palette)
                VStack(spacing: 0) {
                    header.padding(.horizontal, 22).padding(.top, 10).padding(.bottom, 8).contentShape(Rectangle()).gesture(closeGesture)
                        .opacity(transitioning ? 0 : 1).animation(.easeOut(duration: 0.18), value: transitioning)
                    ScrollView(showsIndicators: false) {
                        VStack(spacing: 25) {
                            if player.current != nil {
                                PlayerCoverCarousel(size: max(120, min(geometry.size.width - 56, 360)), accent: palette.accent, shadowColor: palette.primary,
                                    morphNamespace: morphNamespace, transitioning: transitioning,
                                    closeOffset: $coverCloseOffset, horizontalInteraction: $coverHorizontalInteraction, changingTrack: $coverChangingTrack, collapse: closePlayer)
                                    .padding(.top, 16).padding(.bottom, 5)
                                timeline.disabled(coverChangingTrack)
                                    .opacity(transitioning ? 0 : 1).animation(.easeOut(duration: 0.18), value: transitioning)
                                playbackControls
                                if let notice = player.equalizerNotice { Text(notice).font(.footnote).foregroundStyle(.secondary) }
                                if let original = player.currentOriginal {
                                    quickActions(original).disabled(coverChangingTrack)
                                        .opacity(transitioning ? 0 : 1).animation(.easeOut(duration: 0.18), value: transitioning)
                                    HStack(spacing: 12) {
                                        Button { showLyrics = true } label: { Label("Текст песни", systemImage: "text.alignleft").frame(maxWidth: .infinity) }
                                        SeedWaveButton(kind: .track, id: original.id, name: original.title).frame(maxWidth: .infinity)
                                    }.font(.footnote.weight(.semibold)).buttonStyle(.bordered).tint(.white).disabled(coverChangingTrack)
                                        .opacity(transitioning ? 0 : 1).animation(.easeOut(duration: 0.18), value: transitioning)
                                }
                                if player.startingWave { ProgressView("Подбираем волну…").tint(.white) }
                                if player.loading { ProgressView("Открываем трек…").tint(.white) }
                                if let deadline = player.sleepDeadline { HStack { Text("Таймер сна:"); Text(deadline, style: .timer) }.font(.caption).foregroundStyle(.white.opacity(0.6)) }
                                if player.sleepAtEnd { Text("Таймер сна: в конце трека").font(.caption).foregroundStyle(.white.opacity(0.6)) }
                            }
                        }.padding(.horizontal, 28).padding(.bottom, 32)
                    }.scrollDisabled(coverHorizontalInteraction)
                }.offset(y: closeDistance * 0.65)
                    .scaleEffect(reduceMotion ? 1 : 1 - min(closeDistance / 2000, 0.06))
                    .animation(reduceMotion ? nil : .interactiveSpring(response: 0.35, dampingFraction: 0.85), value: closeDistance == 0)
            }.foregroundStyle(.white)
        }.contentShape(Rectangle()).accessibilityAddTraits(.isModal)
            .accessibilityAction(.escape, closePlayer)
            .sheet(item: $albumSheet) { album in NavigationStack { AlbumScreen(initial: album) } }
            .sheet(item: $proposal) { proposal in ReplacementReportView(proposal: proposal) }
            .sheet(isPresented: $showQueue) { QueueScreen() }
            .sheet(isPresented: $showLyrics) { LyricsScreen() }
            .sheet(isPresented: $showEqualizer) { EqualizerView(trackID: player.current?.id, trackTitle: player.current?.title) }
            .task(id: player.current?.cover) {
                let found = await PlayerPaletteLoader.load(player.current?.cover)
                guard !Task.isCancelled else { return }; palette = found
            }
    }
    private var header: some View {
        HStack(spacing: 16) {
            Button(action: closePlayer) { Image(systemName: "chevron.down").font(.title3.weight(.semibold)).frame(width: 40, height: 40) }.buttonStyle(PlayerPressStyle()).accessibilityLabel("Свернуть плеер")
            VStack(spacing: 5) {
                Capsule().fill(.white.opacity(0.25)).frame(width: 32, height: 4)
                Text(player.waveTitle ?? "Сейчас играет").font(.caption.weight(.semibold)).lineLimit(1)
            }.frame(maxWidth: .infinity)
            Menu {
                Button("Эквалайзер этого трека") { showEqualizer = true }
                if let original = player.currentOriginal { TrackVersionMenu(track: original) }
                if let track = player.current {
                    if let id = track.albumID {
                        Button("Перейти к альбому") { albumSheet = MusicAlbum(id: id, title: "Альбом", artist: track.artist, artistID: track.artistID, cover: track.cover, year: nil) }
                    }
                    Button("Предложить замену") { proposal = ReplacementProposal(id: track.id, title: track.title, artist: track.artist, replacementURL: player.isReplacement ? track.audio : nil) }
                }
            } label: { Image(systemName: "ellipsis").font(.title3.weight(.semibold)).frame(width: 40, height: 40) }.disabled(coverChangingTrack).accessibilityLabel("Действия с треком")
        }
    }
    private var timeline: some View {
        VStack(spacing: 4) {
            Slider(value: Binding(get: { seeking ? seekValue : min(player.position, max(player.duration, 1)) }, set: { seekValue = $0 }),
                in: 0...max(player.duration, 1), onEditingChanged: { editing in
                    if editing { seekValue = player.position }; seeking = editing
                    if !editing { player.seek(seekValue) }
                }).tint(.white).disabled(player.duration <= 0 || player.loading)
            HStack { Text(time(player.position)); Spacer(); Text(time(player.duration)) }.font(.caption.monospacedDigit()).foregroundStyle(.white.opacity(0.6))
        }
    }
    private var playbackControls: some View {
        HStack(spacing: 0) {
            Button { AppFeedback.tap(); player.shuffle.toggle() } label: { Image(systemName: "shuffle").foregroundStyle(player.shuffle ? palette.accent : .white.opacity(0.5)).frame(width: 36, height: 48) }
                .accessibilityLabel("Перемешивание").disabled(player.waveTitle != nil)
            Spacer(minLength: 6)
            Button { AppFeedback.tap(); player.previous() } label: { Image(systemName: "backward.end.fill").font(.system(size: 28)).frame(width: 42, height: 48) }.accessibilityLabel("Предыдущий трек")
            Spacer(minLength: 10)
            Button { AppFeedback.tap(); player.toggle() } label: {
                Image(systemName: player.playing ? "pause.fill" : "play.fill").font(.system(size: 29, weight: .semibold))
                    .foregroundStyle(.black).frame(width: 76, height: 76).background(.white, in: Circle())
            }.accessibilityLabel(player.playing ? "Пауза" : "Играть").disabled(player.loading)
                .playerMorph("player-play", in: morphNamespace, enabled: !reduceMotion)
            Spacer(minLength: 10)
            Button { AppFeedback.tap(); player.next() } label: { Image(systemName: "forward.end.fill").font(.system(size: 28)).frame(width: 42, height: 48) }.accessibilityLabel("Следующий трек")
                .playerMorph("player-next", in: morphNamespace, enabled: !reduceMotion)
            Spacer(minLength: 6)
            Button { AppFeedback.tap(); player.repeatMode = (player.repeatMode + 1) % 3 } label: {
                Image(systemName: player.repeatMode == 2 ? "repeat.1" : "repeat").foregroundStyle(player.repeatMode > 0 ? palette.accent : .white.opacity(0.5)).frame(width: 36, height: 48)
            }.accessibilityLabel("Повтор: \(player.repeatMode == 0 ? "выключен" : player.repeatMode == 1 ? "вся очередь" : "один трек")").disabled(player.waveTitle != nil)
        }.font(.title3).buttonStyle(PlayerPressStyle()).disabled(coverChangingTrack)
    }
    private func quickActions(_ original: YandexTrack) -> some View {
        HStack {
            TrackLikeButton(track: original)
            Spacer()
            Button {
                Task { if await library.react(original, dislike: true), library.disliked.contains(original.id) { player.didDislike(original.id) } }
            } label: { Image(systemName: library.disliked.contains(original.id) ? "hand.thumbsdown.fill" : "hand.thumbsdown") }
                .disabled(library.syncing || library.reactionBusy.contains(original.id)).accessibilityLabel("Не рекомендовать")
            Spacer()
            TrackDownloadButton(track: original, forceReplacement: player.isReplacement)
            Spacer()
            Button { showEqualizer = true; AppFeedback.tap() } label: { Image(systemName: "slider.vertical.3") }.accessibilityLabel("Эквалайзер")
            Spacer()
            Button { AppFeedback.tap(); showQueue = true } label: { Image(systemName: "list.bullet") }.accessibilityLabel("Очередь")
            Spacer()
            SleepTimerMenu()
        }.font(.title3).padding(.horizontal, 6)
    }
    private var closeGesture: some Gesture {
        DragGesture(minimumDistance: 20)
            .updating($closeOffset) { value, state, _ in
                guard value.translation.height > 0, value.translation.height > abs(value.translation.width) * 1.2 else { return }
                state = min(280, value.translation.height)
            }.onEnded { value in
                let vertical = value.translation.height, horizontal = abs(value.translation.width)
                if vertical > horizontal * 1.2 && (vertical > 110 || (vertical > 40 && value.predictedEndTranslation.height > 260)) { closePlayer() }
            }
    }
    private func time(_ value: Double) -> String {
        let seconds = Int(value.isFinite ? max(0, value) : 0)
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}
