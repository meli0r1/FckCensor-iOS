import Foundation

enum TrackSwipeDirection: Equatable, Sendable { case next, previous }

// Shared by the compact card and the expanded player's cover carousel.
enum PlayerSwipe {
    static func isHorizontal(x: Double, y: Double) -> Bool {
        x.isFinite && y.isFinite && abs(x) >= 12 && abs(x) > abs(y) * 1.3
    }

    // Valid pages follow the finger directly. Queue boundaries have a short, elastic pull.
    static func offset(x: Double, width: Double, hasPrevious: Bool, hasNext: Bool) -> Double {
        guard x.isFinite, width.isFinite, width > 0 else { return 0 }
        let hasPage = x < 0 ? hasNext : hasPrevious
        if hasPage { return max(-width, min(width, x)) }
        let limit = min(42, width * 0.14)
        return (x < 0 ? -1 : 1) * limit * (abs(x) / (abs(x) + 80))
    }

    static func destination(x: Double, y: Double, predictedX: Double, width: Double,
                            hasPrevious: Bool, hasNext: Bool) -> TrackSwipeDirection? {
        guard isHorizontal(x: x, y: y), width.isFinite, width > 0, predictedX.isFinite else { return nil }
        let direction: TrackSwipeDirection = x < 0 ? .next : .previous
        guard direction == .next ? hasNext : hasPrevious else { return nil }
        // A release moving back through the origin cancels, rather than choosing the other song.
        guard predictedX == 0 || (predictedX < 0) == (x < 0) else { return nil }
        let threshold = max(64, min(110, width * 0.28))
        let draggedFar = abs(x) >= threshold
        let flicked = abs(x) >= 28 && abs(predictedX) >= width * 0.52
        return draggedFar || flicked ? direction : nil
    }
}
