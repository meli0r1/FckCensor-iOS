import Foundation
import Combine

@MainActor
final class LibraryModel: ObservableObject {
    @Published var catalog: [CensorTrack] = []
    @Published var liked: [YandexTrack] = []
    @Published var favorites: Set<String> = []
    @Published var loading = false
    @Published var syncing = false
    @Published private(set) var playlistsLoading = false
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
    private var lastPlaylistSync = Date.distantPast
    private let catalogRefresh = RefreshOperation()
    private let accountRefresh = RefreshOperation()
    private let playlistRefresh = RefreshOperation()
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
        if !force, !catalogRefresh.isRunning, let updated = updated, Date().timeIntervalSince(updated) < 600 { return }
        await catalogRefresh.run { [weak self] in
            guard let self = self else { return }
            self.loading = true
            defer { self.loading = false }
            do {
                let result = try await CatalogUpdate.fetch()
                try Task.checkCancellation()
                self.setCatalog(result.tracks)
                self.updated = Date()
                self.catalogNotice = nil
                do { try result.data.write(to: self.directory.appendingPathComponent("catalog.json"), options: .atomic) }
                catch { self.catalogNotice = "База обновлена, но не удалось сохранить копию: \(error.localizedDescription)" }
            } catch {
                guard !Task.isCancelled, !RefreshCancellation.isCancelled(error) else { return }
                let fallback = self.catalog.isEmpty ? "Повтори обновление позже." : "Сохранённая база доступна."
                self.catalogNotice = "Не удалось обновить базу замен: \(error.localizedDescription) \(fallback)"
            }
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
    func loadPlaylists(force: Bool = true) async {
        guard connected, let uid = accountID, let token = TokenStore.read() else { return }
        if !force, !playlistRefresh.isRunning, Date().timeIntervalSince(lastPlaylistSync) < 60 { return }
        let generation = accountGeneration
        await playlistRefresh.run(key: generation.uuidString + ":" + uid) { [weak self] in
            guard let self = self, generation == self.accountGeneration, uid == self.accountID else { return }
            self.playlistsLoading = true
            defer { if generation == self.accountGeneration, uid == self.accountID { self.playlistsLoading = false } }
            do {
                // Every actual fetch revalidates the server response; force also
                // bypasses the automatic refresh interval in the guard above.
                let snapshot = try await AccountAPI.playlistSnapshot(uid: uid, force: true, token: token)
                try Task.checkCancellation()
                guard generation == self.accountGeneration, uid == self.accountID else { return }
                self.playlists = snapshot.merged(with: self.playlists, owner: uid)
                self.playlistNotice = snapshot.notice
                if snapshot.own != nil && snapshot.liked != nil { self.lastPlaylistSync = Date() }
                else { self.lastPlaylistSync = .distantPast }
                if let file = self.userFile("playlists.json") {
                    do { try JSONEncoder().encode(self.playlists).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) }
                    catch {
                        let notice = "Плейлисты обновлены, но не удалось сохранить копию: \(error.localizedDescription)"
                        self.playlistNotice = [snapshot.notice, notice].compactMap { $0 }.joined(separator: "\n")
                    }
                }
            } catch {
                guard !Task.isCancelled, !RefreshCancellation.isCancelled(error), generation == self.accountGeneration, uid == self.accountID else { return }
                self.playlistNotice = "Не удалось обновить плейлисты: \(error.localizedDescription)"
            }
        }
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
        // A lightweight automatic playlist check must not occupy the track-sync
        // operation: a manual pull can then force fresh likes while it runs.
        if input == nil, !force, connected, accountID != nil, !accountRefresh.isRunning,
           Date().timeIntervalSince(lastSync) < 180 {
            await loadPlaylists(force: false)
            return
        }
        let generation = accountGeneration
        await accountRefresh.run(key: generation.uuidString) { [weak self] in
            guard let self = self, generation == self.accountGeneration else { return }
            await self.performSync(token: input, force: force, generation: generation)
        }
    }
    private func performSync(token input: String?, force: Bool, generation: UUID) async {
        guard reactionBusy.isEmpty else { await loadPlaylists(force: force); return }
        let token = (input ?? TokenStore.read() ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { message = "Введите токен Яндекс Музыки."; return }
        syncing = true
        defer { if generation == accountGeneration { syncing = false } }
        if input == nil, connected, accountID != nil {
            // Playlists have their own request and refresh interval. A failed or
            // slow liked-track lookup must not prevent a new playlist appearing.
            async let freshPlaylists: Void = loadPlaylists(force: force)
            _ = await syncTracks(token: token, force: force, generation: generation)
            await freshPlaylists
        } else if await syncTracks(token: token, force: force, generation: generation) {
            await loadPlaylists(force: force)
        }
    }
    private func syncTracks(token: String, force: Bool, generation: UUID) async -> Bool {
        do {
            let account = try await YandexLibrary.load(token: token)
            try Task.checkCancellation()
            guard generation == accountGeneration else { return false }
            try TokenStore.save(token)
            connected = true
            let changed = accountID != account.uid
            accountID = account.uid; UserDefaults.standard.set(account.uid, forKey: "yandexAccountID")
            if changed { loadUserSettings(); playlistNotice = nil; lastPlaylistSync = .distantPast }
            liked = account.tracks; saveLikes(); lastSync = Date()
            if let found = try? await AccountAPI.dislikes(uid: account.uid), generation == accountGeneration, account.uid == accountID, !Task.isCancelled {
                disliked = found
                if let file = userFile("dislikes.json") { try? JSONEncoder().encode(Array(found)).write(to: file, options: .atomic) }
            }
            return generation == accountGeneration && !Task.isCancelled
        } catch {
            if force, generation == accountGeneration, !Task.isCancelled, !RefreshCancellation.isCancelled(error) { message = error.localizedDescription }
            return false
        }
    }
    func disconnect() {
        accountGeneration = UUID()
        accountRefresh.cancel(); playlistRefresh.cancel()
        syncing = false; playlistsLoading = false; lastSync = .distantPast; lastPlaylistSync = .distantPast
        TokenStore.delete()
        connected = false
        accountID = nil; UserDefaults.standard.removeObject(forKey: "yandexAccountID")
        liked = []; playlists = []; disliked = []; versions = [:]; recentSearches = []; playlistNotice = nil; message = nil
        try? FileManager.default.removeItem(at: directory.appendingPathComponent("likes.json"))
    }
}
