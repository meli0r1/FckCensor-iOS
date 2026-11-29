import SwiftUI
import UIKit

@MainActor
struct PlayerCoverCarousel: View {
    @EnvironmentObject var player: AudioPlayer
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let size: CGFloat
    let accent: Color
    let shadowColor: Color
    let morphNamespace: Namespace.ID
    let transitioning: Bool
    @Binding var closeOffset: CGFloat
    @Binding var horizontalInteraction: Bool
    @Binding var changingTrack: Bool
    let collapse: () -> Void

    private struct Page {
        let id: UUID
        let track: YandexTrack
        let replaced: Bool?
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
    @State private var intent = PlayerCoverDrag()
    @State private var completionTask: Task<Void, Never>?
    @State private var rejectedUntilRelease = false
    @GestureState private var fingerDown = false
    private let gap: CGFloat = 16

    private var livePage: Page? {
        guard let track = player.current, let id = player.currentQueueID else { return nil }
        return Page(id: id, track: YandexTrack(id: track.id, title: track.title, artist: track.artist, cover: track.cover,
            artistID: track.artistID, albumID: track.albumID, durationMs: track.durationMs), replaced: player.isReplacement)
    }

    var body: some View {
        Group {
            if let live = livePage {
                let current = context?.current ?? live
                VStack(spacing: 24) {
                    covers(current)
                    captions(current)
                }
            }
        }.frame(width: size)
            .onChange(of: fingerDown) { active in
                guard !active else { return }
                Task { @MainActor in
                    // A recognizer can be cancelled without calling onEnded.
                    await Task.yield()
                    guard !fingerDown else { return }
                    rejectedUntilRelease = false; intent = PlayerCoverDrag()
                    restoreVerticalOffset()
                    if phase == .dragging { returnToCenter() }
                    if phase == .idle || phase == .waiting { horizontalInteraction = false }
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
            .onChange(of: size) { _ in reset() }
            .onChange(of: scenePhase) { value in if value != .active { reset() } }
            .onDisappear { reset() }
    }

    private func covers(_ current: Page) -> some View {
        let distance: CGFloat = reduceMotion ? 0 : CGFloat(player.transitionDirection) * 45
        return ZStack {
            if let previous = context?.previous { artwork(previous, shared: false).offset(x: offset - size - gap) }
            artwork(current, shared: true).id(current.id)
                .transition(.asymmetric(insertion: .offset(x: distance).combined(with: .opacity), removal: .offset(x: -distance).combined(with: .opacity)))
                .offset(x: offset)
            if let next = context?.next { artwork(next, shared: false).offset(x: offset + size + gap) }
        }.frame(width: size, height: size).playerClip(!transitioning)
            .shadow(color: shadowColor.opacity(0.4), radius: 28, y: 15)
            .contentShape(Rectangle())
            // Vertical scrolling remains available; this single recognizer routes horizontal
            // paging and downward collapse using a direction locked for the whole gesture.
            .simultaneousGesture(coverGesture)
            .animation(reduceMotion ? nil : .spring(response: 0.5, dampingFraction: 0.86), value: player.currentQueueID)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Обложка: \(current.track.title), \(current.track.artist)")
            .accessibilityAction(named: "Следующий трек") { accessibleSwitch(.next) }
            .accessibilityAction(named: "Предыдущий трек") { accessibleSwitch(.previous) }
    }

    private func artwork(_ page: Page, shared: Bool) -> some View {
        ZStack {
            Artwork(url: page.track.cover, size: size)
                .playerMorph("player-cover", in: morphNamespace, enabled: shared && !reduceMotion)
            if phase == .waiting && destination?.id == page.id {
                RoundedRectangle(cornerRadius: size * 0.18).fill(.black.opacity(0.15))
                ProgressView().tint(.white).padding(18).background(.ultraThinMaterial, in: Circle())
            }
        }.frame(width: size, height: size)
            .scaleEffect(reduceMotion || transitioning || player.playing || player.loading ? 1 : 0.94)
            .animation(reduceMotion ? nil : .spring(response: 0.4, dampingFraction: 0.85), value: player.playing)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: transitioning)
    }

    private func captions(_ current: Page) -> some View {
        ZStack(alignment: .top) {
            if let previous = context?.previous {
                caption(previous, role: .previous, interactive: false).offset(x: offset - size - gap)
            }
            caption(current, role: nil, interactive: phase == .idle).offset(x: offset)
            if let next = context?.next {
                caption(next, role: .next, interactive: false).offset(x: offset + size + gap)
            }
        }.frame(width: size, height: 140, alignment: .top).playerClip(!transitioning)
    }

    private func caption(_ page: Page, role: TrackSwipeDirection?, interactive: Bool) -> some View {
        VStack(spacing: 9) {
            Text(page.track.title).font(.system(size: 25, weight: .bold, design: .rounded))
                .multilineTextAlignment(.center).lineLimit(2).minimumScaleFactor(0.85)
                .playerMorph("player-title", in: morphNamespace, enabled: role == nil && !reduceMotion)
            Group {
                if interactive {
                    ArtistButton(trackID: page.track.id, artistID: page.track.artistID, name: page.track.artist)
                } else { Text(page.track.artist) }
            }.font(.subheadline).foregroundStyle(.white.opacity(0.7)).multilineTextAlignment(.center).lineLimit(2)
                .opacity(transitioning ? 0 : 1).animation(.easeOut(duration: 0.18), value: transitioning)
            if phase == .waiting && destination?.id == page.id {
                Text("Открываем трек…").font(.caption).foregroundStyle(accent)
            } else if let role = role {
                Label(role == .next ? "Следующий трек" : "Предыдущий трек", systemImage: role == .next ? "arrow.right" : "arrow.left")
                    .font(.caption).foregroundStyle(accent)
            } else {
                Label(page.replaced == true ? "Версия без цензуры" : "Яндекс Музыка", systemImage: page.replaced == true ? "sparkles" : "music.note")
                    .font(.caption).foregroundStyle(accent)
            }
        }.frame(width: size).allowsHitTesting(interactive)
            .accessibilityHidden(!interactive && !(phase == .waiting && destination?.id == page.id))
    }

    private var coverGesture: some Gesture {
        DragGesture(minimumDistance: 12, coordinateSpace: .local)
            .updating($fingerDown) { _, down, _ in down = true }
            .onChanged { value in
                guard !rejectedUntilRelease, phase != .settling, phase != .returning else { return }
                let axis = intent.update(x: Double(value.translation.width), y: Double(value.translation.height))
                if axis == .vertical {
                    closeOffset = CGFloat(intent.dismissalOffset(y: Double(value.translation.height)))
                    return
                }
                guard axis == .horizontal, !player.loading, phase == .idle || phase == .dragging else { return }
                if context == nil {
                    guard let current = livePage else { return }
                    context = DragContext(current: current,
                        previous: player.swipePrevious.map { Page(id: $0.id, track: player.previewTrack($0), replaced: nil) },
                        next: player.swipeNext.map { Page(id: $0.id, track: player.previewTrack($0), replaced: nil) })
                    phase = .dragging; horizontalInteraction = true; changingTrack = true
                }
                guard let context = context else { return }
                var transaction = Transaction(); transaction.disablesAnimations = true
                withTransaction(transaction) {
                    offset = CGFloat(PlayerSwipe.offset(x: Double(value.translation.width), width: Double(size + gap),
                        hasPrevious: context.previous != nil, hasNext: context.next != nil))
                }
            }
            .onEnded { value in
                defer { intent = PlayerCoverDrag(); rejectedUntilRelease = false }
                if intent.axis == .vertical {
                    let shouldClose = intent.shouldDismiss(x: Double(value.translation.width), y: Double(value.translation.height), predictedY: Double(value.predictedEndTranslation.height))
                    restoreVerticalOffset()
                    if shouldClose { collapse() }
                    return
                }
                guard intent.axis == .horizontal, phase == .dragging, let context = context else { return }
                guard let direction = PlayerSwipe.destination(x: Double(value.translation.width), y: Double(value.translation.height),
                    predictedX: Double(value.predictedEndTranslation.width), width: Double(size),
                    hasPrevious: context.previous != nil, hasNext: context.next != nil),
                      let target = direction == .next ? context.next : context.previous else { returnToCenter(); return }
                finish(direction: direction, target: target, context: context)
            }
    }

    private func finish(direction: TrackSwipeDirection, target: Page, context: DragContext) {
        phase = .settling; destination = target
        let duration = reduceMotion ? 0.12 : 0.23
        withAnimation(.timingCurve(0.2, 0.75, 0.2, 1, duration: duration)) { offset = (direction == .next ? -1 : 1) * (size + gap) }
        completionTask?.cancel()
        completionTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000)) } catch { return }
            guard self.context?.id == context.id, phase == .settling else { return }
            phase = .waiting; horizontalInteraction = false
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

    private func restoreVerticalOffset() {
        guard closeOffset != 0 else { return }
        withAnimation(reduceMotion ? .easeOut(duration: 0.12) : .spring(response: 0.34, dampingFraction: 0.85)) { closeOffset = 0 }
    }

    private func accessibleSwitch(_ direction: TrackSwipeDirection) {
        guard let origin = player.currentQueueID, let target = direction == .next ? player.swipeNext : player.swipePrevious else { return }
        reset(); player.swipeTrack(from: origin, to: target.id, direction: direction)
    }

    private func reset() {
        if fingerDown { rejectedUntilRelease = true }
        completionTask?.cancel(); completionTask = nil
        var transaction = Transaction(); transaction.disablesAnimations = true
        withTransaction(transaction) {
            context = nil; destination = nil; phase = .idle; offset = 0
            intent = PlayerCoverDrag(); horizontalInteraction = false; changingTrack = false; closeOffset = 0
        }
    }
}
