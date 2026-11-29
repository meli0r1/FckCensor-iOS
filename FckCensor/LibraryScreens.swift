import SwiftUI
import CryptoKit

@MainActor
struct TrackLikeButton: View {
    let track: YandexTrack
    @EnvironmentObject var library: LibraryModel
    var body: some View {
        let liked = library.liked.contains { $0.id == track.id }
        Button { Task { if await library.react(track) { AppFeedback.success() } } } label: {
            if library.reactionBusy.contains(track.id) { ProgressView() }
            else { Image(systemName: liked ? "heart.fill" : "heart").foregroundStyle(liked ? Color.red : .secondary) }
        }.disabled(!library.connected || library.accountID == nil || library.syncing || library.reactionBusy.contains(track.id))
            .scaleEffect(liked ? 1.08 : 1).animation(.spring(response: 0.3, dampingFraction: 0.7), value: liked)
            .buttonStyle(PlayerPressStyle())
            .accessibilityLabel(liked ? "Убрать из Мне нравится в Яндексе" : "Добавить в Мне нравится в Яндексе")
    }
}

@MainActor
struct TrackVersionMenu: View {
    let track: YandexTrack
    @EnvironmentObject var library: LibraryModel
    @EnvironmentObject var player: AudioPlayer
    @EnvironmentObject var offline: OfflineModel
    var body: some View {
        Menu {
            version("Автоматически", .automatic)
            version("Оригинал Яндекса", .original)
            if library.replacement(for: track) != nil || offline.records.contains(where: { $0.track.id == track.id && $0.replacement }) {
                version("Без цензуры", .replacement)
            }
        } label: { Label("Версия трека", systemImage: "arrow.triangle.2.circlepath") }
    }
    private func version(_ title: String, _ value: TrackVersion) -> some View {
        Button {
            library.setVersion(value, for: track.id); player.versionChanged(for: track.id)
        } label: { if library.version(for: track.id) == value { Label(title, systemImage: "checkmark") } else { Text(title) } }
    }
}

@MainActor
struct QueueScreen: View {
    @EnvironmentObject var player: AudioPlayer
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Toggle(isOn: $player.autoContinue) { Label("Продолжать музыкой по вкусу", systemImage: "infinity") }
                } footer: { Text("Когда очередь закончится, включится волна по последнему треку. Повтор и таймер сна имеют приоритет.") }
                if let current = player.order.current {
                    Section("Сейчас играет") { row(current).foregroundStyle(.red) }
                }
                Section {
                    ForEach(player.order.upcoming) { item in Button { player.playQueueItem(item) } label: { row(item) }.buttonStyle(.plain) }
                        .onMove { player.moveQueue(from: $0, to: $1) }
                        .onDelete { offsets in
                            let items = player.order.upcoming
                            player.removeQueue(Set(offsets.compactMap { items.indices.contains($0) ? items[$0].id : nil }))
                        }
                    if player.order.upcoming.isEmpty { Text("Следующих треков пока нет").foregroundStyle(.secondary) }
                } header: { Text("Далее") } footer: { Text("Меняй порядок или удаляй треки. Добавить песню можно через «…» → «Играть следующим».") }
            }.navigationTitle("Очередь")
                .toolbar {
                    ToolbarItem(placement: .navigationBarLeading) { EditButton() }
                    ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } }
                }
        }
    }
    private func row(_ item: QueueItem) -> some View {
        HStack(spacing: 12) {
            Artwork(url: item.track.cover, size: 44)
            VStack(alignment: .leading, spacing: 4) { Text(item.track.title).lineLimit(1); Text(item.track.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
        }
    }
}

@MainActor
struct PlaylistScreen: View {
    let playlist: MusicPlaylist
    @EnvironmentObject var library: LibraryModel
    @EnvironmentObject var player: AudioPlayer
    @EnvironmentObject var offline: OfflineModel
    @State private var tracks: [YandexTrack] = []
    @State private var busy = false
    @State private var error: String?
    private var cache: URL? {
        let hash = SHA256.hash(data: Data(playlist.id.utf8)).map { String(format: "%02x", $0) }.joined()
        return library.userFile("playlist-" + hash + ".json")
    }
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                HStack { Spacer(); Artwork(url: playlist.cover, size: 200); Spacer() }
                Text(playlist.title).font(.title.bold())
                Text("\(tracks.isEmpty ? playlist.count : tracks.count) треков").foregroundStyle(.secondary)
                HStack {
                    if let first = tracks.first { Button { player.playLiked(first, tracks: tracks, library: library) } label: { Label("Слушать", systemImage: "play.fill") }.buttonStyle(.borderedProminent) }
                    Button { offline.enqueue(tracks) } label: { Label("Скачать", systemImage: "arrow.down.circle") }.buttonStyle(.bordered).disabled(tracks.isEmpty)
                }
                if busy { ProgressView("Обновляем плейлист…") }
                if let error = error { Text(error).font(.footnote).foregroundStyle(.secondary) }
                ForEach(Array(tracks.enumerated()), id: \.offset) { row in MusicTrackButton(track: row.element, queue: tracks, queueIndex: row.offset) }
            }.padding(20)
        }.navigationTitle("Плейлист").navigationBarTitleDisplayMode(.inline)
            .task(id: library.accountID) {
                if let cache = cache, let data = try? Data(contentsOf: cache) { tracks = (try? JSONDecoder().decode([YandexTrack].self, from: data)) ?? [] }
                await load()
            }.refreshable { await load() }
    }
    private func load() async {
        guard !busy, library.connected else { return }; busy = true; defer { busy = false }
        let account = library.accountID
        do {
            let found = try await AccountAPI.playlistTracks(playlist)
            try Task.checkCancellation(); guard account == library.accountID else { return }
            tracks = found; error = nil
            if let cache = cache { try JSONEncoder().encode(found).write(to: cache, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) }
        } catch { if !Task.isCancelled { self.error = "Не удалось обновить плейлист: \(error.localizedDescription)" } }
    }
}

@MainActor
struct DownloadsScreen: View {
    @EnvironmentObject var offline: OfflineModel
    @EnvironmentObject var library: LibraryModel
    @EnvironmentObject var player: AudioPlayer
    @EnvironmentObject var preferences: AudioPreferences
    var body: some View {
        List {
            Section {
                LabeledContent("Сохранено", value: offline.usage)
                Toggle("Скачивать только по Wi-Fi", isOn: $offline.wifiOnly)
                Picker("Качество новых загрузок", selection: $preferences.downloads) { ForEach(AudioQualityMode.allCases) { mode in Text(mode.title).tag(mode) } }
                Picker("Лимит аудио", selection: $offline.limitMB) { Text("500 МБ").tag(500); Text("1 ГБ").tag(1000); Text("2 ГБ").tag(2000); Text("4 ГБ").tag(4000) }
                if offline.queuedCount > 0 {
                    Text("В очереди загрузки: \(offline.queuedCount)")
                    if offline.transfers.contains(where: { $0.state == .failed || $0.state == .paused }) {
                        Button("Продолжить все") { offline.retry() }
                    }
                    Button("Отменить загрузки", role: .destructive) { offline.cancel() }
                }
            } footer: { Text("iOS может загружать подготовленные треки с заблокированным экраном. Если закрыть приложение смахиванием, открой его снова для продолжения. Возобновление с места обрыва зависит от сервера. Лимит не удаляет сохранённые песни.") }
            if !offline.transfers.isEmpty {
                Section("Скачиваются") {
                    ForEach(offline.transfers) { job in DownloadTransferRow(job: job) }
                }
            }
            Section("Треки без интернета") {
                ForEach(offline.records) { record in
                    let track = offline.displayTrack(record)
                    HStack(spacing: 10) {
                        Button { player.playDownloaded(record, records: offline.records, library: library) } label: {
                            HStack(spacing: 12) {
                                Artwork(url: track.cover, size: 48)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(record.metadata.title).lineLimit(1)
                                    Text(record.replacement ? "Без цензуры · исходный файл" : "Оригинал Яндекса" + (record.requestedQuality.map { " · режим: " + $0.title } ?? "")).font(.caption).foregroundStyle(.secondary)
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }.buttonStyle(.plain)
                        TrackLikeButton(track: track)
                        Button(role: .destructive) { offline.remove(record) } label: { Image(systemName: "trash") }
                            .disabled(player.playing && player.current?.id == record.track.id).accessibilityLabel("Удалить загрузку")
                    }
                }
                if offline.records.isEmpty { Text("Пока нет сохранённых треков. Нажми «Скачать» в меню песни или плейлиста.").foregroundStyle(.secondary) }
            }
        }.navigationTitle("Загрузки")
    }
}

@MainActor
private struct DownloadTransferRow: View {
    let job: BackgroundDownload
    @EnvironmentObject var offline: OfflineModel
    private var subtitle: String {
        switch job.state {
        case .queued: return "В очереди"
        case .preparing: return "Получаем аудиофайл…"
        case .downloading: return "Скачиваем"
        case .waiting: return job.error ?? "Ожидаем сеть"
        case .paused: return "На паузе"
        case .ready: return "Загружено · сохраняем при наличии места"
        case .failed: return job.error ?? "Не удалось скачать"
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Artwork(url: job.track.cover, size: 48)
                VStack(alignment: .leading, spacing: 4) {
                    Text(job.track.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                    Text(job.track.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }.frame(maxWidth: .infinity, alignment: .leading)
                if job.state == .paused || job.state == .failed {
                    Button { offline.retry(job.id) } label: { Image(systemName: job.state == .failed ? "arrow.clockwise" : "play.fill").frame(width: 36, height: 44) }
                        .accessibilityLabel(job.state == .failed ? "Повторить загрузку" : "Продолжить загрузку")
                } else if job.isActive {
                    Button { offline.pause(job.id) } label: { Image(systemName: "pause.fill").frame(width: 36, height: 44) }.accessibilityLabel("Приостановить загрузку")
                }
                Button { offline.cancel(job.id) } label: { Image(systemName: "xmark").font(.caption).frame(width: 28, height: 44).foregroundStyle(.secondary) }.accessibilityLabel("Отменить загрузку \(job.track.title)")
            }.buttonStyle(.borderless)
            if let progress = job.progress {
                ProgressView(value: progress).tint(job.state == .paused ? .gray : .red)
                HStack {
                    Text("\(Int(progress * 100))%")
                    Spacer()
                    Text(ByteCountFormatter.string(fromByteCount: max(0, job.received), countStyle: .file) + " / " + ByteCountFormatter.string(fromByteCount: job.expected, countStyle: .file))
                }.font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
            }
            Text(subtitle).font(.caption).foregroundStyle(job.state == .failed ? Color.orange : Color.secondary).fixedSize(horizontal: false, vertical: true)
        }.padding(.vertical, 6)
    }
}

@MainActor
struct HistoryScreen: View {
    @EnvironmentObject var player: AudioPlayer
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                ForEach(Array(player.history.enumerated()), id: \.element.id) { row in
                    VStack(alignment: .leading, spacing: 5) {
                        MusicTrackButton(track: row.element.track, queue: player.history.map(\.track), queueIndex: row.offset)
                        Text(row.element.played, style: .relative).font(.caption2).foregroundStyle(.secondary)
                    }
                }
                if player.history.isEmpty { Text("Здесь появятся прослушанные треки.").foregroundStyle(.secondary) }
            }.padding(20)
        }.navigationTitle("История")
            .toolbar { Button("Очистить") { player.clearHistory() }.disabled(player.history.isEmpty) }
    }
}

@MainActor
struct SleepTimerMenu: View {
    @EnvironmentObject var player: AudioPlayer
    var body: some View {
        Menu {
            ForEach([15, 30, 45, 60], id: \.self) { minutes in Button("Через \(minutes) минут") { player.setSleepTimer(minutes: minutes) } }
            Button("В конце трека") { player.setSleepTimer(endOfTrack: true) }
            if player.sleepDeadline != nil || player.sleepAtEnd { Button("Выключить таймер", role: .destructive) { player.cancelSleepTimer() } }
        } label: { Image(systemName: "moon.zzz.fill").foregroundStyle(player.sleepDeadline != nil || player.sleepAtEnd ? Color.red : .secondary) }
            .accessibilityLabel("Таймер сна")
    }
}

@MainActor
struct LyricsScreen: View {
    @EnvironmentObject var player: AudioPlayer
    @EnvironmentObject var library: LibraryModel
    @Environment(\.dismiss) private var dismiss
    @State private var document: LyricsDocument?
    @State private var error: String?
    @State private var busy = false
    @State private var original = false
    @State private var following = true
    private var requestID: String { (player.current?.audio.absoluteString ?? "") + (original ? ":plain" : ":timed") }
    private var activeID: Int? { document.flatMap { LyricsParser.activeLine($0.lines, position: player.position) } }
    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 22) {
                        Text(player.current?.title ?? "Текст песни").font(.title.bold())
                        if busy { ProgressView("Загружаем текст…") }
                        if let error = error { Text(error).foregroundStyle(.secondary) }
                        if let document = document {
                            if document.originalForReplacement { Text("Текст оригинала. Он может отличаться от звучащей версии.").font(.footnote).foregroundStyle(.secondary) }
                            if document.lines.contains(where: { $0.time != nil }) { Toggle("Следить за строками", isOn: $following).font(.footnote) }
                            let active = LyricsParser.activeLine(document.lines, position: player.position)
                            ForEach(document.lines) { line in
                                Button {
                                    if let time = line.time { player.seek(time) }
                                } label: {
                                    Text(line.text.isEmpty ? "♪" : line.text).font(.system(size: 27, weight: .bold))
                                        .foregroundStyle(line.id == active || line.time == nil ? Color.white : Color.gray)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }.buttonStyle(.plain).id(line.id)
                            }
                            if let source = document.attribution { Text(source).font(.caption).foregroundStyle(.secondary) }
                        }
                        if player.isReplacement && !original {
                            Button("Открыть текст оригинала без синхронизации") { original = true }
                        }
                    }.padding(24)
                }.onChange(of: activeID) { id in
                    guard following, let id = id else { return }
                    withAnimation(.easeInOut(duration: 0.2)) { proxy.scrollTo(id, anchor: .center) }
                }
            }.navigationTitle("Текст песни").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } } }
        }.task(id: requestID) {
            document = nil; error = nil; busy = true
            guard let track = player.current else { busy = false; return }
            do { let found = try await LyricsService.load(track, replaced: player.isReplacement, original: original, library: library); try Task.checkCancellation(); document = found; busy = false }
            catch { if !Task.isCancelled { self.error = error.localizedDescription; busy = false } }
        }.onChange(of: player.current?.id) { _ in original = false }
    }
}
