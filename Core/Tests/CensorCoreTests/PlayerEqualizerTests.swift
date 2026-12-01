#if canImport(AVFoundation) && canImport(MediaToolbox)
import XCTest
import AVFoundation
import MediaToolbox
@testable import CensorCore

@MainActor
final class PlayerEqualizerTests: XCTestCase {
    func testRealAudioAssetReceivesTapAndSupportsLiveConfiguration() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        var data = Data()
        func text(_ value: String) { data.append(contentsOf: value.utf8) }
        func uint16(_ value: UInt16) { var value = value.littleEndian; withUnsafeBytes(of: &value) { data.append(contentsOf: $0) } }
        func uint32(_ value: UInt32) { var value = value.littleEndian; withUnsafeBytes(of: &value) { data.append(contentsOf: $0) } }
        let frames = 4410
        text("RIFF"); uint32(UInt32(36 + frames * 2)); text("WAVEfmt "); uint32(16)
        uint16(1); uint16(1); uint32(44100); uint32(88200); uint16(2); uint16(16)
        text("data"); uint32(UInt32(frames * 2))
        let toneStep: Double = 2.0 * Double.pi * 1000.0 / 44100.0
        for sample in 0..<frames {
            let amplitude: Double = sin(Double(sample) * toneStep) * 5000.0
            let value = Int16(amplitude)
            uint16(UInt16(bitPattern: value))
        }
        try data.write(to: url)
        let item = AVPlayerItem(url: url)
        let disabled = EQProcessingConfiguration(bands: [], preampDB: 0, enabled: false)
        let processor = try await PlayerEqualizer.attach(to: item, configuration: disabled)
        XCTAssertNotNil(item.audioMix?.inputParameters.first?.audioTapProcessor)
        processor.update(EQProcessingConfiguration(bands: [EQBand(frequency: 1000, gain: -6)], preampDB: 0, enabled: true))
        processor.reset()
        XCTAssertFalse(processor.isUnsupported)
        item.audioMix = nil
    }

    private let fixtureRate: Int32 = 48_000
    private let fixtureFrames = 48_000
    private var pcmSettings: [String: Any] {
        [AVFormatIDKey: kAudioFormatLinearPCM,
         AVSampleRateKey: Double(fixtureRate), AVNumberOfChannelsKey: 1,
         AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
         AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false]
    }

    private func writeWaveFixture(tone: Bool) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        var data = Data()
        func text(_ value: String) { data.append(contentsOf: value.utf8) }
        func uint16(_ value: UInt16) { var value = value.littleEndian; withUnsafeBytes(of: &value) { data.append(contentsOf: $0) } }
        func uint32(_ value: UInt32) { var value = value.littleEndian; withUnsafeBytes(of: &value) { data.append(contentsOf: $0) } }
        text("RIFF"); uint32(UInt32(36 + fixtureFrames * 2)); text("WAVEfmt "); uint32(16)
        uint16(1); uint16(1); uint32(UInt32(fixtureRate)); uint32(UInt32(fixtureRate * 2)); uint16(2); uint16(16)
        text("data"); uint32(UInt32(fixtureFrames * 2))
        let step: Double = 2.0 * Double.pi * 80.0 / Double(fixtureRate)
        var peak: Int16 = 0
        for frame in 0..<fixtureFrames {
            let amplitude: Double = tone ? sin(Double(frame) * step) * 16000.0 : 0.0
            let value = Int16(amplitude)
            peak = max(peak, abs(value))
            uint16(UInt16(bitPattern: value))
        }
        XCTAssertEqual(peak > 15_000, tone, "The generated source fixture itself must contain the intended PCM")
        try data.write(to: url)
        return url
    }

    private struct DecodedPCM {
        var frames = 0
        var peak: Float = 0
        var squareSum = 0.0
        var samples = 0
        var rms: Double { samples == 0 ? 0 : sqrt(squareSum / Double(samples)) }
    }

    private func decode(_ reader: AVAssetReader, output: AVAssetReaderOutput) throws -> DecodedPCM {
        reader.timeRange = CMTimeRange(start: .zero,
            duration: CMTime(value: CMTimeValue(fixtureFrames), timescale: fixtureRate))
        guard reader.canAdd(output) else {
            XCTFail("Reader must accept fixture PCM output")
            throw NSError(domain: "PlayerEqualizerTests", code: 1)
        }
        reader.add(output)
        guard reader.startReading() else {
            throw reader.error ?? NSError(domain: "PlayerEqualizerTests", code: 2)
        }
        var decoded = DecodedPCM()
        while let sample = output.copyNextSampleBuffer() {
            let frameCount = CMSampleBufferGetNumSamples(sample)
            decoded.frames += frameCount
            if frameCount == 0 { continue }
            let block = try XCTUnwrap(CMSampleBufferGetDataBuffer(sample), "Decoded PCM must expose its sample bytes")
            let count = CMBlockBufferGetDataLength(block)
            XCTAssertEqual(count % MemoryLayout<Float>.size, 0)
            if count == 0 { continue }
            var values = [Float](repeating: 0, count: count / MemoryLayout<Float>.size)
            let status = values.withUnsafeMutableBytes { bytes in
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count,
                    destination: bytes.baseAddress!)
            }
            XCTAssertEqual(status, noErr)
            for value in values {
                XCTAssertTrue(value.isFinite)
                decoded.peak = max(decoded.peak, abs(value))
                decoded.squareSum += Double(value) * Double(value)
            }
            decoded.samples += values.count
        }
        XCTAssertEqual(reader.status, .completed, reader.error?.localizedDescription ?? "Audio read did not complete")
        // AudioMixOutput may finish a 4096-frame render quantum with zero padding.
        // The requested media range must be covered, with less than one quantum
        // of padding; exact container frame count is not the render contract.
        XCTAssertGreaterThanOrEqual(decoded.frames, fixtureFrames)
        XCTAssertLessThan(decoded.frames, fixtureFrames + 4_096)
        return decoded
    }

    private func fixtureMix(item: AVPlayerItem, track: AVAssetTrack) throws -> AVAudioMix {
        let parameters = AVMutableAudioMixInputParameters(track: track)
        parameters.audioTapProcessor = try XCTUnwrap(item.audioMix?.inputParameters.first?.audioTapProcessor)
        // Make the fixture's gain explicit, independent of default-ramp setup.
        parameters.setVolume(1, at: .zero)
        let mix = AVMutableAudioMix()
        mix.inputParameters = [parameters]
        return mix
    }

    func testAVFoundationActuallyRendersThroughTapIntoMeterWithoutAnAudioDevice() async throws {
        let url = try writeWaveFixture(tone: true)
        defer { try? FileManager.default.removeItem(at: url) }
        let item = AVPlayerItem(url: url)
        let processor = try await PlayerEqualizer.attach(to: item,
            configuration: EQProcessingConfiguration(bands: [], preampDB: 0, enabled: false))
        let asset = item.asset
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let track = try XCTUnwrap(tracks.first)

        // A separate plain decoder proves that the WAV and converter produce
        // nonzero samples before an AudioMix/tap is involved.
        let baseline = try decode(AVAssetReader(asset: asset),
            output: AVAssetReaderTrackOutput(track: track, outputSettings: pcmSettings))
        XCTAssertGreaterThan(baseline.peak, 0.4)
        XCTAssertGreaterThan(baseline.rms, 0.3)
        XCTAssertEqual(processor.audioMeterDiagnostics.processedBlocks, 0)

        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderAudioMixOutput(audioTracks: [track], audioSettings: pcmSettings)
        output.audioMix = try fixtureMix(item: item, track: track)
        let mixed = try decode(reader, output: output)
        XCTAssertGreaterThan(mixed.peak, 0.4, "AudioMix/tap output must contain the actual decoded tone, not merely fresh silent callbacks")
        XCTAssertEqual(mixed.peak, baseline.peak, accuracy: 0.02)
        XCTAssertEqual(mixed.rms, baseline.rms, accuracy: 0.02)
        XCTAssertFalse(processor.isUnsupported, "The tap must accept the PCM format AVFoundation actually negotiates")
        let diagnostics = processor.audioMeterDiagnostics
        XCTAssertGreaterThan(diagnostics.processedBlocks, 0, "A retained tap without process callbacks must fail this test")
        XCTAssertGreaterThan(diagnostics.peakEnergy, 0.1, "Decoded AVFoundation audio must reach the C meter through the actual tap callback")
        XCTAssertGreaterThan(diagnostics.peakBass, 0.1)
        item.audioMix = nil
    }

    func testAVFoundationSilenceProducesFreshBlocksWithoutFalseEnergy() async throws {
        let url = try writeWaveFixture(tone: false)
        defer { try? FileManager.default.removeItem(at: url) }
        let item = AVPlayerItem(url: url)
        let processor = try await PlayerEqualizer.attach(to: item,
            configuration: EQProcessingConfiguration(bands: [], preampDB: 0, enabled: false))
        let asset = item.asset
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let track = try XCTUnwrap(tracks.first)
        let output = AVAssetReaderAudioMixOutput(audioTracks: [track], audioSettings: pcmSettings)
        output.audioMix = try fixtureMix(item: item, track: track)
        let decoded = try decode(AVAssetReader(asset: asset), output: output)
        XCTAssertEqual(decoded.peak, 0)
        let diagnostics = processor.audioMeterDiagnostics
        XCTAssertGreaterThan(diagnostics.processedBlocks, 0)
        XCTAssertEqual(diagnostics.peakEnergy, 0)
        XCTAssertEqual(diagnostics.peakBass, 0)
        XCTAssertEqual(processor.audioLevels.energy, 0)
        XCTAssertEqual(processor.audioLevels.bass, 0)
        processor.reset()
        item.audioMix = nil
    }
}
#endif
