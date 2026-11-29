import SwiftUI

struct ArtistReference: Identifiable { let id: String; let name: String }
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
    static func reference(track: String, knownID: String?, name: String) async throws -> ArtistReference {
        if let knownID = knownID { return ArtistReference(id: knownID, name: name) }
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
    @State private var reference: ArtistReference?
    @State private var busy = false
    @State private var error: String?
    var body: some View {
        Button {
            busy = true
            Task {
                defer { busy = false }
                do { reference = try await ArtistAPI.reference(track: trackID, knownID: artistID, name: name) }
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
    @State private var error: String?
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 20) {
                if let details = details {
                    HStack { Spacer(); Artwork(url: details.cover, size: 230); Spacer() }
                    Text(details.name).font(.largeTitle.bold())
                    SeedWaveButton(kind: .artist, id: reference.id, name: details.name).buttonStyle(.borderedProminent)
                    if !details.tracks.isEmpty {
                        Text("Популярные треки").font(.title2.bold())
                        ForEach(details.tracks) { track in MusicTrackButton(track: track, queue: details.tracks) }
                    }
                }
                Text("Альбомы и синглы").font(.title2.bold())
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading, spacing: 20) {
                    ForEach(albums) { album in
                        NavigationLink { AlbumScreen(initial: album) } label: { AlbumTile(album: album) }.buttonStyle(.plain)
                    }
                }
                if busy { ProgressView().frame(maxWidth: .infinity) }
                if more && !busy { Button(albums.isEmpty ? "Загрузить альбомы" : "Ещё альбомы") { Task { await loadAlbums() } } }
                if let error = error { Text(error).font(.footnote).foregroundStyle(.secondary) }
            }.padding(20)
        }.navigationTitle(reference.name).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } } }
            .task {
                do { details = try await ArtistAPI.details(reference.id) } catch { self.error = error.localizedDescription }
                await loadAlbums()
            }
    }
    private func loadAlbums() async {
        guard !busy else { return }; busy = true; defer { busy = false }
        do {
            let result = try await ArtistAPI.albums(reference.id, page: page)
            let existing = Set(albums.map(\.id))
            albums += result.albums.filter { !existing.contains($0.id) }
            more = result.more; page += 1
        } catch { self.error = error.localizedDescription }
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
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                HStack { Spacer(); Artwork(url: album.cover, size: 250); Spacer() }
                Text(album.title).font(.title.bold())
                if let id = album.artistID { ArtistButton(trackID: tracks.first?.id ?? "", artistID: id, name: album.artist).foregroundStyle(.secondary) }
                if let year = album.year { Text(String(year)).font(.subheadline).foregroundStyle(.secondary) }
                if let first = tracks.first {
                    Button { player.playLiked(first, tracks: tracks, library: library) } label: { Label("Слушать альбом", systemImage: "play.fill").frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent).controlSize(.large)
                }
                if busy { ProgressView().frame(maxWidth: .infinity) }
                ForEach(tracks) { track in MusicTrackButton(track: track, queue: tracks) }
                if let error = error { Text(error).font(.footnote).foregroundStyle(.secondary) }
            }.padding(20)
        }.navigationTitle("Альбом").navigationBarTitleDisplayMode(.inline)
            .task {
                defer { busy = false }
                do { let result = try await ArtistAPI.album(initial.id); loaded = result.album; tracks = result.tracks }
                catch { self.error = error.localizedDescription }
            }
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
    var body: some View {
        let replacement = library.version(for: track.id) == .original ? nil : library.replacement(for: track)
        HStack(spacing: 4) {
            Button { onSelect(); AppFeedback.tap(); player.playLiked(track, tracks: queue, library: library, at: queueIndex) } label: {
                HStack(spacing: 13) {
                Artwork(url: replacement?.cover ?? track.cover, size: 54)
                VStack(alignment: .leading, spacing: 5) {
                    Text(replacement?.title ?? track.title).font(.subheadline.weight(.semibold)).lineLimit(1).foregroundStyle(player.current?.id == track.id ? .red : .white)
                    Text(replacement?.artist ?? track.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                if replacement != nil { Image(systemName: "sparkles").font(.caption).foregroundStyle(.red).accessibilityLabel("Без цензуры") }
                }.padding(.vertical, 4).contentShape(Rectangle())
            }.buttonStyle(.plain)
            TrackLikeButton(track: track).padding(.horizontal, 6)
            Menu {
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
                    do { artist = try await ArtistAPI.reference(track: track.id, knownID: track.artistID ?? replacement?.artistID, name: track.artist) }
                    catch { library.message = error.localizedDescription }
                }
            }
                if let id = track.albumID ?? replacement?.albumID {
                    Button("Перейти к альбому") { album = MusicAlbum(id: id, title: "Альбом", artist: track.artist, artistID: track.artistID, cover: track.cover, year: nil) }
                }
            } label: { Image(systemName: "ellipsis").foregroundStyle(.secondary).padding(10).contentShape(Rectangle()) }
        }.sheet(item: $artist) { reference in NavigationStack { ArtistScreen(reference: reference) } }
            .sheet(item: $album) { album in NavigationStack { AlbumScreen(initial: album) } }
            .sheet(item: $proposal) { proposal in ReplacementReportView(proposal: proposal) }
            .alert("Не удалось включить волну", isPresented: Binding(get: { waveError != nil }, set: { if !$0 { waveError = nil } })) {
                Button("Понятно", role: .cancel) { waveError = nil }
            } message: { Text(waveError ?? "") }
    }
}
