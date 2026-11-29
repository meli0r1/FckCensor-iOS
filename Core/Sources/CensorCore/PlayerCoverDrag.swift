import Foundation

enum PlayerDragAxis: Equatable, Sendable { case horizontal, vertical }

struct PlayerCoverDrag: Equatable, Sendable {
    private(set) var axis: PlayerDragAxis?

    // One recognizer owns both actions. Its first clear direction stays fixed until release.
    @discardableResult
    mutating func update(x: Double, y: Double) -> PlayerDragAxis? {
        guard axis == nil else { return axis }
        guard x.isFinite, y.isFinite, max(abs(x), abs(y)) >= 12 else { return nil }
        if abs(x) > abs(y) * 1.3 { axis = .horizontal }
        else if abs(y) > abs(x) * 1.3 { axis = .vertical }
        return axis
    }

    func dismissalOffset(y: Double) -> Double {
        guard axis == .vertical, y.isFinite else { return 0 }
        return max(0, min(280, y))
    }

    func shouldDismiss(x: Double, y: Double, predictedY: Double) -> Bool {
        guard axis == .vertical, x.isFinite, y.isFinite, predictedY.isFinite,
              y > abs(x) * 1.2 else { return false }
        return y > 110 || (y > 40 && predictedY > 260)
    }
}
