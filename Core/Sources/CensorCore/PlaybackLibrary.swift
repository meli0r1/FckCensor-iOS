import Foundation

struct YandexTrack: Identifiable, Codable, Sendable {
    let id: String
    let title: String
    let artist: String
    var cover: URL?
    var artistID: String? = nil
    var albumID: String? = nil
    var durationMs: Double? = nil
    var webURL: URL { URL(string: "https://music.yandex.ru/track/\(id)")! }
}

enum PlaybackEntry: Codable, Sendable {
    case replacement(CensorTrack), yandex(YandexTrack), downloaded(OfflineRecord)
    func resolvedVersion(preference: TrackVersion) -> TrackVersion {
        if case .replacement = self { return .replacement }
        return preference
    }
    var track: YandexTrack {
        switch self {
        case .yandex(let track): return track
        case .downloaded(let record): return record.track
        case .replacement(let track): return YandexTrack(id: track.id, title: track.title, artist: track.artist, cover: track.cover,
            artistID: track.artistID, albumID: track.albumID, durationMs: track.durationMs)
        }
    }
    var id: String { track.id }
}

struct QueueItem: Identifiable, Codable, Sendable {
    var id = UUID()
    let entry: PlaybackEntry
    var track: YandexTrack { entry.track }
}

struct PlaybackOrder: Codable, Sendable {
    private(set) var items: [QueueItem] = []
    private(set) var cursor: Int? = nil
    private var originalIDs: [UUID] = []
    var current: QueueItem? { cursor.flatMap { items.indices.contains($0) ? items[$0] : nil } }
    var upcoming: [QueueItem] { Array(items.dropFirst((cursor ?? -1) + 1)) }
    var isValid: Bool {
        items.count <= 20000 && Set(items.map(\.id)).count == items.count && Set(originalIDs).count == originalIDs.count
            && (cursor == nil || items.indices.contains(cursor!))
    }

    mutating func start(_ entries: [PlaybackEntry], at trackID: String, shuffled: Bool = false, selectedIndex: Int? = nil) {
        items = entries.map { QueueItem(entry: $0) }
        originalIDs = items.map(\.id)
        cursor = selectedIndex.flatMap { items.indices.contains($0) ? $0 : nil } ?? items.firstIndex { $0.entry.id == trackID }
        if shuffled, let cursor = cursor {
            let selected = items[cursor]
            items = [selected] + items.filter { $0.id != selected.id }.shuffled()
            self.cursor = 0
        }
    }
    mutating func select(_ key: UUID) { if let index = items.firstIndex(where: { $0.id == key }) { cursor = index } }
    mutating func replace(_ item: QueueItem) { if let index = items.firstIndex(where: { $0.id == item.id }) { items[index] = item } }
    func next(repeatMode: Int, manual: Bool = false, after key: UUID? = nil) -> QueueItem? {
        guard repeatMode != 2 || manual else { return nil }
        let index = key.flatMap { key in items.firstIndex { $0.id == key } } ?? cursor
        guard let index = index else { return items.first }
        if index + 1 < items.count { return items[index + 1] }
        return repeatMode == 1 || (repeatMode == 2 && manual) ? items.first : nil
    }
    func previous(before key: UUID? = nil) -> QueueItem? {
        let index = key.flatMap { key in items.firstIndex { $0.id == key } } ?? cursor
        guard let index = index, index > 0 else { return nil }
        return items[index - 1]
    }
    mutating func enqueue(_ entry: PlaybackEntry, next: Bool) {
        let item = QueueItem(entry: entry)
        items.insert(item, at: next ? min((cursor ?? -1) + 1, items.count) : items.count)
        originalIDs = items.map(\.id)
    }
    mutating func append(_ entries: [PlaybackEntry]) {
        let added = entries.map { QueueItem(entry: $0) }
        items += added; originalIDs += added.map(\.id)
    }
    mutating func removeUpcoming(_ keys: Set<UUID>) {
        let allowed = keys.intersection(Set(upcoming.map(\.id)))
        items.removeAll { allowed.contains($0.id) }; originalIDs.removeAll { allowed.contains($0) }
    }
    mutating func moveUpcoming(from offsets: IndexSet, to destination: Int) {
        let start = (cursor ?? -1) + 1
        var future = upcoming
        let moving = offsets.sorted().compactMap { future.indices.contains($0) ? future[$0] : nil }
        let target = max(0, min(future.count, destination)) - offsets.filter { $0 < destination }.count
        for index in offsets.sorted(by: >) where future.indices.contains(index) { future.remove(at: index) }
        future.insert(contentsOf: moving, at: max(0, min(future.count, target)))
        items = Array(items.prefix(start)) + future
        originalIDs = items.map(\.id)
    }
    mutating func shuffleUpcoming(_ enabled: Bool) {
        let start = (cursor ?? -1) + 1
        var future = upcoming
        if enabled { future.shuffle() }
        else {
            let rank = Dictionary(uniqueKeysWithValues: originalIDs.enumerated().map { ($0.element, $0.offset) })
            future.sort { (rank[$0.id] ?? Int.max) < (rank[$1.id] ?? Int.max) }
        }
        items = Array(items.prefix(start)) + future
    }
    mutating func trimPast(keeping count: Int) {
        guard let cursor = cursor, cursor > count else { return }
        let removed = Set(items.prefix(cursor - count).map(\.id))
        items.removeFirst(cursor - count); self.cursor = count
        originalIDs.removeAll { removed.contains($0) }
    }
}

struct PlaybackHistoryItem: Identifiable, Codable, Sendable {
    var id = UUID()
    let track: YandexTrack
    let played: Date
}
struct PlaybackSnapshot: Codable, Sendable {
    let order: PlaybackOrder
    let position: Double
    let shuffle: Bool
    let repeatMode: Int
    let station: WaveStation?
    let batches: [String: String]
}

enum TrackVersion: String, Codable, CaseIterable, Sendable { case automatic, original, replacement }

struct LyricsLine: Identifiable, Equatable, Codable, Sendable {
    let id: Int
    let time: Double?
    let text: String
}
enum LyricsParser {
    static func parse(_ text: String) -> [LyricsLine] {
        let expression = try! NSRegularExpression(pattern: #"\[(\d+):(\d{2})(?:[.:](\d{1,3}))?\]"#)
        var timed: [(Double, String)] = []
        var plain: [String] = []
        let metadata = try! NSRegularExpression(pattern: #"(?i)^\[(ar|ti|al|by|offset|re|ve|length|au):"#)
        let offsetExpression = try! NSRegularExpression(pattern: #"(?i)\[offset:([+-]?\d+)\]"#)
        let offset = offsetExpression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
            .flatMap { Range($0.range(at: 1), in: text) }.flatMap { Double(text[$0]) }.map { $0 / 1000 } ?? 0
        for raw in text.components(separatedBy: .newlines) {
            let matches = expression.matches(in: raw, range: NSRange(raw.startIndex..., in: raw))
            if matches.isEmpty {
                let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if !line.isEmpty && metadata.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) == nil { plain.append(line) }
                continue
            }
            let last = matches.last!.range
            let content = raw as NSString
            let line = content.substring(from: last.location + last.length).trimmingCharacters(in: .whitespaces)
            for match in matches {
                let ns = raw as NSString
                let minutes = Double(ns.substring(with: match.range(at: 1))) ?? 0
                let seconds = Double(ns.substring(with: match.range(at: 2))) ?? 0
                let fraction = match.range(at: 3).location == NSNotFound ? "" : ns.substring(with: match.range(at: 3))
                let decimal = fraction.isEmpty ? 0 : (Double(fraction) ?? 0) / pow(10, Double(fraction.count))
                guard minutes.isFinite, seconds < 60 else { continue }
                // Positive LRC offsets make lines appear earlier.
                timed.append((max(0, minutes * 60 + seconds + decimal - offset), line))
            }
        }
        if timed.isEmpty { return plain.enumerated().map { LyricsLine(id: $0.offset, time: nil, text: $0.element) } }
        return timed.sorted { $0.0 < $1.0 }.enumerated().map { LyricsLine(id: $0.offset, time: $0.element.0, text: $0.element.1) }
    }
    static func activeLine(_ lines: [LyricsLine], position: Double) -> Int? { lines.last { ($0.time ?? .infinity) <= position }?.id }
}
