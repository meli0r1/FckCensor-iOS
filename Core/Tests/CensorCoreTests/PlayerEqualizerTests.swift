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

    func testAVFoundationActuallyRendersThroughTapIntoMeterWithoutAnAudioDevice() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        var data = Data()
        func text(_ value: String) { data.append(contentsOf: value.utf8) }
        func uint16(_ value: UInt16) { var value = value.littleEndian; withUnsafeBytes(of: &value) { data.append(contentsOf: $0) } }
        func uint32(_ value: UInt32) { var value = value.littleEndian; withUnsafeBytes(of: &value) { data.append(contentsOf: $0) } }
        let rate = 48_000, frames = 96_000
        text("RIFF"); uint32(UInt32(36 + frames * 2)); text("WAVEfmt "); uint32(16)
        uint16(1); uint16(1); uint32(UInt32(rate)); uint32(UInt32(rate * 2)); uint16(2); uint16(16)
        text("data"); uint32(UInt32(frames * 2))
        let toneStep: Double = 2.0 * Double.pi * 80.0 / Double(rate)
        for frame in 0..<frames {
            // Audible bass, followed by a full second of silence to exercise the
            // render-side release/reset instead of merely checking tap attachment.
            let amplitude: Double = sin(Double(frame) * toneStep) * 16000.0
            let value: Int16 = frame < rate ? Int16(amplitude) : 0
            uint16(UInt16(bitPattern: value))
        }
        try data.write(to: url)
        let item = AVPlayerItem(url: url)
        let processor = try await PlayerEqualizer.attach(to: item,
            configuration: EQProcessingConfiguration(bands: [], preampDB: 0, enabled: false))
        let asset = item.asset
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false
        ])
        output.audioMix = item.audioMix
        XCTAssertTrue(reader.canAdd(output))
        reader.add(output)
        XCTAssertTrue(reader.startReading(), reader.error?.localizedDescription ?? "Reader failed to start")
        var decodedFrames = 0
        while let sample = output.copyNextSampleBuffer() {
            decodedFrames += CMSampleBufferGetNumSamples(sample)
        }
        XCTAssertEqual(reader.status, .completed, reader.error?.localizedDescription ?? "Audio read did not complete")
        XCTAssertEqual(decodedFrames, frames)
        XCTAssertFalse(processor.isUnsupported, "The tap must accept the PCM format AVFoundation actually negotiates")
        // Reader decoding can run ahead and unprepare can clear the last live
        // snapshot before this actor polls it. Lifetime render counters make
        // this assertion independent of callback/read-ahead scheduling.
        let diagnostics = processor.audioMeterDiagnostics
        XCTAssertGreaterThan(diagnostics.processedBlocks, 0, "A retained tap without process callbacks must fail this test")
        XCTAssertGreaterThan(diagnostics.peakEnergy, 0.1, "Decoded AVFoundation audio must reach the C meter through the actual tap callback")
        XCTAssertGreaterThan(diagnostics.peakBass, 0.1)
        XCTAssertLessThan(processor.audioLevels.energy, 0.02, "Trailing silence/unprepare must clear previously audible levels")
        XCTAssertLessThan(processor.audioLevels.bass, 0.02)
        item.audioMix = nil
    }

}
#endif
