import SwiftUI
import UIKit

@MainActor
struct MainView: View {
    @EnvironmentObject var library: LibraryModel
    @EnvironmentObject var player: AudioPlayer
    @EnvironmentObject var offline: OfflineModel
    @EnvironmentObject var preferences: AudioPreferences
    @EnvironmentObject var equalizer: EqualizerModel
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var playerMorph
    @FocusState private var searchFocused: Bool
    @State private var playerTransitioning = false
    @State private var playerTransitionTask: Task<Void, Never>?
    @State private var searchAttempt = UUID()
    @StateObject private var wave = WaveModel()
    @State private var tab = 0
    @State private var showAccount = false
    @State private var showPlayer = false
    @State private var showWaveSettings = false
    @State private var showQueue = false
    @State private var query = ""
    @State private var results: [YandexTrack] = []
    @State private var artists: [MusicArtist] = []
    @State private var searching = false
    @State private var searchError: String?
    @State private var catalogResults: [CensorTrack] = []
    @State private var catalogArtists: [MusicArtist] = []
    private var catalogOnlyResults: [CensorTrack] {
        let remoteIDs = Set(results.map(\.id))
        return catalogResults.filter { !remoteIDs.contains($0.id) }
    }
    private var combinedArtists: [MusicArtist] {
        CatalogSearch.mergedArtists(remote: artists, local: catalogArtists, query: query)
    }
    private let timer = Timer.publish(every: 60, on: .main, in: .common).autoconnect()

    var body: some View {
        let errorText = player.message ?? library.message ?? offline.message ?? ""
        ZStack {
            navigation.accessibilityHidden(showPlayer).allowsHitTesting(!showPlayer)
            if showPlayer {
                NowPlayingView(morphNamespace: playerMorph, transitioning: playerTransitioning, closePlayer: { setPlayerExpanded(false) })
                    .zIndex(2).transition(reduceMotion ? .opacity : .identity)
            }
        }
        .sheet(isPresented: $showAccount) { AccountView() }
        .sheet(isPresented: $showWaveSettings) { WaveSettingsView(model: wave) }
        .sheet(isPresented: $showQueue) { QueueScreen() }
        .alert("Не удалось выполнить действие", isPresented: Binding(get: { library.message != nil || player.message != nil || offline.message != nil }, set: { if !$0 { library.message = nil; player.message = nil; offline.message = nil } })) {
            Button("Скопировать ошибку") { UIPasteboard.general.string = errorText }
            Button("Понятно", role: .cancel) { library.message = nil; player.message = nil; offline.message = nil }
        } message: { Text(errorText) }
        .task {
            BackgroundDownloads.shared.setForeground(scenePhase == .active)
            equalizer.bind(accountDirectory: library.userDirectory)
            offline.bind(library, preferences: preferences); player.bind(library: library, offline: offline, preferences: preferences, equalizer: equalizer)
            await library.refresh(force: false)
            if library.connected { await library.sync(force: false); await wave.loadStations() }
        }
        .onReceive(timer) { _ in if scenePhase == .active { Task { await library.refresh(force: false); if library.connected { await library.sync(force: false) } } } }
        .onChange(of: scenePhase) { phase in
            player.noteApplicationPhase(phase == .active ? "active" : phase == .background ? "background" : "inactive")
            BackgroundDownloads.shared.setForeground(phase == .active)
            if phase == .active { offline.bind(library, preferences: preferences) }
            if phase == .active { Task { await library.refresh(force: false); if library.connected { await library.sync(force: false) } } }
            else if phase == .background { player.saveSession(); equalizer.flush() }
        }
        .onChange(of: library.connected) { connected in if connected { Task { await wave.loadStations() } } }
        .onChange(of: tab) { selected in
            if selected == 1, library.connected { Task { await library.loadPlaylists(force: true) } }
        }
        .onChange(of: library.accountID) { _ in query = ""; results = []; artists = []; searchError = nil; equalizer.bind(accountDirectory: library.userDirectory); offline.bind(library, preferences: preferences); player.bind(library: library, offline: offline, preferences: preferences, equalizer: equalizer) }
        .onChange(of: preferences.effectiveStreaming) { _ in player.qualityChanged() }
        .onChange(of: library.updated) { _ in updateCatalogSearch() }
    }

    private var navigation: some View {
        NavigationStack {
            GeometryReader { viewport in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 22) {
                        if tab == 0 { home(viewportHeight: viewport.size.height) }
                        else if tab == 1 { collection }
                        else { search }
                    }.padding(.horizontal, 20).padding(.top, 10).padding(.bottom, 20)
                }.coordinateSpace(name: "mainScrollViewport").background(Color.black)
            }
                .navigationTitle(tab == 0 ? "Моя волна" : tab == 1 ? "Коллекция" : "Поиск")
                .toolbar {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button { showQueue = true } label: { Image(systemName: "list.bullet") }.disabled(player.order.items.isEmpty).accessibilityLabel("Очередь воспроизведения")
                    }
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button { showAccount = true } label: { Image(systemName: "person.crop.circle").font(.title2) }.accessibilityLabel("Аккаунт и настройки")
                    }
                }
                .refreshable {
                    await refreshVisibleContent()
                }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                MiniPlayerView(morphNamespace: playerMorph, expanded: showPlayer, transitioning: playerTransitioning) { setPlayerExpanded(true) }
                HStack(spacing: 0) {
                    navigationButton(0, "Волна", "waveform")
                    navigationButton(1, "Коллекция", "square.stack.fill")
                    navigationButton(2, "Поиск", "magnifyingglass")
                }.padding(.top, 10).padding(.bottom, 4).background(.ultraThinMaterial)
            }
        }
    }
    private func refreshVisibleContent() async {
        let refreshStations = tab == 0 && library.connected
        async let catalog: Void = library.refresh(force: true)
        async let account: Void = refreshAccount()
        async let stations: Void = refreshWaveStations(ifNeeded: refreshStations)
        _ = await (catalog, account, stations)
    }
    private func refreshAccount() async {
        if library.connected { await library.sync(force: true) }
    }
    private func refreshWaveStations(ifNeeded: Bool) async {
        if ifNeeded { await wave.loadStations() }
    }
    private func setPlayerExpanded(_ expanded: Bool) {
        guard showPlayer != expanded else { return }
        searchFocused = false; AppFeedback.tap()
        playerTransitionTask?.cancel(); playerTransitioning = true
        withAnimation(reduceMotion ? .easeOut(duration: 0.12) : .spring(response: 0.48, dampingFraction: 0.88)) { showPlayer = expanded }
        playerTransitionTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: reduceMotion ? 150_000_000 : 550_000_000) } catch { return }
            playerTransitioning = false
        }
    }

    private func home(viewportHeight: CGFloat) -> some View {
        Group {
            WaveHero(title: wave.selected.title, playing: player.waveTitle == wave.selected.title && player.playing,
                busy: wave.starting, animated: scenePhase == .active && !reduceMotion && !showPlayer && !showAccount && !showWaveSettings && !showQueue,
                viewportHeight: viewportHeight, playbackActive: player.playing, player: player,
                play: {
                    if player.waveTitle == wave.selected.title && player.current != nil { player.toggle() }
                    else { Task { await wave.start(player: player, library: library) } }
                }, settings: { showWaveSettings = true })
            if let notice = library.catalogNotice {
                Label(notice, systemImage: "info.circle").font(.footnote).foregroundStyle(.secondary)
            }
            if !library.connected { connectCard }
            else {
                sectionTitle("Под настроение")
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        moodChip("Любое", "all", "sparkles")
                        moodChip("Бодрое", "active", "bolt.fill")
                        moodChip("Весёлое", "fun", "sun.max.fill")
                        moodChip("Спокойное", "calm", "leaf.fill")
                        moodChip("Грустное", "sad", "cloud.rain.fill")
                    }
                }
                let activities = WaveStation.activities(in: wave.stations)
                if !activities.isEmpty {
                    sectionTitle("Для твоих дел")
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
                        ForEach(activities) { station in stationCard(station) }
                    }
                }
                let moods = wave.stations.filter { $0.isMood && !$0.isActivity }
                if !moods.isEmpty {
                    sectionTitle("Ещё настроения")
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 12) { ForEach(moods) { station in stationCard(station).frame(width: 175) } }
                    }
                }
                if wave.loadingStations { ProgressView("Загружаем сценарии…").font(.footnote) }
                if let notice = wave.notice {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(notice).font(.footnote).foregroundStyle(.secondary)
                        Button("Повторить загрузку сценариев") { Task { await wave.loadStations() } }
                    }
                }
                Button { tab = 1 } label: {
                    HStack(spacing: 16) {
                        Image(systemName: "heart.fill").font(.title).foregroundStyle(.red).frame(width: 60, height: 60).background(.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 16))
                        VStack(alignment: .leading, spacing: 6) { Text("Мне нравится").font(.headline); Text("\(library.liked.count) треков из твоего аккаунта").font(.caption).foregroundStyle(.secondary) }
                        Spacer(); Image(systemName: "chevron.right").foregroundStyle(.secondary)
                    }.padding(16).background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 22))
                }.buttonStyle(.plain)
                if let notice = player.waveNotice { Text(notice).font(.footnote).foregroundStyle(.secondary) }
                Text("Подбор учитывает твой аккаунт. Доступные версии без цензуры включаются автоматически.").font(.footnote).foregroundStyle(.secondary)
            }
        }
    }
    private var collection: some View {
        Group {
            if library.connected {
                HStack {
                    NavigationLink { DownloadsScreen() } label: { Label("Загрузки", systemImage: "arrow.down.circle.fill").frame(maxWidth: .infinity) }
                    NavigationLink { HistoryScreen() } label: { Label("История", systemImage: "clock").frame(maxWidth: .infinity) }
                }.buttonStyle(.bordered)
                if library.playlistsLoading { ProgressView("Обновляем плейлисты…").font(.footnote) }
                if !library.playlists.isEmpty {
                    sectionTitle("Твои плейлисты")
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(alignment: .top, spacing: 14) {
                            ForEach(library.playlists) { playlist in
                                NavigationLink { PlaylistScreen(playlist: playlist) } label: {
                                    VStack(alignment: .leading, spacing: 8) {
                                        Artwork(url: playlist.cover, size: 140)
                                        Text(playlist.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                                        Text("\(playlist.count) треков").font(.caption).foregroundStyle(.secondary)
                                    }.frame(width: 140, alignment: .leading)
                                }.buttonStyle(.plain)
                            }
                        }
                    }
                }
                if let notice = library.playlistNotice {
                    Text(notice).font(.footnote).foregroundStyle(.secondary)
                    Button("Обновить плейлисты") { Task { await library.loadPlaylists() } }
                }
            }
            HStack(spacing: 16) {
                Image(systemName: "heart.fill").font(.system(size: 42)).foregroundStyle(.white)
                    .frame(width: 90, height: 90).background(LinearGradient(colors: [.red, .purple], startPoint: .topLeading, endPoint: .bottomTrailing), in: RoundedRectangle(cornerRadius: 24))
                VStack(alignment: .leading, spacing: 8) { Text("Мне нравится").font(.title2.bold()); Text("\(library.liked.count) треков").foregroundStyle(.secondary) }
                Spacer()
            }
            if !library.connected { connectCard }
            else {
                HStack {
                    if let first = library.liked.first {
                        Button { player.playLiked(first, tracks: library.liked, library: library) } label: { Label("Слушать", systemImage: "play.fill").frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent).controlSize(.large)
                    }
                    Button { Task { await library.sync() } } label: { if library.syncing { ProgressView() } else { Image(systemName: "arrow.clockwise").font(.title3) } }.disabled(library.syncing).accessibilityLabel("Обновить коллекцию")
                    BatchDownloadButton(tracks: library.liked).accessibilityLabel("Скачать Мне нравится")
                }
                if library.liked.isEmpty && !library.syncing { Text("Коллекция пока пустая. Обнови её после подключения аккаунта.").foregroundStyle(.secondary) }
                ForEach(library.liked) { track in MusicTrackButton(track: track, queue: library.liked) }
            }
        }
    }
    private var search: some View {
        Group {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Трек или исполнитель", text: $query).autocorrectionDisabled().submitLabel(.search)
                    .focused($searchFocused).onSubmit { library.rememberSearch(query); searchFocused = false }
                if !query.isEmpty { Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }.accessibilityLabel("Очистить поиск") }
            }.padding(14).background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
            if !library.connected { connectCard }
            else if query.trimmingCharacters(in: .whitespacesAndNewlines).count < 2 {
                if !library.recentSearches.isEmpty {
                    HStack {
                        sectionTitle("Недавно искали"); Spacer()
                        Button("Очистить") { library.clearSearches() }.font(.caption)
                    }
                    ForEach(library.recentSearches, id: \.self) { recent in
                        HStack {
                            Button { query = recent; library.rememberSearch(recent); searchFocused = false; AppFeedback.tap() } label: {
                                Label(recent, systemImage: "clock").lineLimit(1).frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 8)
                            }.buttonStyle(.plain)
                            Button { library.removeSearch(recent) } label: { Image(systemName: "xmark").font(.caption).padding(10).foregroundStyle(.secondary) }.accessibilityLabel("Удалить запрос \(recent)")
                        }
                    }
                }
                Text("Ищи музыку в Яндексе и базе замен. Здесь находятся и песни, удалённые из каталога Яндекса.").foregroundStyle(.secondary)
            }
            if searching {
                if catalogResults.isEmpty && combinedArtists.isEmpty { SearchPlaceholders() }
                else { ProgressView("Дополняем результатами Яндекса…").font(.footnote) }
            }
            if let searchError = searchError {
                VStack(alignment: .leading, spacing: 12) {
                    Label(searchError, systemImage: "wifi.exclamationmark").font(.subheadline).foregroundStyle(.secondary)
                    Button("Повторить поиск") { searchAttempt = UUID() }.buttonStyle(.bordered)
                }
            }
            if !combinedArtists.isEmpty { sectionTitle("Исполнители") }
            ForEach(combinedArtists) { artist in
                NavigationLink { ArtistScreen(reference: ArtistReference(id: artist.id, name: artist.name)) } label: {
                    HStack(spacing: 14) {
                        Artwork(url: artist.cover, size: 64).clipShape(Circle())
                        VStack(alignment: .leading, spacing: 5) {
                            Text(artist.name).font(.headline).foregroundStyle(.white)
                            Text(artists.contains(where: { $0.id == artist.id }) ? "Исполнитель" : "Исполнитель · база замен").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(); Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                    }.padding(.vertical, 4).contentShape(Rectangle())
                }.buttonStyle(.plain).simultaneousGesture(TapGesture().onEnded { library.rememberSearch(query); searchFocused = false })
            }
            if !catalogOnlyResults.isEmpty { sectionTitle("Из базы замен") }
            ForEach(catalogOnlyResults) { track in
                CatalogTrackButton(track: track, queue: catalogOnlyResults, onSelect: { library.rememberSearch(query); searchFocused = false })
            }
            if !results.isEmpty { sectionTitle("Треки") }
            ForEach(results) { track in MusicTrackButton(track: track, queue: results, onSelect: { library.rememberSearch(query); searchFocused = false }) }
            if query.trimmingCharacters(in: .whitespacesAndNewlines).count >= 2 && !searching && results.isEmpty && catalogResults.isEmpty && combinedArtists.isEmpty && searchError == nil { Text("По этому запросу ничего не найдено.").foregroundStyle(.secondary) }
        }.task(id: "\(library.accountID ?? ""):\(query):\(searchAttempt)") {
            results = []; artists = []; searchError = nil
            updateCatalogSearch()
            guard library.connected, query.trimmingCharacters(in: .whitespacesAndNewlines).count >= 2 else { searching = false; return }
            searching = true
            do {
                try await Task.sleep(nanoseconds: 350_000_000)
                let found = try await MusicAPI.search(query)
                try Task.checkCancellation(); artists = found.artists; results = found.tracks; searching = false
            } catch {
                if !Task.isCancelled {
                    if let network = error as? URLError, [.notConnectedToInternet, .cannotFindHost, .dnsLookupFailed, .timedOut, .networkConnectionLost].contains(network.code) {
                        searchError = "Не удалось связаться с Яндекс Музыкой. Проверь сеть и повтори поиск."
                    } else { searchError = error.localizedDescription }
                    if !catalogResults.isEmpty || !combinedArtists.isEmpty {
                        searchError = "Яндекс не ответил. Результаты из базы замен доступны.\n\n" + (searchError ?? "")
                    }
                    searching = false
                }
            }
        }
    }
    private func updateCatalogSearch() {
        guard query.trimmingCharacters(in: .whitespacesAndNewlines).count >= 2 else { catalogResults = []; catalogArtists = []; return }
        catalogResults = CatalogSearch.tracks(query: query, catalog: library.catalog)
        catalogArtists = CatalogSearch.artists(query: query, catalog: library.catalog)
    }
    private var connectCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Твоя музыка — здесь").font(.title3.bold())
            Text("Подключи аккаунт Яндекс Музыки, чтобы слушать коллекцию, искать треки и включать Мою волну.").foregroundStyle(.secondary)
            Button("Подключить аккаунт") { showAccount = true }.buttonStyle(.borderedProminent)
        }.padding(20).frame(maxWidth: .infinity, alignment: .leading).background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 22))
    }
    private func navigationButton(_ index: Int, _ title: String, _ icon: String) -> some View {
        Button { if tab != index { AppFeedback.tap() }; searchFocused = false; tab = index } label: { VStack(spacing: 5) { Image(systemName: icon).font(.system(size: 21, weight: .semibold)); Text(title).font(.caption2.weight(.medium)) }.frame(maxWidth: .infinity).foregroundStyle(tab == index ? Color.white : Color.gray) }.buttonStyle(PlayerPressStyle())
    }
    private func sectionTitle(_ title: String) -> some View { Text(title).font(.title2.bold()) }
    private func moodChip(_ title: String, _ value: String, _ icon: String) -> some View {
        Button {
            wave.mood = value; wave.changedSettings()
            Task { await wave.start(player: player, library: library, station: .personal, applySettings: true) }
        } label: { Label(title, systemImage: icon).font(.subheadline.weight(.medium)).padding(.horizontal, 15).padding(.vertical, 12).background(wave.mood == value ? Color.red.opacity(0.25) : Color.white.opacity(0.07), in: Capsule()) }.buttonStyle(.plain).disabled(wave.starting)
    }
    private func stationCard(_ station: WaveStation) -> some View {
        Button { Task { await wave.start(player: player, library: library, station: station) } } label: {
            VStack(alignment: .leading, spacing: 20) { Image(systemName: station.isActivity ? "figure.walk" : "waveform").font(.title2); Text(station.title).font(.headline).lineLimit(2) }
                .padding(18).frame(maxWidth: .infinity, minHeight: 125, alignment: .leading)
                .background(LinearGradient(colors: [.purple.opacity(0.35), .red.opacity(0.15)], startPoint: .topLeading, endPoint: .bottomTrailing), in: RoundedRectangle(cornerRadius: 22))
        }.buttonStyle(.plain).disabled(wave.starting)
    }
}

private struct SearchPlaceholders: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            ProgressView("Ищем в Яндекс Музыке…").font(.footnote)
            ForEach(0..<4, id: \.self) { _ in
                HStack(spacing: 14) {
                    RoundedRectangle(cornerRadius: 12).fill(.white.opacity(0.08)).frame(width: 58, height: 58)
                    VStack(alignment: .leading, spacing: 10) {
                        RoundedRectangle(cornerRadius: 4).fill(.white.opacity(0.1)).frame(maxWidth: 210).frame(height: 12)
                        RoundedRectangle(cornerRadius: 4).fill(.white.opacity(0.06)).frame(width: 125, height: 9)
                    }
                    Spacer()
                }
            }.accessibilityHidden(true)
        }
    }
}

@MainActor
private struct WaveHero: View {
    let title: String
    let playing: Bool
    let busy: Bool
    let animated: Bool
    let viewportHeight: CGFloat
    let playbackActive: Bool
    let player: AudioPlayer
    let play: () -> Void
    let settings: () -> Void

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.16, green: 0.07, blue: 0.26), Color(red: 0.08, green: 0.06, blue: 0.15), .black], startPoint: .topLeading, endPoint: .bottomTrailing)
            WaveReactiveArtwork(enabled: animated && playbackActive, viewportHeight: viewportHeight,
                readLevels: { player.audioReactiveLevels })
                .padding(.bottom, 40).accessibilityHidden(true).allowsHitTesting(false)
            VStack(alignment: .leading, spacing: 14) {
                HStack { Label("F_CKCENSOR", systemImage: "sparkles").font(.caption.weight(.bold)).tracking(2); Spacer(); Button(action: settings) { Image(systemName: "slider.horizontal.3").padding(10).background(.white.opacity(0.1), in: Circle()) }.accessibilityLabel("Настроить волну") }
                Spacer()
                Text(title).font(.system(size: 34, weight: .bold, design: .rounded)).lineLimit(2)
                HStack {
                    Text("Твоя музыка. Без цензуры.").font(.subheadline).foregroundStyle(.white.opacity(0.7))
                    Spacer()
                    Button(action: play) { Group { if busy { ProgressView().tint(.black) } else { Image(systemName: playing ? "pause.fill" : "play.fill").font(.title2).foregroundStyle(.black) } }.frame(width: 58, height: 58).background(.white, in: Circle()) }.disabled(busy).accessibilityLabel(playing ? "Приостановить волну" : "Включить волну")
                }
            }.padding(22)
        }.frame(height: 330).clipShape(RoundedRectangle(cornerRadius: 28))
    }
}

@MainActor
private struct WaveSettingsView: View {
    @ObservedObject var model: WaveModel
    @EnvironmentObject var player: AudioPlayer
    @EnvironmentObject var library: LibraryModel
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            Form {
                Section("Моя волна") {
                    Picker("Настроение", selection: $model.mood) { Text("Любое").tag("all"); Text("Бодрое").tag("active"); Text("Весёлое").tag("fun"); Text("Спокойное").tag("calm"); Text("Грустное").tag("sad") }
                    Picker("Музыка", selection: $model.diversity) { Text("По вкусу").tag("default"); Text("Любимая").tag("favorite"); Text("Незнакомая").tag("discover"); Text("Популярная").tag("popular") }
                    Picker("Язык", selection: $model.language) { Text("Любой").tag("any"); Text("Русский").tag("russian"); Text("Иностранный").tag("not-russian") }
                }
                Section {
                    Button("Применить и включить") {
                        model.changedSettings(); dismiss()
                        Task { await model.start(player: player, library: library, station: .personal, applySettings: true) }
                    }.disabled(!library.connected || model.starting)
                } footer: { Text("Настройки применяются к Моей волне твоего аккаунта Яндекса. Занятия выбираются отдельно на главном экране.") }
            }.navigationTitle("Настроить волну").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } } }
        }
    }
}
