import Foundation

enum CrossfadeCurve {
    static func gains(elapsed: Double, duration: Double) -> (outgoing: Float, incoming: Float) {
        guard duration > 0 else { return (0, 1) }
        let progress = min(1, max(0, elapsed / duration))
        // Equal-power curve avoids a volume dip halfway through the transition.
        let angle = progress * .pi / 2
        return (Float(cos(angle)), Float(sin(angle)))
    }
}
