/// A lock-free snapshot of the PCM currently passing through the audio tap.
/// Values are normalized for animation, not calibrated loudness measurements.
public struct PlaybackAudioLevels: Equatable, Sendable {
    public var energy: Double
    public var bass: Double
    public var beat: Double
    /// Advances after a rendered PCM block; a host can suppress stale snapshots.
    public var sequence: UInt32

    public init(energy: Double = 0, bass: Double = 0, beat: Double = 0, sequence: UInt32 = 0) {
        self.energy = Self.normalized(energy)
        self.bass = Self.normalized(bass)
        self.beat = Self.normalized(beat)
        self.sequence = sequence
    }

    public static let silence = PlaybackAudioLevels()

    private static func normalized(_ value: Double) -> Double {
        value.isFinite ? min(1, max(0, value)) : 0
    }
}
