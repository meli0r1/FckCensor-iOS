import Foundation

struct WaveStation: Identifiable, Codable, Sendable {
    enum SeedKind: String, Sendable { case track, artist }
    let id: String
    let title: String
    let category: String
    let mood: String?
    let diversity: String?
    let language: String?
    static let personal = WaveStation(id: "user:onyourwave", title: "Моя волна", category: "user", mood: nil, diversity: nil, language: nil)
    var isActivity: Bool { category.lowercased().contains("activ") }
    var isMood: Bool { category.lowercased().contains("mood") }
    static func seeded(_ kind: SeedKind, id: String, title: String) throws -> WaveStation {
        guard !id.isEmpty, id.utf8.allSatisfy({ (48...57).contains($0) }), let number = Int64(id), number > 0 else {
            throw PlaybackFailure(detail: "Не удалось определить ID для этой волны.")
        }
        let name = String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(150))
        let label = kind == .track ? "Волна по треку" : "Волна исполнителя"
        return WaveStation(id: kind.rawValue + ":" + String(number), title: name.isEmpty ? label : label + " · " + name,
            category: kind.rawValue, mood: nil, diversity: nil, language: nil)
    }

    static func activities(in stations: [WaveStation]) -> [WaveStation] {
        var result: [WaveStation] = []
        var positions: [String: Int] = [:]
        for station in stations where station.isActivity {
            let key = station.title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "ru_RU"))
            guard !key.isEmpty else { continue }
            if let index = positions[key] {
                // The API exposes the same activity as a mix and as one or more legacy stations.
                if station.id.hasPrefix("mix-by-activity:"), !result[index].id.hasPrefix("mix-by-activity:") {
                    result[index] = station
                }
            } else {
                positions[key] = result.count
                result.append(station)
            }
        }
        return result
    }
}
