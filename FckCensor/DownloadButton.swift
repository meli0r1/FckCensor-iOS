import SwiftUI

@MainActor
struct TrackDownloadButton: View {
    let track: YandexTrack
    var forceReplacement = false
    @EnvironmentObject private var library: LibraryModel
    @EnvironmentObject private var offline: OfflineModel
    @EnvironmentObject private var preferences: AudioPreferences

    private var presentation: DownloadPresentation {
        // Reading the preferences also refreshes this view when requested quality changes.
        let _ = preferences.downloads
        let _ = preferences.connection
        return offline.downloadPresentation(for: track, forceReplacement: forceReplacement)
    }
    var body: some View {
        let state = presentation
        Button {
            if forceReplacement { library.setVersion(.replacement, for: track.id) }
            offline.enqueue([track])
        } label: {
            DownloadProgressGlyph(presentation: state).frame(width: 32, height: 32)
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }.buttonStyle(.borderless)
            .disabled(!library.connected || state.phase.busy || state.phase == .ready)
            .accessibilityLabel(actionLabel(state) + ": " + track.title)
            .accessibilityValue(state.caption)
            .contextMenu {
                if let id = state.transferID {
                    if state.phase.busy && state.phase != .saving { Button("Приостановить загрузку") { offline.pause(id) } }
                    if state.phase == .paused || state.phase == .failed { Button("Продолжить загрузку") { offline.retry(id) } }
                    if state.phase != .ready { Button("Отменить загрузку", role: .destructive) { offline.cancel(id) } }
                }
            }
    }
    private func actionLabel(_ state: DownloadPresentation) -> String {
        switch state.phase {
        case .ready: return "Скачано"
        case .failed: return "Повторить загрузку"
        case .paused: return "Продолжить загрузку"
        case .idle: return "Скачать трек"
        default: return "Загрузка трека"
        }
    }
}

@MainActor
struct BatchDownloadButton: View {
    let tracks: [YandexTrack]
    var title: String? = nil
    @EnvironmentObject private var library: LibraryModel
    @EnvironmentObject private var offline: OfflineModel
    @EnvironmentObject private var preferences: AudioPreferences

    private var presentation: DownloadPresentation {
        let _ = preferences.downloads
        let _ = preferences.connection
        return offline.downloadPresentation(for: tracks)
    }
    var body: some View {
        let state = presentation
        Button { offline.enqueue(tracks) } label: {
            HStack(spacing: 8) {
                DownloadProgressGlyph(presentation: state).frame(width: 28, height: 28)
                if let title = title {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(displayTitle(title, state: state))
                        if state.totalCount > 1 && (state.phase != .idle || state.savedCount > 0) {
                            Text("Сохранено \(state.savedCount) из \(state.totalCount)").font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
            }.frame(minWidth: 32, minHeight: 34).contentShape(Rectangle())
        }.disabled(tracks.isEmpty || !library.connected || state.phase.busy || state.phase == .ready)
            .accessibilityLabel(state.phase == .ready ? "Все треки скачаны" : "Скачать треки")
            .accessibilityValue(state.totalCount > 1 ? "Сохранено \(state.savedCount) из \(state.totalCount). \(state.caption)" : state.caption)
    }
    private func displayTitle(_ initial: String, state: DownloadPresentation) -> String {
        switch state.phase {
        case .idle: return initial
        case .preparing: return "Подготовка…"
        case .downloading: return "Скачивается…"
        case .waiting: return "Ожидаем…"
        case .paused: return "Продолжить"
        case .saving: return "Сохраняем…"
        case .ready: return "Скачано"
        case .failed: return "Повторить"
        }
    }
}

private struct DownloadProgressGlyph: View {
    let presentation: DownloadPresentation
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    private var indeterminate: Bool { presentation.phase.busy && presentation.progress == nil }
    private var symbol: String {
        switch presentation.phase {
        case .ready: return "checkmark"
        case .failed: return "arrow.clockwise"
        case .paused: return "play.fill"
        case .waiting: return "clock"
        case .saving: return "ellipsis"
        default: return "arrow.down"
        }
    }
    var body: some View {
        ZStack {
            Circle().stroke(Color.primary.opacity(0.18), lineWidth: 2)
            if let progress = presentation.progress {
                Circle().trim(from: 0, to: CGFloat(min(1, max(0, progress))))
                    .stroke(Color.red, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(reduceMotion ? nil : .linear(duration: 0.25), value: progress)
            } else if indeterminate {
                TimelineView(.animation(minimumInterval: 1.0 / 24, paused: reduceMotion || scenePhase != .active)) { timeline in
                    let angle = reduceMotion ? -90 : timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.2) / 1.2 * 360 - 90
                    Circle().trim(from: 0, to: 0.24)
                        .stroke(Color.red, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                        .rotationEffect(.degrees(angle))
                }
            }
            Image(systemName: symbol).font(.system(size: 13, weight: .semibold))
                .foregroundStyle(presentation.phase == .idle ? Color.primary : Color.red)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: presentation.phase)
        }.padding(2).accessibilityHidden(true)
    }
}
