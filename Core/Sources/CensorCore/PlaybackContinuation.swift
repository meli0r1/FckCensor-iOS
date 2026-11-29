import Foundation

enum PlaybackContinuation {
    static func eligible(enabled: Bool, hasCurrent: Bool, hasNext: Bool, repeatMode: Int, sleepAtEnd: Bool, isRadio: Bool) -> Bool {
        enabled && hasCurrent && !hasNext && repeatMode == 0 && !sleepAtEnd && !isRadio
    }
    static func candidates(_ tracks: [YandexTrack], seed: String, disliked: Set<String>) -> [YandexTrack] {
        var seen: Set<String> = [seed]
        return tracks.filter { !disliked.contains($0.id) && seen.insert($0.id).inserted }
    }
}

enum RecentSearches {
    static func adding(_ text: String, to values: [String], limit: Int = 15) -> [String] {
        let text = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(150))
        guard text.count >= 2 else { return values }
        let key = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "ru_RU"))
        return Array(([String(text.prefix(150))] + values.filter {
            $0.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "ru_RU")) != key
        }).prefix(max(0, limit)))
    }
}
