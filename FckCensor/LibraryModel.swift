import Foundation
import Combine

@MainActor
final class LibraryModel: ObservableObject {
    @Published var catalog: [CensorTrack] = []
    @Published var liked: [YandexTrack] = []
    @Published var favorites: Set<String> = []
    @Published var loading = false
    @Published var syncing = false
    @Published var message: String?
    @Published var connected = TokenStore.read() != nil
    @Published var updated: Date?
    @Published var accountID: String? = TokenStore.read() == nil ? nil : UserDefaults.standard.string(forKey: "yandexAccountID")
    @Published var playlists: [MusicPlaylist] = []
    @Published var disliked: Set<String> = []
    @Published var reactionBusy: Set<String> = []
    @Published var playlistNotice: String?
    @Published private(set) var recentSearches: [String] = []
    @Published var catalogNotice: String?
    @Published private(set) var versions: [String: TrackVersion] = [:]
    private(set) var byID: [String: CensorTrack] = [:]
    private let directory: URL
    private var accountGeneration = UUID()
    private var lastSync = Date.distantPast
    var userDirectory: URL? {
        guard let id = accountID, !id.isEmpty, id.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        let folder = directory.appendingPathComponent("users", isDirectory: true).appendingPathComponent(id, isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
    func userFile(_ name: String) -> URL? { userDirectory?.appendingPathComponent(name) }

    init() {
        directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("FckCensor", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            favorites = Set(UserDefaults.standard.stringArray(forKey: "favorites") ?? [])
            if let data = try? Data(contentsOf: directory.appendingPathComponent("catalog.json")) {
                setCatalog(try CatalogParser.parse(data))
                updated = try? directory.appendingPathComponent("catalog.json").resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            }
            if connected, let data = try? Data(contentsOf: userFile("likes.json") ?? directory.appendingPathComponent("likes.json")) {
                liked = (try? JSONDecoder().decode([YandexTrack].self, from: data)) ?? []
            }
            loadUserSettings()
        } catch { message = error.localizedDescription }
    }

    private func setCatalog(_ tracks: [CensorTrack]) {
        catalog = tracks
        byID = Dictionary(uniqueKeysWithValues: tracks.map { ($0.id, $0) })
    }
    func refresh(force: Bool = true) async {
        guard !loading else { return }
        if !force, let updated = updated, Date().timeIntervalSince(updated) < 600 { return }
        loading = true
        defer { loading = false }
        do {
            var request = URLRequest(url: CatalogParser.source, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 40)
            request.setValue("F_ckCensor-iOS", forHTTPHeaderField: "User-Agent")
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw CatalogError.malformed }
            let tracks = try await Task.detached(priority: .userInitiated) { try CatalogParser.parse(data) }.value
            try data.write(to: directory.appendingPathComponent("catalog.json"), options: .atomic)
            setCatalog(tracks)
            updated = Date()
            catalogNotice = nil
        } catch {
            catalogNotice = "База не обновилась: \(error.localizedDescription) Сохранённая база доступна."
            if force { message = catalogNotice }
        }
    }
    func toggleFavorite(_ id: String) {
        if favorites.contains(id) { favorites.remove(id) } else { favorites.insert(id) }
        UserDefaults.standard.set(Array(favorites), forKey: "favorites")
    }
    func replacement(for track: YandexTrack) -> CensorTrack? {
        guard var replacement = byID[track.id] else { return nil }
        if replacement.title == "Трек \(track.id)" { replacement.title = track.title }
        if replacement.artist == "Исполнитель не указан" { replacement.artist = track.artist }
        if replacement.cover == nil { replacement.cover = track.cover }
        if replacement.artistID == nil { replacement.artistID = track.artistID }
        if replacement.albumID == nil { replacement.albumID = track.albumID }
        return replacement
    }
    func version(for id: String) -> TrackVersion { versions[id] ?? .automatic }
    func setVersion(_ version: TrackVersion, for id: String) {
        versions[id] = version
        if let file = userFile("versions.json"), let data = try? JSONEncoder().encode(versions) { try? data.write(to: file, options: .atomic) }
    }
    private func loadUserSettings() {
        recentSearches = userFile("recent-searches.json").flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
        versions = userFile("versions.json").flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode([String: TrackVersion].self, from: $0) } ?? [:]
        playlists = userFile("playlists.json").flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode([MusicPlaylist].self, from: $0) } ?? []
        disliked = Set(userFile("dislikes.json").flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? [])
    }
    func rememberSearch(_ query: String) { recentSearches = RecentSearches.adding(query, to: recentSearches); saveSearches() }
    func removeSearch(_ query: String) { recentSearches.removeAll { $0 == query }; saveSearches() }
    func clearSearches() { recentSearches = []; saveSearches() }
    private func saveSearches() {
        if let file = userFile("recent-searches.json"), let data = try? JSONEncoder().encode(recentSearches) { try? data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) }
    }
    private func saveLikes() {
        if let file = userFile("likes.json"), let data = try? JSONEncoder().encode(liked) { try? data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) }
    }
    func loadPlaylists() async {
        guard let uid = accountID else { return }
        let generation = accountGeneration
        do {
            let found = try await AccountAPI.playlists(uid: uid)
            guard generation == accountGeneration, uid == accountID else { return }
            playlists = found; playlistNotice = nil
            if let file = userFile("playlists.json") { try? JSONEncoder().encode(found).write(to: file, options: .atomic) }
        } catch { if generation == accountGeneration { playlistNotice = "Плейлисты: \(error.localizedDescription)" } }
    }
    // Remote feedback sends an explicit state. Repeated positive events must
    // never turn a successfully synchronized like back off.
    func setLiked(_ track: YandexTrack, liked desired: Bool) async -> Bool {
        guard connected, accountID != nil, !syncing, !reactionBusy.contains(track.id) else { return false }
        if liked.contains(where: { $0.id == track.id }) == desired { return true }
        return await react(track)
    }
    func react(_ track: YandexTrack, dislike: Bool = false) async -> Bool {
        guard !syncing, !reactionBusy.contains(track.id), let uid = accountID, let token = TokenStore.read() else { return false }
        let remove = dislike ? disliked.contains(track.id) : liked.contains { $0.id == track.id }
        let generation = accountGeneration
        reactionBusy.insert(track.id)
        defer { reactionBusy.remove(track.id) }
        do {
            try await AccountAPI.react(uid: uid, track: track.id, dislike: dislike, remove: remove, token: token)
            guard generation == accountGeneration, uid == accountID else { return false }
            if dislike {
                if remove { disliked.remove(track.id) } else { disliked.insert(track.id); liked.removeAll { $0.id == track.id } }
            } else {
                if remove { liked.removeAll { $0.id == track.id } } else { liked.insert(track, at: 0); disliked.remove(track.id) }
            }
            saveLikes()
            if let file = userFile("dislikes.json") { try? JSONEncoder().encode(Array(disliked)).write(to: file, options: .atomic) }
            return true
        } catch { if generation == accountGeneration { message = "Реакция не синхронизирована: \(error.localizedDescription)" }; return false }
    }
    func sync(token input: String? = nil, force: Bool = true) async {
        guard !syncing, reactionBusy.isEmpty else { return }
        if !force && Date().timeIntervalSince(lastSync) < 180 { return }
        let token = (input ?? TokenStore.read() ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { message = "Введите токен Яндекс Музыки."; return }
        syncing = true
        let generation = accountGeneration
        defer { syncing = false }
        do {
            let account = try await YandexLibrary.load(token: token)
            guard generation == accountGeneration else { return }
            try TokenStore.save(token)
            connected = true
            let changed = accountID != account.uid
            accountID = account.uid; UserDefaults.standard.set(account.uid, forKey: "yandexAccountID")
            if changed { loadUserSettings() }
            liked = account.tracks; saveLikes(); lastSync = Date()
            await loadPlaylists()
            if let found = try? await AccountAPI.dislikes(uid: account.uid), generation == accountGeneration {
                disliked = found
                if let file = userFile("dislikes.json") { try? JSONEncoder().encode(Array(found)).write(to: file, options: .atomic) }
            }
        } catch { if force && generation == accountGeneration { message = error.localizedDescription } }
    }
    func disconnect() {
        accountGeneration = UUID()
        TokenStore.delete()
        connected = false
        accountID = nil; UserDefaults.standard.removeObject(forKey: "yandexAccountID")
        liked = []; playlists = []; disliked = []; versions = [:]; recentSearches = []; playlistNotice = nil
        try? FileManager.default.removeItem(at: directory.appendingPathComponent("likes.json"))
    }
}
