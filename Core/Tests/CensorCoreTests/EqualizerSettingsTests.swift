import XCTest
@testable import CensorCore

final class EqualizerSettingsTests: XCTestCase {
    func testFlatAndDisabledProfilesHaveUnityResponseAndNoPreamp() {
        let settings = EqualizerSettings()
        XCTAssertFalse(settings.configuration(for: "1").enabled)
        XCTAssertEqual(settings.configuration(for: "1").preampDB, 0)
        XCTAssertEqual(EQResponse.decibels(at: 1000, bands: [EQBand()]), 0, accuracy: 0.000001)
    }
    func testBellCentreMatchesRequestedGainAndCutPreservesOtherFrequencies() {
        let boost = EQBand(frequency: 1000, gain: 6, q: 2)
        XCTAssertEqual(EQResponse.decibels(at: 1000, band: boost), 6, accuracy: 0.001)
        let cut = EQBand(frequency: 1000, gain: -9, q: 2)
        XCTAssertEqual(EQResponse.decibels(at: 1000, band: cut), -9, accuracy: 0.001)
        XCTAssertGreaterThan(EQResponse.decibels(at: 100, band: cut), -0.5)
    }
    func testShelvesAndCutFiltersHaveCorrectSides() {
        let low = EQBand(type: .lowShelf, frequency: 500, gain: 6, q: 0.707)
        XCTAssertGreaterThan(EQResponse.decibels(at: 30, band: low), 5.9)
        XCTAssertLessThan(abs(EQResponse.decibels(at: 10000, band: low)), 0.1)
        let high = EQBand(type: .highShelf, frequency: 2000, gain: -6, q: 0.707)
        XCTAssertLessThan(EQResponse.decibels(at: 16000, band: high), -5.9)
        XCTAssertLessThan(abs(EQResponse.decibels(at: 50, band: high)), 0.1)
        XCTAssertLessThan(EQResponse.decibels(at: 50, band: EQBand(type: .highPass, frequency: 1000, q: 0.707)), -40)
        XCTAssertLessThan(EQResponse.decibels(at: 16000, band: EQBand(type: .lowPass, frequency: 1000, q: 0.707)), -40)
    }
    func testCompositionUsesSharedGlobalAndOnlySelectedTrackProfile() throws {
        var settings = EqualizerSettings(); settings.globalEnabled = true; settings.globalGains[2] = 3
        settings.tracks["one"] = EQTrackProfile(enabled: true, bands: [EQBand(frequency: 1000, gain: -6)])
        settings.tracks["two"] = EQTrackProfile(enabled: false, bands: [EQBand(frequency: 1000, gain: 9)])
        XCTAssertEqual(settings.configuration(for: "one").bands.count, 7)
        XCTAssertEqual(settings.configuration(for: "two").bands.count, 6)
        XCTAssertEqual(EQResponse.decibels(at: 1000, bands: settings.configuration(for: "one").bands), -3, accuracy: 0.001)
        let decoded = try JSONDecoder().decode(EqualizerSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(decoded, settings)
        var reset = decoded; reset.tracks.removeValue(forKey: "one")
        XCTAssertEqual(reset.tracks["two"], settings.tracks["two"])
        XCTAssertEqual(reset.globalGains, settings.globalGains)
    }
    func testNormalizationBoundsCorruptValuesAndDuplicateBandIdentity() {
        let id = UUID()
        let bad = EQBand(id: id, type: .lowShelf, frequency: .nan, gain: .infinity, q: -5, dynamic: true,
            threshold: -100, ratio: 100, attack: -1, release: .nan)
        let fixed = bad.normalized()
        XCTAssertEqual(fixed.frequency, 1000); XCTAssertEqual(fixed.gain, 0); XCTAssertEqual(fixed.q, 0.1)
        XCTAssertFalse(fixed.dynamic); XCTAssertEqual(fixed.threshold, -60); XCTAssertEqual(fixed.ratio, 12)
        XCTAssertEqual(fixed.attack, 1); XCTAssertEqual(fixed.release, 180)
        let profile = EQTrackProfile(enabled: true, bands: [bad, bad] + (0..<20).map { _ in EQBand() }).normalized()
        XCTAssertEqual(profile.bands.count, 8)
        XCTAssertEqual(Set(profile.bands.map(\.id)).count, 8)
        var settings = EqualizerSettings(); settings.globalGains = [99, .nan]
        XCTAssertEqual(settings.normalized().globalGains, [12, 0, 0, 0, 0, 0])
    }
    func testSixGlobalCentersPresetsAndStableBandIdentity() {
        let centers: [Double] = [60, 250, 1000, 5000, 10000, 12000]
        XCTAssertEqual(EqualizerSettings.frequencies, centers)
        XCTAssertEqual(EqualizerSettings().globalGains.count, 6)
        for preset in EQPreset.allCases {
            XCTAssertEqual(preset.gains.count, 6)
            var settings = EqualizerSettings(); settings.globalEnabled = true; settings.globalGains = preset.gains
            let configuration = settings.configuration(for: "song")
            XCTAssertEqual(configuration.bands.map(\.frequency), centers)
            XCTAssertEqual(configuration.bands.map(\.gain), preset.gains)
            XCTAssertEqual(Set(configuration.bands.map(\.id)).count, 6)
            XCTAssertEqual(configuration.bands.map(\.id), settings.configuration(for: "another").bands.map(\.id))
        }
    }
    func testLegacyTenBandJSONMigratesByLogFrequencyAndPreservesTrackProfile() throws {
        var legacy = EqualizerSettings()
        legacy.globalEnabled = true
        legacy.globalGains = [-6, -4, -2, 0, 2, 4, 6, 8, 10, 12]
        legacy.tracks["song"] = EQTrackProfile(enabled: true, bands: [EQBand(frequency: 777, gain: -3, q: 2, dynamic: true)])
        let data = try JSONEncoder().encode(legacy)
        let decoded = try JSONDecoder().decode(EqualizerSettings.self, from: data)
        let migrated = decoded.normalized()
        let expected = [-4 + 2 * log2(60.0 / 63), 0, 4, 8 + 2 * log2(5000.0 / 4000),
            10 + 2 * log2(10000.0 / 8000), 10 + 2 * log2(12000.0 / 8000)]
        XCTAssertEqual(migrated.globalGains.count, 6)
        for (actual, expected) in zip(migrated.globalGains, expected) { XCTAssertEqual(actual, expected, accuracy: 0.000001) }
        XCTAssertTrue(migrated.globalEnabled)
        XCTAssertEqual(migrated.tracks, legacy.tracks)
        XCTAssertEqual(migrated.normalized(), migrated)
        // Playback is safe even if a decoded legacy object has not yet been normalized by storage.
        XCTAssertEqual(decoded.configuration(for: "song"), migrated.configuration(for: "song"))
        let roundTrip = try JSONDecoder().decode(EqualizerSettings.self, from: JSONEncoder().encode(migrated)).normalized()
        XCTAssertEqual(roundTrip, migrated)
    }
    func testSavedSixBandGainsRemainUnchangedAndCorruptLegacyValuesStayBounded() {
        var settings = EqualizerSettings(); settings.globalGains = [1, -2, 3, -4, 5, -6]
        XCTAssertEqual(settings.normalized().globalGains, settings.globalGains)
        settings.globalGains = [99, .nan, -.infinity, -99, 50, 0, 2, 4, .infinity, 99]
        let fixed = settings.normalized()
        XCTAssertEqual(fixed.globalGains.count, 6)
        XCTAssertTrue(fixed.globalGains.allSatisfy { $0.isFinite && (-12...12).contains($0) })
        XCTAssertEqual(fixed.normalized(), fixed)
    }
    func testHeadroomFollowsSummedCurveInsteadOfAddingEveryBoost() {
        let bands = [EQBand(frequency: 100, gain: 6, q: 2), EQBand(frequency: 8000, gain: 6, q: 2)]
        let headroom = EQResponse.headroomDB(bands: bands)
        XCTAssertLessThan(headroom, -6)
        XCTAssertGreaterThan(headroom, -8)
        for point in (0...100).map({ 20 * pow(1000, Double($0) / 100) }) {
            XCTAssertLessThanOrEqual(EQResponse.decibels(at: point, bands: bands) + headroom, 0.01)
        }
        XCTAssertEqual(EQResponse.headroomDB(bands: [EQBand(gain: -6)]), 0)
    }
    func testResponseIsFiniteAtLowSampleRatesAndExtremeValidSettings() {
        for type in EQFilterType.allCases {
            let band = EQBand(type: type, frequency: 20000, gain: 12, q: 12)
            for sampleRate in [8000.0, 44100, 48000, 96000] {
                for frequency in [20.0, 1000, 20000] { XCTAssertTrue(EQResponse.decibels(at: frequency, band: band, sampleRate: sampleRate).isFinite) }
            }
        }
    }
}
