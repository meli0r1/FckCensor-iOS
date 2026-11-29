import Foundation

// Restored catalog entries remain discoverable even when Yandex no longer returns them.
enum CatalogSearch {
    private static let searchTrackLimit = 200
    private static let searchArtistLimit = 40

    static func normalized(_ value: String) -> String {
        let folded = value.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
            locale: Locale(identifier: "ru_RU")).replacingOccurrences(of: "ё", with: "е")
        return folded.components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }.joined(separator: " ")
    }

    static func tracks(query: String, catalog: [CensorTrack]) -> [CensorTrack] {
        let key = normalized(query), words = normalized(query).split(separator: " ").map(String.init)
        guard !words.isEmpty else { return [] }
        var seen = Set<String>()
        let matches = catalog.filter { track in
            let text = normalized(track.title + " " + track.artist + " " + track.id)
            return words.allSatisfy { text.contains($0) } && seen.insert(track.id).inserted
        }
        return Array(matches.sorted { lhs, rhs in
            let leftRank = rank(lhs, query: key), rightRank = rank(rhs, query: key)
            if leftRank != rightRank { return leftRank < rightRank }
            return ordered(lhs, rhs)
        }.prefix(searchTrackLimit))
    }

    static func artists(query: String, catalog: [CensorTrack]) -> [MusicArtist] {
        let words = normalized(query).split(separator: " ").map(String.init)
        guard !words.isEmpty else { return [] }
        var candidates: [MusicArtist] = []
        for track in catalog {
            for (index, name) in artistNames(track).enumerated() {
                let key = normalized(name)
                guard !key.isEmpty, key != "исполнитель не указан", words.allSatisfy({ key.contains($0) }) else { continue }
                let knownID = index == 0 ? track.artistID?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
                let id = knownID.flatMap { $0.isEmpty ? nil : $0 } ?? "local:" + key
                candidates.append(MusicArtist(id: id, name: name, cover: track.cover))
            }
        }
        candidates.sort {
            let left = normalized($0.name), right = normalized($1.name)
            if left != right { return left < right }
            if $0.id != $1.id { return $0.id < $1.id }
            return ($0.cover?.absoluteString ?? "") < ($1.cover?.absoluteString ?? "")
        }
        return Array(mergedArtists(remote: [], local: candidates, query: query).prefix(searchArtistLimit))
    }

    static func tracks(forArtistID id: String?, name: String, catalog: [CensorTrack]) -> [CensorTrack] {
        var seen = Set<String>()
        return catalog.filter { matchesArtist($0, id: id, name: name) && seen.insert($0.id).inserted }.sorted(by: ordered)
    }

    static func matchesArtist(_ track: CensorTrack, id: String?, name: String) -> Bool {
        if let id = id, !id.isEmpty, !id.hasPrefix("local:"), track.artistID == id { return true }
        let key = normalized(name)
        guard !key.isEmpty, key != "исполнитель не указан" else { return false }
        let knownID = id.flatMap { !$0.isEmpty && !$0.hasPrefix("local:") ? $0 : nil }
        return artistNames(track).enumerated().contains { index, artist in
            if index == 0, let knownID = knownID, let trackID = track.artistID, !trackID.isEmpty, trackID != knownID { return false }
            return normalized(artist) == key
        }
    }

    // Remote identities and relevance order are retained, with local-only artists appended.
    // Name aliases prevent a restored artist with a synthetic ID from appearing twice.
    static func mergedArtists(remote: [MusicArtist], local: [MusicArtist], query: String) -> [MusicArtist] {
        var result: [MusicArtist] = []
        var idIndices: [String: Int] = [:], nameIndices: [String: [Int]] = [:]
        for artist in remote + local {
            let key = normalized(artist.name)
            guard !key.isEmpty else { continue }
            let nameMatch = nameIndices[key]?.first { result[$0].id.hasPrefix("local:") || artist.id.hasPrefix("local:") }
            if let index = idIndices[artist.id] ?? nameMatch {
                let previous = result[index]
                if previous.id.hasPrefix("local:") && !artist.id.hasPrefix("local:") {
                    result[index] = MusicArtist(id: artist.id, name: artist.name, cover: artist.cover ?? previous.cover)
                } else if previous.cover == nil, let cover = artist.cover {
                    result[index] = MusicArtist(id: previous.id, name: previous.name, cover: cover)
                }
                idIndices[artist.id] = index
                if !(nameIndices[key] ?? []).contains(index) { nameIndices[key, default: []].append(index) }
            } else {
                idIndices[artist.id] = result.count; nameIndices[key, default: []].append(result.count)
                result.append(artist)
            }
        }
        let key = normalized(query)
        return result.filter { normalized($0.name) == key } + result.filter { normalized($0.name) != key }
    }

    private static func artistNames(_ track: CensorTrack) -> [String] {
        track.artist.components(separatedBy: ", ").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    private static func rank(_ track: CensorTrack, query: String) -> Int {
        let title = normalized(track.title), artist = normalized(track.artist)
        if title == query || artist + " " + title == query || title + " " + artist == query { return 0 }
        if title.hasPrefix(query) { return 1 }
        if artist == query { return 2 }
        return 3
    }

    private static func ordered(_ lhs: CensorTrack, _ rhs: CensorTrack) -> Bool {
        let leftTitle = normalized(lhs.title), rightTitle = normalized(rhs.title)
        if leftTitle != rightTitle { return leftTitle < rightTitle }
        let leftArtist = normalized(lhs.artist), rightArtist = normalized(rhs.artist)
        if leftArtist != rightArtist { return leftArtist < rightArtist }
        return lhs.id < rhs.id
    }
}
