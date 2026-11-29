import Foundation

struct AudioByteRange: Equatable {
    let start: Int64
    let end: Int64 // inclusive HTTP endpoint
    let total: Int64
    var count: Int64 { end - start + 1 }

    static func parse(_ value: String) -> AudioByteRange? {
        let parts = value.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ")
        guard parts.count == 2, parts[0].lowercased() == "bytes" else { return nil }
        let rangeAndTotal = parts[1].split(separator: "/")
        guard rangeAndTotal.count == 2, let total = Int64(rangeAndTotal[1]), total > 0 else { return nil }
        let bounds = rangeAndTotal[0].split(separator: "-")
        guard bounds.count == 2, let start = Int64(bounds[0]), let end = Int64(bounds[1]),
              start >= 0, end >= start, end < total else { return nil }
        return AudioByteRange(start: start, end: end, total: total)
    }

    static func chunk(containing offset: Int64, total: Int64, size: Int64) -> AudioByteRange? {
        guard offset >= 0, offset < total, size > 0 else { return nil }
        let start = offset / size * size
        return AudioByteRange(start: start, end: start + min(size, total - start) - 1, total: total)
    }
}
