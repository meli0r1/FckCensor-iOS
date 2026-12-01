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
        for sample in 0..<frames {
            let value = Int16(sin(Double(sample) * 2 * .pi * 1000 / 44100) * 5000)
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
}
#endif
