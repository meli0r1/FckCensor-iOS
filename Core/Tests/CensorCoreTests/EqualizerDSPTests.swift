import Foundation
import XCTest
import CensorDSP
@testable import CensorCore

final class EqualizerDSPTests: XCTestCase {
    private let sampleRate = 48_000.0

    private final class Processor {
        let state: UnsafeMutableRawPointer

        init(bands: [FCKEQBand] = [], preamp: Float = 0, enabled: Bool = true) throws {
            state = try XCTUnwrap(FCKEQCreate(), "A lock-free DSP context must be available")
            FCKEQPrepare(state, 48_000)
            configure(bands: bands, preamp: preamp, enabled: enabled)
        }

        deinit { FCKEQDestroy(state) }

        func configure(bands: [FCKEQBand], preamp: Float = 0, enabled: Bool = true) {
            bands.withUnsafeBufferPointer {
                FCKEQConfigure(state, $0.baseAddress, UInt32($0.count), preamp, enabled)
            }
        }

        func render(_ samples: [Float], channels: UInt32 = 1) -> [Float] {
            precondition(channels > 0 && samples.count % Int(channels) == 0)
            let frames = UInt32(samples.count / Int(channels))
            var result = samples
            result.withUnsafeMutableBufferPointer {
                FCKEQProcessInterleaved(state, $0.baseAddress, frames, channels)
            }
            return result
        }

        func renderPlanar(left: [Float], right: [Float]) -> (left: [Float], right: [Float]) {
            precondition(left.count == right.count)
            let frames = UInt32(left.count)
            var left = left, right = right
            left.withUnsafeMutableBufferPointer { lhs in
                right.withUnsafeMutableBufferPointer { rhs in
                    let channels: [UnsafeMutablePointer<Float>?] = [lhs.baseAddress, rhs.baseAddress]
                    channels.withUnsafeBufferPointer {
                        FCKEQProcessPlanar(state, $0.baseAddress, frames, 2)
                    }
                }
            }
            return (left, right)
        }
    }

    private func band(type: Int32 = 0, frequency: Float = 1000, gain: Float = 0,
                      q: Float = 1, dynamic: Bool = false) -> FCKEQBand {
        var result = FCKEQBand()
        result.type = type; result.frequency = frequency; result.gain = gain; result.q = q
        result.dynamicEnabled = dynamic ? 1 : 0
        result.threshold = -24; result.ratio = 4; result.attackMS = 10; result.releaseMS = 120
        return result
    }

    private func sine(frequency: Double = 1000, amplitude: Double = 0.05,
                      frames: Int = 48_000, start: Int = 0) -> [Float] {
        (0..<frames).map { Float(amplitude * sin(2 * .pi * frequency * Double($0 + start) / sampleRate)) }
    }

    private func rms(_ samples: [Float]) -> Double {
        guard !samples.isEmpty else { return 0 }
        return sqrt(samples.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(samples.count))
    }

    private func measuredGain(_ output: [Float], inputAmplitude: Double) -> Double {
        20 * log10(rms(Array(output.suffix(24_000))) / (inputAmplitude / sqrt(2)))
    }

    func testBellBoostAndCutHaveTheRequestedGainAtCenterFrequency() throws {
        let input = sine()
        for gain in [Float(-9), Float(6)] {
            let processor = try Processor(bands: [band(gain: gain)])
            let output = processor.render(input)
            XCTAssertEqual(measuredGain(output, inputAmplitude: 0.05), Double(gain), accuracy: 0.2)
        }
    }

    func testFlatAndDisabledProfilesPreserveTheInput() throws {
        let input = sine(frequency: 731, amplitude: 0.4)
        let flat = try Processor(bands: [band(gain: 0)])
        XCTAssertEqual(flat.render(input), input)
        // Disabled processing must ignore a non-flat band and headroom setting.
        let disabled = try Processor(bands: [band(gain: 12)], preamp: -18, enabled: false)
        XCTAssertEqual(disabled.render(input), input)
    }

    func testStereoChannelsHaveIndependentFilterHistories() throws {
        let left = sine(amplitude: 0.1)
        var input: [Float] = []; input.reserveCapacity(left.count * 2)
        for value in left { input.append(value); input.append(0) }
        let processor = try Processor(bands: [band(gain: 6)])
        let output = processor.render(input, channels: 2)
        let rightPeak = stride(from: 1, to: output.count, by: 2).reduce(0.0) { max($0, abs(Double(output[$1]))) }
        let processedLeft = stride(from: 0, to: output.count, by: 2).map { output[$0] }
        XCTAssertEqual(rightPeak, 0)
        XCTAssertEqual(measuredGain(processedLeft, inputAmplitude: 0.1), 6, accuracy: 0.2)
    }

    func testPlanarAndInterleavedStereoProduceTheSameResult() throws {
        let left = sine(frequency: 1000, amplitude: 0.25, frames: 16_384)
        let right = sine(frequency: 230, amplitude: 0.07, frames: 16_384)
        var interleaved: [Float] = []; interleaved.reserveCapacity(left.count * 2)
        for i in left.indices { interleaved.append(left[i]); interleaved.append(right[i]) }
        let settings = [band(gain: -3), band(type: 1, frequency: 120, gain: 4, q: 0.7)]
        let a = try Processor(bands: settings), b = try Processor(bands: settings)
        let packed = a.render(interleaved, channels: 2)
        let planar = b.renderPlanar(left: left, right: right)
        XCTAssertEqual(stride(from: 0, to: packed.count, by: 2).map { packed[$0] }, planar.left)
        XCTAssertEqual(stride(from: 1, to: packed.count, by: 2).map { packed[$0] }, planar.right)
    }

    func testExtremeParametersAndNonFiniteInputCannotEscapeAsNonFiniteAudio() throws {
        var input = sine(frequency: 47, amplitude: 2, frames: 4096)
        for index in stride(from: 0, to: input.count, by: 17) { input[index] = .nan }
        for index in stride(from: 1, to: input.count, by: 29) { input[index] = .infinity }
        for type in Int32(0)...Int32(4) {
            var invalid = band(type: type, frequency: .nan, gain: .infinity, q: -100, dynamic: true)
            invalid.threshold = -.infinity; invalid.ratio = 0; invalid.attackMS = -1; invalid.releaseMS = .nan
            // More stages than the public maximum must be bounded by the DSP.
            let processor = try Processor(bands: Array(repeating: invalid, count: 24))
            let output = processor.render(input)
            XCTAssertTrue(output.allSatisfy { $0.isFinite && abs($0) <= 1 }, "Filter type \(type)")
        }
    }

    func testDynamicBellAttenuatesLoudBandButLeavesQuietBandUnchanged() throws {
        let settings = [band(dynamic: true)]
        let quietProcessor = try Processor(bands: settings), loudProcessor = try Processor(bands: settings)
        let quiet = quietProcessor.render(sine(amplitude: 0.005, frames: 96_000))
        let loud = loudProcessor.render(sine(amplitude: 0.5, frames: 96_000))
        XCTAssertEqual(measuredGain(quiet, inputAmplitude: 0.005), 0, accuracy: 0.15)
        XCTAssertLessThan(measuredGain(loud, inputAmplitude: 0.5), -6)
        XCTAssertGreaterThan(measuredGain(loud, inputAmplitude: 0.5), -24)

        // Headroom compensation follows the detector: it must not change its threshold.
        let compensated = try Processor(bands: settings, preamp: -12)
            .render(sine(amplitude: 0.5, frames: 96_000))
        XCTAssertEqual(measuredGain(compensated, inputAmplitude: 0.5) - measuredGain(loud, inputAmplitude: 0.5), -12, accuracy: 0.2)
    }

    func testDynamicDetectorLinksStereoGainWithoutMovingTheStereoImage() throws {
        let left = sine(amplitude: 0.5, frames: 96_000)
        var input: [Float] = []; input.reserveCapacity(left.count * 2)
        for value in left { input.append(value); input.append(value * 0.1) }
        let processor = try Processor(bands: [band(dynamic: true)])
        let output = processor.render(input, channels: 2)
        let lhs = stride(from: output.count - 48_000, to: output.count, by: 2).map { output[$0] }
        let rhs = stride(from: output.count - 47_999, to: output.count, by: 2).map { output[$0] }
        XCTAssertLessThan(rms(lhs), 0.5 / sqrt(2) * 0.6)
        XCTAssertEqual(rms(rhs) / rms(lhs), 0.1, accuracy: 0.0001)
    }

    func testBandChangesAreSmoothedAndResetClearsHistoryWithoutLosingSettings() throws {
        let processor = try Processor(bands: [band()])
        let warm = processor.render(sine(frames: 4096))
        processor.configure(bands: [band(gain: 12)])
        let changed = processor.render(sine(frames: 4096, start: 4096))
        let joined = [try XCTUnwrap(warm.last)] + changed
        let largestStep = zip(joined, joined.dropFirst()).reduce(0.0) { max($0, abs(Double($1.1 - $1.0))) }
        XCTAssertLessThan(largestStep, 0.04, "Changing gain should not jump immediately to the new amplitude")

        // Both prior blocks end at the control interval boundary. The request
        // must be consumed by the first subsequent render frame.
        FCKEQRequestReset(processor.state)
        let silence = processor.render(Array(repeating: 0, count: 1024))
        XCTAssertTrue(silence.allSatisfy { $0 == 0 })
        let resumed = processor.render(sine())
        XCTAssertEqual(measuredGain(resumed, inputAmplitude: 0.05), 12, accuracy: 0.2)
    }

    func testUnsupportedPCMStatusCanBeReadAndClearedOnFormatChange() throws {
        let processor = try Processor()
        FCKEQSetPCMFormat(processor.state, 48_000, 2, true, false)
        XCTAssertTrue(FCKEQIsUnsupported(processor.state))
        FCKEQSetPCMFormat(processor.state, 48_000, 2, true, true)
        XCTAssertFalse(FCKEQIsUnsupported(processor.state))
    }
}
