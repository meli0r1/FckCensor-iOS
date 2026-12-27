import Foundation
import XCTest
import CensorDSP
@testable import CensorCore

final class PlaybackAudioLevelsTests: XCTestCase {
    private final class Meter {
        let state: UnsafeMutableRawPointer
        init() throws {
            state = try XCTUnwrap(FCKEQCreate())
            FCKEQPrepare(state, 48_000)
            FCKEQConfigure(state, nil, 0, 0, false)
        }
        deinit { FCKEQDestroy(state) }
        var levels: FCKAudioLevels { FCKEQReadAudioLevels(state) }
        @discardableResult
        func render(_ samples: [Float], channels: UInt32 = 1) -> [Float] {
            var samples = samples
            let frames = UInt32(samples.count / Int(channels))
            samples.withUnsafeMutableBufferPointer {
                FCKEQProcessInterleaved(state, $0.baseAddress, frames, channels)
            }
            return samples
        }
        func planar(_ left: [Float], _ right: [Float]) {
            var left = left, right = right
            let frames = UInt32(left.count)
            left.withUnsafeMutableBufferPointer { lhs in
                right.withUnsafeMutableBufferPointer { rhs in
                    let pointers = [lhs.baseAddress, rhs.baseAddress]
                    pointers.withUnsafeBufferPointer {
                        FCKEQProcessPlanar(state, $0.baseAddress, frames, 2)
                    }
                }
            }
        }
    }

    private func sine(_ hz: Double = 80, frames: Int = 24_000, start: Int = 0) -> [Float] {
        (0..<frames).map { Float(0.5 * sin(2 * .pi * hz * Double($0 + start) / 48_000)) }
    }

    func testMeterReadsSilenceThenTracksPCMWithEQDisabledWithoutChangingAudio() throws {
        let meter = try Meter()
        XCTAssertEqual(meter.levels.energy, 0)
        XCTAssertEqual(meter.levels.bass, 0)
        XCTAssertEqual(meter.levels.beat, 0)
        let before = meter.levels.sequence
        let input = sine()
        XCTAssertEqual(meter.render(input), input)
        XCTAssertGreaterThan(meter.levels.energy, 0.5)
        XCTAssertGreaterThan(meter.levels.bass, 0.5)
        XCTAssertNotEqual(meter.levels.sequence, before)
        let sequence = meter.levels.sequence
        XCTAssertEqual(meter.levels.sequence, sequence, "Reading must not pretend another PCM block was rendered")
    }

    func testBassDetectorDistinguishesLowFromHighFrequenciesAtEqualVolume() throws {
        let bass = try Meter(), treble = try Meter()
        bass.render(sine())
        treble.render(sine(4_000))
        XCTAssertGreaterThan(bass.levels.bass, treble.levels.bass * 20)
        XCTAssertEqual(bass.levels.energy, treble.levels.energy, accuracy: 0.05)
    }

    func testAnalysisFollowsTheProcessedEQOutputRatherThanTheUnfilteredInput() throws {
        let flat = try Meter(), cut = try Meter()
        var band = FCKEQBand()
        band.type = 0; band.frequency = 80; band.gain = -12; band.q = 1
        FCKEQConfigure(cut.state, &band, 1, 0, true)
        let samples = sine(frames: 48_000)
        flat.render(samples); cut.render(samples)
        XCTAssertLessThan(cut.levels.energy, flat.levels.energy * 0.4)
        XCTAssertLessThan(cut.levels.bass, flat.levels.bass * 0.5)
    }

    func testBassPulseProducesAnOnsetThatDecaysInSilenceAndRetriggers() throws {
        let meter = try Meter()
        meter.render(Array(repeating: 0, count: 9_600))
        func pulse() -> Float {
            var peak: Float = 0
            for start in stride(from: 0, to: 4_096, by: 256) {
                meter.render(sine(frames: 256, start: start))
                peak = max(peak, meter.levels.beat)
            }
            return peak
        }
        XCTAssertGreaterThan(pulse(), 0.5)
        meter.render(Array(repeating: 0, count: 24_000))
        XCTAssertLessThan(meter.levels.beat, 0.05)
        XCTAssertLessThan(meter.levels.energy, 0.1)
        XCTAssertGreaterThan(pulse(), 0.5)
    }

    func testStereoPhaseCannotCancelEnergyAndPlanarMatchesInterleaved() throws {
        let left = sine(frames: 4_096), right = left.map { -$0 }
        var samples: [Float] = []
        for index in left.indices { samples.append(left[index]); samples.append(right[index]) }
        let packed = try Meter(), planar = try Meter()
        packed.render(samples, channels: 2)
        planar.planar(left, right)
        XCTAssertGreaterThan(packed.levels.energy, 0.5)
        XCTAssertGreaterThan(packed.levels.bass, 0.5)
        XCTAssertEqual(packed.levels.energy, planar.levels.energy, accuracy: 0.00001)
        XCTAssertEqual(packed.levels.bass, planar.levels.bass, accuracy: 0.00001)
        XCTAssertEqual(packed.levels.beat, planar.levels.beat, accuracy: 0.00001)
    }

    func testResetAndUnsupportedFormatClearThePublishedMeterAndNonFiniteSamplesStayBounded() throws {
        let meter = try Meter()
        let extreme: [Float] = [.nan, .infinity, -.infinity, .greatestFiniteMagnitude, -.greatestFiniteMagnitude]
        meter.render(Array(repeating: extreme, count: 100).flatMap { $0 })
        for value in [meter.levels.energy, meter.levels.bass, meter.levels.beat] {
            XCTAssertTrue(value.isFinite && value >= 0 && value <= 1)
        }
        FCKEQReset(meter.state)
        XCTAssertEqual(meter.levels.energy, 0)
        XCTAssertEqual(meter.levels.bass, 0)
        XCTAssertEqual(meter.levels.beat, 0)
        meter.render(sine())
        XCTAssertGreaterThan(meter.levels.energy, 0)
        FCKEQSetPCMFormat(meter.state, 48_000, 2, true, false)
        XCTAssertEqual(meter.levels.energy, 0)
        XCTAssertEqual(meter.levels.bass, 0)
        XCTAssertEqual(meter.levels.beat, 0)
    }

    func testLifetimeDiagnosticsOnlyCountRealBlocksAndSurviveReset() throws {
        let meter = try Meter()
        XCTAssertEqual(FCKEQReadAudioMeterDiagnostics(meter.state).processedBlocks, 0)
        meter.render(sine())
        let rendered = FCKEQReadAudioMeterDiagnostics(meter.state)
        XCTAssertEqual(rendered.processedBlocks, 1)
        XCTAssertGreaterThan(rendered.peakEnergy, 0.1)
        XCTAssertGreaterThan(rendered.peakBass, 0.1)
        FCKEQReset(meter.state)
        XCTAssertEqual(meter.levels.energy, 0)
        let reset = FCKEQReadAudioMeterDiagnostics(meter.state)
        XCTAssertEqual(reset.processedBlocks, rendered.processedBlocks)
        XCTAssertEqual(reset.peakEnergy, rendered.peakEnergy)
        XCTAssertEqual(reset.peakBass, rendered.peakBass)
    }

    func testSourceFailuresAndTapReprepareRemainObservableWithoutChangingPCM() throws {
        let meter = try Meter()
        let initial = FCKEQReadAudioMeterDiagnostics(meter.state)
        XCTAssertEqual(initial.sourceErrors, 0)
        XCTAssertEqual(initial.lastSourceError, 0)
        XCTAssertEqual(initial.prepareCount, 0, "Default DSP initialization is not a tap prepare callback")
        XCTAssertEqual(initial.unprepareCount, 0)

        FCKEQSetPCMFormat(meter.state, 48_000, 1, false, true)
        let samples = sine(frames: 4_096)
        XCTAssertEqual(meter.render(samples), samples)
        FCKEQRecordSourceError(meter.state, -50)
        FCKEQRecordSourceError(meter.state, 0)
        FCKEQUnprepare(meter.state)
        FCKEQReset(meter.state)
        XCTAssertEqual(meter.levels.energy, 0)

        let unprepared = FCKEQReadAudioMeterDiagnostics(meter.state)
        XCTAssertEqual(unprepared.sourceErrors, 1)
        XCTAssertEqual(unprepared.lastSourceError, -50)
        XCTAssertEqual(unprepared.prepareCount, 1)
        XCTAssertEqual(unprepared.unprepareCount, 1)
        XCTAssertEqual(unprepared.processedBlocks, 1)
        XCTAssertGreaterThan(unprepared.peakEnergy, 0)

        FCKEQSetPCMFormat(meter.state, 44_100, 1, false, true)
        XCTAssertEqual(meter.render(samples), samples)
        let recovered = FCKEQReadAudioMeterDiagnostics(meter.state)
        XCTAssertEqual(recovered.prepareCount, 2)
        XCTAssertEqual(recovered.unprepareCount, 1)
        XCTAssertEqual(recovered.sourceErrors, 1)
        XCTAssertEqual(recovered.lastSourceError, -50, "A recovered source must not erase the earlier failure")
        XCTAssertEqual(recovered.processedBlocks, 2)
    }

    func testPublicAnimationSnapshotSanitizesInvalidOrOutOfRangeValues() {
        let values = PlaybackAudioLevels(energy: .infinity, bass: -1, beat: 5, sequence: 42)
        XCTAssertEqual(values.energy, 0)
        XCTAssertEqual(values.bass, 0)
        XCTAssertEqual(values.beat, 1)
        XCTAssertEqual(values.sequence, 42)
        XCTAssertEqual(PlaybackAudioLevels.silence, PlaybackAudioLevels())
    }
}
