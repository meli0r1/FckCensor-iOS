import Foundation

struct MusicArtist: Identifiable, Sendable {
    let id: String
    let name: String
    let cover: URL?

    static func parse(_ value: [String: Any]) -> MusicArtist? {
        guard let id = CatalogParser.identifier(value["id"]), let name = value["name"] as? String, !name.isEmpty else { return nil }
        let cover = value["cover"] as? [String: Any] ?? [:]
        return MusicArtist(id: id, name: name, cover: MediaAddress.https((cover["uri"] as? String ?? "").replacingOccurrences(of: "%%", with: "400x400")))
    }

    static func searchResults(_ values: [[String: Any]], query: String) -> [MusicArtist] {
        var seen = Set<String>()
        let artists = values.compactMap(parse).filter { seen.insert($0.id).inserted }
        let key = normalized(query)
        // Promote exact artist names; retain the server's relevance order for the rest.
        return artists.filter { normalized($0.name) == key } + artists.filter { normalized($0.name) != key }
    }
    private static func normalized(_ value: String) -> String {
        value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "ru_RU"))
    }
}
