import SwiftUI

struct ArtistReference: Identifiable {
    let id: String
    let name: String
    var remoteID: String? { !id.isEmpty && id.utf8.allSatisfy({ (48...57).contains($0) }) ? id : nil }
}
struct MusicAlbum: Identifiable, Sendable {
    let id: String
    let title: String
    let artist: String
    let artistID: String?
    let cover: URL?
    let year: Int?
    static func parse(_ object: [String: Any]) -> MusicAlbum? {
        guard let id = CatalogParser.identifier(object["id"]) else { return nil }
        let artists = object["artists"] as? [[String: Any]] ?? []
        return MusicAlbum(id: id, title: object["title"] as? String ?? "Альбом", artist: artists.compactMap { $0["name"] as? String }.joined(separator: ", "),
            artistID: CatalogParser.identifier(artists.first?["id"]), cover: MediaAddress.https((object["coverUri"] as? String ?? "").replacingOccurrences(of: "%%", with: "400x400")), year: object["year"] as? Int)
    }
}
struct ArtistDetails: Sendable { let name: String; let cover: URL?; let tracks: [YandexTrack] }

@MainActor
enum ArtistAPI {
    static func reference(track: String, knownID: String?, name: String, catalog: [CensorTrack] = []) async throws -> ArtistReference {
        if let knownID = knownID, !knownID.isEmpty { return ArtistReference(id: knownID, name: name) }
        // Restored songs may have no corresponding track or artist on Yandex anymore.
        // Resolve a known catalog artist locally before making a request for a removed song.
        let firstName = name.components(separatedBy: ", ").first ?? name
        if let local = CatalogSearch.artists(query: firstName, catalog: catalog).first(where: {
            CatalogSearch.normalized($0.name) == CatalogSearch.normalized(firstName)
        }) { return ArtistReference(id: local.id, name: local.name) }
        let data = try await MusicAPI.data("tracks", query: [URLQueryItem(name: "track-ids", value: track)])
        guard let tracks = try MusicAPI.result(data) as? [[String: Any]], let object = tracks.first,
              let artist = (object["artists"] as? [[String: Any]])?.first,
              let id = CatalogParser.identifier(artist["id"]) else { throw PlaybackFailure(detail: "Для этого трека не удалось найти страницу исполнителя.") }
        return ArtistReference(id: id, name: artist["name"] as? String ?? name)
    }
    static func details(_ id: String) async throws -> ArtistDetails {
        let data = try await MusicAPI.data("artists/\(id)/brief-info")
        guard let result = try MusicAPI.result(data) as? [String: Any], let artist = result["artist"] as? [String: Any] else { throw YandexError.malformed }
        let cover = artist["cover"] as? [String: Any] ?? [:]
        return ArtistDetails(name: artist["name"] as? String ?? "Исполнитель", cover: MediaAddress.https((cover["uri"] as? String ?? "").replacingOccurrences(of: "%%", with: "1000x1000")),
            tracks: (result["popularTracks"] as? [[String: Any]] ?? []).compactMap(YandexTrack.parse))
    }
    static func albums(_ id: String, page: Int) async throws -> (albums: [MusicAlbum], more: Bool) {
        let data = try await MusicAPI.data("artists/\(id)/direct-albums", query: [URLQueryItem(name: "page", value: String(page)), URLQueryItem(name: "page-size", value: "20"), URLQueryItem(name: "sort-by", value: "year")])
        guard let result = try MusicAPI.result(data) as? [String: Any], let values = result["albums"] as? [[String: Any]] else { throw YandexError.malformed }
        let pager = result["pager"] as? [String: Any] ?? [:]
        let more = (pager["total"] as? Int).map { (page + 1) * 20 < $0 } ?? (values.count == 20)
        return (values.compactMap(MusicAlbum.parse), more)
    }
    static func album(_ id: String) async throws -> (album: MusicAlbum, tracks: [YandexTrack]) {
        let data = try await MusicAPI.data("albums/\(id)/with-tracks")
        guard let result = try MusicAPI.result(data) as? [String: Any], let album = MusicAlbum.parse(result) else { throw YandexError.malformed }
        let volumes = result["volumes"] as? [[[String: Any]]] ?? []
        let tracks = volumes.flatMap { $0 }.compactMap { value -> YandexTrack? in
            guard var track = YandexTrack.parse(value) else { return nil }
            track.albumID = id
            if track.artistID == nil { track.artistID = album.artistID }
            if track.cover == nil { track.cover = album.cover }
            return track
        }
        return (album, tracks)
    }
}

@MainActor
struct ArtistButton: View {
    let trackID: String
    let artistID: String?
    let name: String
    @EnvironmentObject var library: LibraryModel
    @State private var reference: ArtistReference?
    @State private var busy = false
    @State private var error: String?
    var body: some View {
        Button {
            busy = true
            Task {
                defer { busy = false }
                do { reference = try await ArtistAPI.reference(track: trackID, knownID: artistID, name: name, catalog: library.catalog) }
                catch { self.error = error.localizedDescription }
            }
        } label: { HStack(spacing: 6) { Text(name); if busy { ProgressView() } else { Image(systemName: "chevron.right").font(.caption) } } }
            .buttonStyle(.plain).disabled(busy)
            .sheet(item: $reference) { reference in NavigationStack { ArtistScreen(reference: reference) } }
            .alert("Исполнитель", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) { Button("Понятно", role: .cancel) {} } message: { Text(error ?? "") }
    }
}

@MainActor
struct ArtistScreen: View {
    let reference: ArtistReference
    @EnvironmentObject var library: LibraryModel
    @EnvironmentObject var player: AudioPlayer
    @Environment(\.dismiss) private var dismiss
    @State private var details: ArtistDetails?
    @State private var albums: [MusicAlbum] = []
    @State private var page = 0
    @State private var more = true
    @State private var busy = false
    @State private var loadingArtist = false
    @State private var error: String?
    @State private var localTracks: [CensorTrack] = []
    @State private var localAlbums: [MusicAlbum] = []
    @State private var requestID = UUID()
    private var visibleAlbums: [MusicAlbum] {
        let existing = Set(albums.map(\.id))
        return (albums + localAlbums.filter { !existing.contains($0.id) }).sorted {
            if ($0.year ?? 0) != ($1.year ?? 0) { return ($0.year ?? 0) > ($1.year ?? 0) }
            if $0.title != $1.title { return $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            return $0.id < $1.id
        }
    }
    private var popularTracks: [YandexTrack] {
        let localIDs = Set(localTracks.map(\.id))
        return (details?.tracks ?? []).filter { !localIDs.contains($0.id) }
    }
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 20) {
                HStack { Spacer(); Artwork(url: details?.cover ?? localTracks.first(where: { $0.cover != nil })?.cover, size: 230); Spacer() }
                Text(details?.name ?? reference.name).font(.largeTitle.bold())
                if let details = details, let remoteID = reference.remoteID {
                    SeedWaveButton(kind: .artist, id: remoteID, name: details.name).buttonStyle(.borderedProminent)
                }
                if !localTracks.isEmpty {
                    HStack {
                        Text("Из базы замен").font(.title2.bold())
                        Spacer()
                        Button { if let first = localTracks.first { AppFeedback.tap(); player.play(first, in: localTracks) } } label: { Image(systemName: "play.circle.fill").font(.title) }.accessibilityLabel("Слушать песни из базы замен")
                    }
                    ForEach(localTracks) { track in CatalogTrackButton(track: track, queue: localTracks) }
                }
                if !popularTracks.isEmpty {
                    Text("Популярные треки").font(.title2.bold())
                    ForEach(popularTracks) { track in MusicTrackButton(track: track, queue: details?.tracks ?? popularTracks) }
                }
                if !visibleAlbums.isEmpty || more && details != nil {
                    Text("Альбомы и синглы").font(.title2.bold())
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading, spacing: 20) {
                        ForEach(visibleAlbums) { album in
                            NavigationLink { AlbumScreen(initial: album) } label: { AlbumTile(album: album) }.buttonStyle(.plain)
                        }
                    }
                    if more && !busy { Button(albums.isEmpty ? "Загрузить альбомы" : "Ещё альбомы") { Task { await loadAlbums() } } }
                }
                if busy || loadingArtist { ProgressView().frame(maxWidth: .infinity) }
                if localTracks.isEmpty && details == nil && !loadingArtist { Text("В базе пока нет песен этого исполнителя.").foregroundStyle(.secondary) }
                if let error = error { Text(error).font(.footnote).foregroundStyle(.secondary) }
            }.padding(20)
        }.navigationTitle(reference.name).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } } }
            .onChange(of: library.updated) { _ in reloadLocalCatalog() }
            .task(id: "\(reference.id):\(library.accountID ?? "")") {
                let run = UUID(); requestID = run
                reloadLocalCatalog()
                details = nil; albums = []; page = 0; more = false; busy = false; error = nil
                guard let remoteID = reference.remoteID, library.connected else { return }
                loadingArtist = true; defer { if requestID == run { loadingArtist = false } }
                do {
                    let found = try await ArtistAPI.details(remoteID)
                    try Task.checkCancellation(); guard requestID == run else { return }; details = found; more = true
                    await loadAlbums()
                } catch {
                    if !Task.isCancelled, requestID == run {
                        self.error = localTracks.isEmpty ? "Сейчас не удалось загрузить страницу исполнителя из Яндекс Музыки." : "Страница Яндекс Музыки недоступна. Песни из базы замен можно слушать здесь."
                    }
                }
            }
    }
    private func loadAlbums() async {
        guard let remoteID = reference.remoteID, library.connected, !busy else { return }
        let run = requestID, account = library.accountID
        busy = true; defer { if requestID == run { busy = false } }
        do {
            let result = try await ArtistAPI.albums(remoteID, page: page)
            try Task.checkCancellation()
            guard requestID == run, library.accountID == account else { return }
            let existing = Set(albums.map(\.id))
            albums += result.albums.filter { !existing.contains($0.id) }
            more = result.more; page += 1
        } catch {
            if !Task.isCancelled, requestID == run, library.accountID == account { more = false; self.error = "Сейчас не удалось загрузить альбомы из Яндекс Музыки." }
        }
    }
    private func reloadLocalCatalog() {
        localTracks = CatalogSearch.tracks(forArtistID: reference.id, name: reference.name, catalog: library.catalog)
        localAlbums = Dictionary(grouping: localTracks.filter { $0.albumID != nil }, by: { $0.albumID! }).compactMap { id, tracks in
            guard let first = tracks.first else { return nil }
            return MusicAlbum(id: id, title: tracks.compactMap(\.albumTitle).first ?? "Альбом", artist: reference.name,
                artistID: first.artistID, cover: first.cover, year: tracks.compactMap(\.albumYear).first)
        }
    }
}

@MainActor
struct AlbumTile: View {
    let album: MusicAlbum
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            GeometryReader { geometry in Artwork(url: album.cover, size: geometry.size.width) }.aspectRatio(1, contentMode: .fit)
            Text(album.title).font(.subheadline.weight(.semibold)).lineLimit(2)
            Text(album.year.map { String($0) } ?? album.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
    }
}

@MainActor
struct AlbumScreen: View {
    let initial: MusicAlbum
    @EnvironmentObject var library: LibraryModel
    @EnvironmentObject var player: AudioPlayer
    @State private var loaded: MusicAlbum?
    @State private var tracks: [YandexTrack] = []
    @State private var busy = true
    @State private var error: String?
    private var album: MusicAlbum { loaded ?? initial }
    @State private var localTracks: [CensorTrack] = []
    private var visibleTracks: [YandexTrack] {
        let localIDs = Set(localTracks.map(\.id))
        return tracks.filter { !localIDs.contains($0.id) }
    }
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                HStack { Spacer(); Artwork(url: album.cover, size: 250); Spacer() }
                Text(album.title).font(.title.bold())
                if !album.artist.isEmpty { ArtistButton(trackID: tracks.first?.id ?? localTracks.first?.id ?? "", artistID: album.artistID, name: album.artist).foregroundStyle(.secondary) }
                if let year = album.year { Text(String(year)).font(.subheadline).foregroundStyle(.secondary) }
                if let first = tracks.first {
                    Button { player.playLiked(first, tracks: tracks, library: library) } label: { Label("Слушать альбом", systemImage: "play.fill").frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent).controlSize(.large)
                } else if let first = localTracks.first {
                    Button { player.play(first, in: localTracks) } label: { Label("Слушать альбом", systemImage: "play.fill").frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent).controlSize(.large)
                }
                if busy { ProgressView().frame(maxWidth: .infinity) }
                if !localTracks.isEmpty {
                    Text("Из базы замен").font(.title2.bold())
                    ForEach(localTracks) { track in CatalogTrackButton(track: track, queue: localTracks) }
                }
                ForEach(visibleTracks) { track in MusicTrackButton(track: track, queue: tracks) }
                if let error = error { Text(error).font(.footnote).foregroundStyle(.secondary) }
            }.padding(20)
        }.navigationTitle("Альбом").navigationBarTitleDisplayMode(.inline)
            .onChange(of: library.updated) { _ in reloadLocalTracks() }
            .task(id: "\(initial.id):\(library.accountID ?? "")") {
                reloadLocalTracks()
                busy = true; tracks = []; loaded = nil; error = nil
                defer { busy = false }
                guard library.connected else { return }
                do {
                    let result = try await ArtistAPI.album(initial.id)
                    try Task.checkCancellation(); loaded = result.album; tracks = result.tracks
                } catch {
                    if !Task.isCancelled {
                        self.error = localTracks.isEmpty ? "Сейчас не удалось загрузить альбом из Яндекс Музыки." : "Альбом Яндекс Музыки недоступен. Песни из базы замен можно слушать здесь."
                    }
                }
            }
    }
    private func reloadLocalTracks() {
        localTracks = library.catalog.filter { $0.albumID == initial.id }.sorted {
            if ($0.albumPosition ?? Int.max) != ($1.albumPosition ?? Int.max) { return ($0.albumPosition ?? Int.max) < ($1.albumPosition ?? Int.max) }
            return $0.id < $1.id
        }
    }
}

@MainActor
struct CatalogTrackButton: View {
    let track: CensorTrack
    let queue: [CensorTrack]
    var onSelect: () -> Void = {}
    @EnvironmentObject var library: LibraryModel
    @EnvironmentObject var player: AudioPlayer
    @EnvironmentObject var offline: OfflineModel
    @State private var artist: ArtistReference?
    @State private var album: MusicAlbum?
    @State private var proposal: ReplacementProposal?
    @State private var showTrackEQ = false
    private var original: YandexTrack { PlaybackEntry.replacement(track).track }
    private var firstArtist: ArtistReference {
        let name = track.artist.components(separatedBy: ", ").first ?? track.artist
        return ArtistReference(id: track.artistID ?? "local:" + CatalogSearch.normalized(name), name: name)
    }
    var body: some View {
        HStack(spacing: 4) {
            Button {
                onSelect(); AppFeedback.tap(); player.play(track, in: queue)
            } label: {
                HStack(spacing: 13) {
                    Artwork(url: track.cover, size: 54)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(track.title).font(.subheadline.weight(.semibold)).lineLimit(2).foregroundStyle(player.current?.id == track.id ? .red : .white)
                        Text(track.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        Label("Из базы замен", systemImage: "sparkles").font(.caption2).foregroundStyle(.red)
                    }
                    Spacer(minLength: 0)
                }.padding(.vertical, 4).contentShape(Rectangle())
            }.buttonStyle(.plain)
            TrackDownloadButton(track: original, forceReplacement: true)
            Menu {
                Button("Эквалайзер этого трека") { showTrackEQ = true }
                Button("Перейти к исполнителю") { artist = firstArtist }
                if let id = track.albumID {
                    Button("Перейти к альбому") { album = MusicAlbum(id: id, title: track.albumTitle ?? "Альбом", artist: track.artist, artistID: track.artistID, cover: track.cover, year: track.albumYear) }
                }
                Button("Играть следующим") { enqueue(next: true) }
                Button("В конец очереди") { enqueue(next: false) }
                Button("Скачать версию из базы") {
                    library.setVersion(.replacement, for: track.id); offline.enqueue([original])
                }.disabled(!library.connected)
                Button("Предложить другую версию") { proposal = ReplacementProposal(id: track.id, title: track.title, artist: track.artist, replacementURL: track.audio) }
            } label: { Image(systemName: "ellipsis").foregroundStyle(.secondary).padding(10).contentShape(Rectangle()) }
        }.sheet(item: $artist) { reference in NavigationStack { ArtistScreen(reference: reference) } }
            .sheet(isPresented: $showTrackEQ) { EqualizerView(trackID: track.id, trackTitle: track.title) }
            .sheet(item: $album) { album in NavigationStack { AlbumScreen(initial: album) } }
            .sheet(item: $proposal) { proposal in ReplacementReportView(proposal: proposal) }
    }
    private func enqueue(next: Bool) {
        library.setVersion(.replacement, for: track.id)
        player.enqueue(original, next: next, library: library)
    }
}

@MainActor
struct MusicTrackButton: View {
    let track: YandexTrack
    let queue: [YandexTrack]
    var queueIndex: Int? = nil
    var onSelect: () -> Void = {}
    @EnvironmentObject var library: LibraryModel
    @EnvironmentObject var player: AudioPlayer
    @EnvironmentObject var offline: OfflineModel
    @State private var artist: ArtistReference?
    @State private var album: MusicAlbum?
    @State private var proposal: ReplacementProposal?
    @State private var waveError: String?
    @State private var showTrackEQ = false
    var body: some View {
        let replacement = library.version(for: track.id) == .original ? nil : library.replacement(for: track)
        HStack(spacing: 4) {
            Button { onSelect(); AppFeedback.tap(); player.playLiked(track, tracks: queue, library: library, at: queueIndex) } label: {
                HStack(spacing: 13) {
                Artwork(url: replacement?.cover ?? track.cover, size: 54)
                VStack(alignment: .leading, spacing: 5) {
                    Text(replacement?.title ?? track.title).font(.subheadline.weight(.semibold)).lineLimit(2).foregroundStyle(player.current?.id == track.id ? .red : .white)
                    Text(replacement?.artist ?? track.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                if replacement != nil { Image(systemName: "sparkles").font(.caption).foregroundStyle(.red).accessibilityLabel("Без цензуры") }
                }.padding(.vertical, 4).contentShape(Rectangle())
            }.buttonStyle(.plain)
            TrackLikeButton(track: track).padding(.horizontal, 6)
            TrackDownloadButton(track: track)
            Menu {
                Button("Эквалайзер этого трека") { showTrackEQ = true }
                Button("Волна по треку") {
                    Task {
                        do { let station = try WaveStation.seeded(.track, id: track.id, title: track.title); _ = try await player.startWave(station, library: library) }
                        catch { waveError = error.localizedDescription }
                    }
                }.disabled(player.startingWave || !library.connected)
                Button("Играть следующим") { player.enqueue(track, next: true, library: library) }
                Button("В конец очереди") { player.enqueue(track, next: false, library: library) }
                Button(offline.has(track.id) ? "Скачать выбранную версию" : "Скачать") { offline.enqueue([track]) }
                TrackVersionMenu(track: track)
                Button(library.disliked.contains(track.id) ? "Снова рекомендовать" : "Не рекомендовать") {
                    Task { if await library.react(track, dislike: true), library.disliked.contains(track.id) { player.didDislike(track.id) } }
                }.disabled(library.syncing || library.reactionBusy.contains(track.id))
                Divider()
                Button("Предложить замену") { proposal = ReplacementProposal(id: track.id, title: track.title, artist: track.artist, replacementURL: replacement?.audio) }
            Button("Перейти к исполнителю") {
                Task {
                    do { artist = try await ArtistAPI.reference(track: track.id, knownID: track.artistID ?? replacement?.artistID, name: replacement?.artist ?? track.artist, catalog: library.catalog) }
                    catch { library.message = error.localizedDescription }
                }
            }
                if let id = track.albumID ?? replacement?.albumID {
                    Button("Перейти к альбому") { album = MusicAlbum(id: id, title: "Альбом", artist: track.artist, artistID: track.artistID, cover: track.cover, year: nil) }
                }
            } label: { Image(systemName: "ellipsis").foregroundStyle(.secondary).padding(10).contentShape(Rectangle()) }
        }.sheet(item: $artist) { reference in NavigationStack { ArtistScreen(reference: reference) } }
            .sheet(isPresented: $showTrackEQ) { EqualizerView(trackID: track.id, trackTitle: track.title) }
            .sheet(item: $album) { album in NavigationStack { AlbumScreen(initial: album) } }
            .sheet(item: $proposal) { proposal in ReplacementReportView(proposal: proposal) }
            .alert("Не удалось включить волну", isPresented: Binding(get: { waveError != nil }, set: { if !$0 { waveError = nil } })) {
                Button("Понятно", role: .cancel) { waveError = nil }
            } message: { Text(waveError ?? "") }
    }
}
