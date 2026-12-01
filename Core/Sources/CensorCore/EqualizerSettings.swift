import Foundation

enum EQFilterType: String, Codable, CaseIterable, Identifiable, Sendable {
    case bell, lowShelf, highShelf, lowPass, highPass
    var id: String { rawValue }
    var title: String {
        switch self {
        case .bell: return "Колокол"
        case .lowShelf: return "Низкая полка"
        case .highShelf: return "Высокая полка"
        case .lowPass: return "Срез высоких"
        case .highPass: return "Срез низких"
        }
    }
    var usesGain: Bool { self != .lowPass && self != .highPass }
}

struct EQBand: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    var type = EQFilterType.bell
    var frequency = 1000.0
    var gain = 0.0
    var q = 1.0
    var dynamic = false
    var threshold = -24.0
    var ratio = 2.0
    var attack = 20.0
    var release = 180.0

    func normalized() -> EQBand {
        var band = self
        band.frequency = EQLimits.clamp(frequency, 20...20000, fallback: 1000)
        band.gain = type.usesGain ? EQLimits.clamp(gain, -12...12, fallback: 0) : 0
        band.q = EQLimits.clamp(q, 0.1...12, fallback: 1)
        band.dynamic = dynamic && type == .bell
        band.threshold = EQLimits.clamp(threshold, -60...0, fallback: -24)
        band.ratio = EQLimits.clamp(ratio, 1...12, fallback: 2)
        band.attack = EQLimits.clamp(attack, 1...200, fallback: 20)
        band.release = EQLimits.clamp(release, 20...2000, fallback: 180)
        return band
    }
}

enum EQLimits {
    static func clamp(_ value: Double, _ range: ClosedRange<Double>, fallback: Double) -> Double {
        value.isFinite ? min(range.upperBound, max(range.lowerBound, value)) : fallback
    }
}

struct EQTrackProfile: Codable, Equatable, Sendable {
    var enabled = false
    var bands: [EQBand] = []
    func normalized() -> EQTrackProfile {
        var seen = Set<UUID>()
        return EQTrackProfile(enabled: enabled, bands: Array(bands.filter { seen.insert($0.id).inserted }.prefix(8)).map { $0.normalized() })
    }
}

struct EQProcessingConfiguration: Equatable, Sendable {
    var bands: [EQBand]
    var preampDB: Double
    var enabled: Bool
}

struct EqualizerSettings: Codable, Equatable, Sendable {
    static let frequencies: [Double] = [60, 250, 1000, 5000, 10000, 12000]
    private static let legacyFrequencies: [Double] = [31.5, 63, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
    private static let globalBandIDs: [UUID] = frequencies.map { frequency in
        let suffix = String(Int(frequency))
        return UUID(uuidString: "00000000-0000-0000-0000-" + String(repeating: "0", count: 12 - suffix.count) + suffix)!
    }
    var globalEnabled = false
    var globalGains = [Double](repeating: 0, count: EqualizerSettings.frequencies.count)
    var tracks: [String: EQTrackProfile] = [:]

    func normalized() -> EqualizerSettings {
        var next = self
        next.globalGains = Self.normalizedGlobalGains(globalGains)
        next.tracks = Dictionary(uniqueKeysWithValues: tracks.filter { !$0.key.isEmpty && $0.key.count <= 200 }.prefix(10000).map { ($0.key, $0.value.normalized()) })
        return next
    }

    static func normalizedGlobalGains(_ gains: [Double]) -> [Double] {
        let safe = gains.map { EQLimits.clamp($0, -12...12, fallback: 0) }
        guard gains.count == legacyFrequencies.count else {
            return frequencies.indices.map { safe.indices.contains($0) ? safe[$0] : 0 }
        }
        // Versions through 0.7.0 stored ten graphic bands without frequency
        // metadata. Preserve their curve at the new centers instead of simply
        // assigning the first six gains to unrelated frequencies.
        return frequencies.map { frequency in
            guard let upper = legacyFrequencies.firstIndex(where: { $0 >= frequency }) else { return safe.last ?? 0 }
            guard upper > 0 else { return safe[0] }
            let lower = upper - 1
            let fraction = log(frequency / legacyFrequencies[lower]) / log(legacyFrequencies[upper] / legacyFrequencies[lower])
            return safe[lower] + (safe[upper] - safe[lower]) * fraction
        }
    }

    func configuration(for trackID: String, sampleRate: Double = 48000) -> EQProcessingConfiguration {
        var bands: [EQBand] = []
        if globalEnabled {
            let gains = Self.normalizedGlobalGains(globalGains)
            bands = Self.frequencies.enumerated().map { index, frequency in
                EQBand(id: Self.globalBandIDs[index],
                    frequency: frequency, gain: gains[index], q: 1.4).normalized()
            }
        }
        let track = tracks[trackID]?.normalized() ?? EQTrackProfile()
        if track.enabled { bands += track.bands }
        let enabled = globalEnabled || track.enabled && !track.bands.isEmpty
        return EQProcessingConfiguration(bands: bands, preampDB: enabled ? EQResponse.headroomDB(bands: bands, sampleRate: sampleRate) : 0, enabled: enabled)
    }
}

enum EQPreset: String, CaseIterable, Identifiable {
    case flat, bass, vocal, clear
    var id: String { rawValue }
    var title: String {
        switch self { case .flat: return "Ровно"; case .bass: return "Бас"; case .vocal: return "Вокал"; case .clear: return "Ясность" }
    }
    var gains: [Double] {
        switch self {
        case .flat: return [Double](repeating: 0, count: EqualizerSettings.frequencies.count)
        case .bass: return [5, 0, -1, 1, 2, 2]
        case .vocal: return [-1, 1, 4, 1, 0, -1]
        case .clear: return [0, -2, 2, 3, 2, 1]
        }
    }
}

// RBJ biquad response, shared by the graph and automatic gain compensation.
enum EQResponse {
    static func decibels(at frequency: Double, bands: [EQBand], sampleRate: Double = 48000) -> Double {
        bands.reduce(0) { $0 + decibels(at: frequency, band: $1, sampleRate: sampleRate) }
    }
    static func decibels(at frequency: Double, band input: EQBand, sampleRate: Double = 48000) -> Double {
        let band = input.normalized()
        if band.type.usesGain && abs(band.gain) < 0.000001 { return 0 }
        let rate = sampleRate.isFinite && sampleRate >= 1000 ? sampleRate : 48000
        let centre = min(band.frequency, rate * 0.45)
        let w = 2 * Double.pi * centre / rate, c = cos(w), a = sin(w) / (2 * band.q)
        let gain = pow(10, band.gain / 40), root = 2 * sqrt(gain) * a
        let b0: Double, b1: Double, b2: Double, a0: Double, a1: Double, a2: Double
        switch band.type {
        case .bell:
            b0 = 1 + a * gain; b1 = -2 * c; b2 = 1 - a * gain
            a0 = 1 + a / gain; a1 = -2 * c; a2 = 1 - a / gain
        case .lowPass:
            b0 = (1 - c) / 2; b1 = 1 - c; b2 = b0
            a0 = 1 + a; a1 = -2 * c; a2 = 1 - a
        case .highPass:
            b0 = (1 + c) / 2; b1 = -(1 + c); b2 = b0
            a0 = 1 + a; a1 = -2 * c; a2 = 1 - a
        case .lowShelf:
            b0 = gain * ((gain + 1) - (gain - 1) * c + root)
            b1 = 2 * gain * ((gain - 1) - (gain + 1) * c)
            b2 = gain * ((gain + 1) - (gain - 1) * c - root)
            a0 = (gain + 1) + (gain - 1) * c + root
            a1 = -2 * ((gain - 1) + (gain + 1) * c)
            a2 = (gain + 1) + (gain - 1) * c - root
        case .highShelf:
            b0 = gain * ((gain + 1) + (gain - 1) * c + root)
            b1 = -2 * gain * ((gain - 1) + (gain + 1) * c)
            b2 = gain * ((gain + 1) + (gain - 1) * c - root)
            a0 = (gain + 1) - (gain - 1) * c + root
            a1 = 2 * ((gain - 1) - (gain + 1) * c)
            a2 = (gain + 1) - (gain - 1) * c - root
        }
        let evaluation = EQLimits.clamp(frequency, 1...(rate * 0.499), fallback: 1000)
        let t = 2 * Double.pi * evaluation / rate
        let nr = b0 + b1 * cos(t) + b2 * cos(2 * t), ni = -b1 * sin(t) - b2 * sin(2 * t)
        let dr = a0 + a1 * cos(t) + a2 * cos(2 * t), di = -a1 * sin(t) - a2 * sin(2 * t)
        let magnitudeSquared = max(1e-24, (nr * nr + ni * ni) / max(1e-24, dr * dr + di * di))
        let db = 10 * log10(magnitudeSquared)
        return db.isFinite ? db : 0
    }
    static func headroomDB(bands: [EQBand], sampleRate: Double = 48000) -> Double {
        guard !bands.isEmpty else { return 0 }
        var points = (0...256).map { 20 * pow(1000, Double($0) / 256) }
        points += bands.map { $0.normalized().frequency }
        let peak = points.reduce(0.0) { max($0, decibels(at: $1, bands: bands, sampleRate: sampleRate)) }
        return peak > 0.01 ? -min(120, peak + 0.35) : 0
    }
}
