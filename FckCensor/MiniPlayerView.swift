import SwiftUI
import UIKit

@MainActor
struct MiniPlayerView: View {
    @EnvironmentObject var player: AudioPlayer
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let morphNamespace: Namespace.ID
    let expanded: Bool
    let transitioning: Bool
    let openPlayer: () -> Void

    private struct Page: Identifiable {
        let id: UUID
        let track: YandexTrack
    }
    private struct DragContext {
        let id = UUID()
        let current: Page
        let previous: Page?
        let next: Page?
    }
    private enum Phase: Equatable { case idle, dragging, settling, waiting, returning }
    @State private var context: DragContext?
    @State private var phase = Phase.idle
    @State private var offset: CGFloat = 0
    @State private var destination: Page?
    @State private var completionTask: Task<Void, Never>?
    @State private var rejectedUntilRelease = false
    @GestureState private var fingerDown = false
    private let height: CGFloat = 72
    private let gap: CGFloat = 8

    var body: some View {
        Group {
            if expanded {
                Color.clear.frame(height: height).padding(.horizontal, 10).padding(.bottom, 6)
            } else if let track = player.current, let id = player.currentQueueID {
                GeometryReader { geometry in
                    let width = geometry.size.width
                    let current = context?.current ?? Page(id: id, track: YandexTrack(id: track.id, title: track.title, artist: track.artist, cover: track.cover))
                    ZStack(alignment: .leading) {
                        if let previous = context?.previous {
                            card(previous, progress: 0, preview: "Предыдущий трек", interactive: phase == .waiting && destination?.id == previous.id,
                                loading: phase == .waiting && destination?.id == previous.id)
                                .offset(x: offset - width - gap)
                        }
                        card(current, progress: progress, preview: nil, interactive: phase == .idle, loading: player.loading && phase == .idle)
                            .offset(x: offset)
                        if let next = context?.next {
                            card(next, progress: 0, preview: "Следующий трек", interactive: phase == .waiting && destination?.id == next.id,
                                loading: phase == .waiting && destination?.id == next.id)
                                .offset(x: offset + width + gap)
                        }
                    }.frame(width: width, height: height)
                        .playerClip(phase != .idle)
                        .contentShape(Rectangle())
                        .highPriorityGesture(drag(width: width))
                        .onChange(of: width) { _ in reset() }
                }.frame(height: height).padding(.horizontal, 10).padding(.bottom, 6).transition(.identity)
            } else if player.loading {
                ProgressView("Открываем трек…").padding().frame(maxWidth: .infinity).background(.ultraThinMaterial)
            }
        }
        .onChange(of: fingerDown) { active in
            // onEnded is absent if the system cancels a recognizer (for example, an incoming call).
            guard !active else { return }
            let token = context?.id
            Task { @MainActor in
                await Task.yield()
                if !fingerDown { rejectedUntilRelease = false }
                if context?.id == token && phase == .dragging { returnToCenter() }
            }
        }
        .onChange(of: player.currentQueueID) { _ in reset() }
        .onChange(of: player.pendingQueueID) { id in
            if phase == .waiting, let id = id, id != destination?.id { reset() }
        }
        .onChange(of: player.playing) { playing in
            if !playing && (phase == .dragging || phase == .settling) { reset() }
        }
        .onChange(of: player.loading) { loading in
            if loading, phase != .waiting { reset(); return }
            guard phase == .waiting, !loading else { return }
            if player.currentQueueID == destination?.id { reset() }
            else { returnToCenter() }
        }
        .onChange(of: scenePhase) { value in if value != .active { reset() } }
        .onChange(of: expanded) { _ in reset() }
        .onDisappear { reset() }
    }

    private var progress: Double {
        let value = player.position / max(1, player.duration)
        return value.isFinite ? min(1, max(0, value)) : 0
    }

    private func card(_ page: Page, progress: Double, preview: String?, interactive: Bool, loading: Bool) -> some View {
        ZStack {
            // The full surface, including all empty space, opens the expanded player.
            // Playback buttons are siblings above it, so their taps never open the player.
            Button(action: openPlayer) {
                Rectangle().fill(.clear).frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel("Открыть плеер: \(page.track.title), \(page.track.artist)")

            HStack(spacing: 0) {
                HStack(spacing: 12) {
                    Artwork(url: page.track.cover, size: 46)
                        .playerMorph("player-cover", in: morphNamespace, enabled: preview == nil && !reduceMotion)
                    VStack(alignment: .leading, spacing: 4) {
                        if let preview = preview {
                            Text(preview.uppercased()).font(.system(size: 8, weight: .bold)).tracking(0.8).foregroundStyle(.red)
                        }
                        TrackTitleTicker(text: page.track.title, active: preview == nil && phase == .idle && player.playing && !transitioning)
                            .foregroundStyle(.primary)
                            .playerMorph("player-title", in: morphNamespace, enabled: preview == nil && !reduceMotion)
                        Text(page.track.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }.padding(.leading, 12).frame(maxWidth: .infinity, alignment: .leading)
                    .allowsHitTesting(false).accessibilityHidden(true)

                if loading {
                    ProgressView().frame(width: 42, height: 66).allowsHitTesting(false)
                } else {
                    Button { AppFeedback.tap(); player.toggle() } label: {
                        Image(systemName: preview == nil && player.playing ? "pause.fill" : "play.fill")
                            .font(.title2).frame(width: 42, height: 66).contentShape(Rectangle())
                    }.buttonStyle(PlayerPressStyle()).accessibilityLabel(player.playing ? "Пауза" : "Играть")
                        .playerMorph("player-play", in: morphNamespace, enabled: preview == nil && !reduceMotion)
                }
                Button { AppFeedback.tap(); player.next() } label: {
                    Image(systemName: "forward.end.fill").font(.title3).frame(width: 42, height: 66).contentShape(Rectangle())
                }.buttonStyle(PlayerPressStyle()).disabled(loading).accessibilityLabel("Следующий трек")
                    .playerMorph("player-next", in: morphNamespace, enabled: preview == nil && !reduceMotion)
            }.padding(.trailing, 5)

            GeometryReader { geometry in
                VStack { Spacer(minLength: 0); Rectangle().fill(.red).frame(width: geometry.size.width * CGFloat(progress), height: 2).frame(maxWidth: .infinity, alignment: .leading) }
            }.clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous)).allowsHitTesting(false).accessibilityHidden(true)
        }.frame(maxWidth: .infinity).frame(height: height)
            .background {
                RoundedRectangle(cornerRadius: 18, style: .continuous).fill(.ultraThinMaterial)
                    .playerMorph("player-surface", in: morphNamespace, enabled: preview == nil && !reduceMotion)
            }
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(.white.opacity(0.07), lineWidth: 0.5).allowsHitTesting(false))
            .allowsHitTesting(interactive)
            .accessibilityHidden(!interactive)
    }

    private func drag(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 12, coordinateSpace: .local)
            .updating($fingerDown) { _, down, _ in down = true }
            .onChanged { value in
                guard !rejectedUntilRelease, phase == .idle || phase == .dragging, !player.loading else { return }
                if context == nil {
                    guard PlayerSwipe.isHorizontal(x: Double(value.translation.width), y: Double(value.translation.height)),
                          let track = player.current, let id = player.currentQueueID else { return }
                    let previous = player.swipePrevious.map { Page(id: $0.id, track: player.previewTrack($0)) }
                    let next = player.swipeNext.map { Page(id: $0.id, track: player.previewTrack($0)) }
                    context = DragContext(current: Page(id: id, track: YandexTrack(id: track.id, title: track.title, artist: track.artist, cover: track.cover)), previous: previous, next: next)
                    phase = .dragging
                }
                guard let context = context else { return }
                var transaction = Transaction(); transaction.disablesAnimations = true
                withTransaction(transaction) {
                    offset = CGFloat(PlayerSwipe.offset(x: Double(value.translation.width), width: Double(width + gap),
                        hasPrevious: context.previous != nil, hasNext: context.next != nil))
                }
            }
            .onEnded { value in
                defer { rejectedUntilRelease = false }
                guard phase == .dragging, let context = context else { return }
                guard let direction = PlayerSwipe.destination(x: Double(value.translation.width), y: Double(value.translation.height),
                    predictedX: Double(value.predictedEndTranslation.width), width: Double(width),
                    hasPrevious: context.previous != nil, hasNext: context.next != nil),
                      let target = direction == .next ? context.next : context.previous else { returnToCenter(); return }
                finish(direction: direction, target: target, context: context, width: width)
            }
    }

    private func finish(direction: TrackSwipeDirection, target: Page, context: DragContext, width: CGFloat) {
        phase = .settling; destination = target
        let duration = reduceMotion ? 0.12 : 0.23
        withAnimation(.timingCurve(0.2, 0.75, 0.2, 1, duration: duration)) {
            offset = (direction == .next ? -1 : 1) * (width + gap)
        }
        completionTask?.cancel()
        completionTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000)) } catch { return }
            guard self.context?.id == context.id, phase == .settling else { return }
            phase = .waiting
            if player.swipeTrack(from: context.current.id, to: target.id, direction: direction) {
                AppFeedback.tap()
            } else { returnToCenter() }
        }
    }

    private func returnToCenter() {
        guard let token = context?.id else { reset(); return }
        completionTask?.cancel(); phase = .returning
        withAnimation(reduceMotion ? .easeOut(duration: 0.12) : .spring(response: 0.34, dampingFraction: 0.85)) { offset = 0 }
        completionTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: reduceMotion ? 120_000_000 : 360_000_000) } catch { return }
            guard context?.id == token, phase == .returning else { return }; reset()
        }
    }

    private func reset() {
        if fingerDown { rejectedUntilRelease = true }
        completionTask?.cancel(); completionTask = nil
        var transaction = Transaction(); transaction.disablesAnimations = true
        withTransaction(transaction) { context = nil; destination = nil; phase = .idle; offset = 0 }
    }
}
