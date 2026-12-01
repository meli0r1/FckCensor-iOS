#if canImport(AudioToolbox)
import AudioToolbox
import AVFoundation
import CensorDSP
import XCTest

final class AudioBufferListMeterTests: XCTestCase {
    private func renderBuffer(interleaved: Bool) throws -> FCKAudioLevels {
        let state = try XCTUnwrap(FCKEQCreate())
        defer { FCKEQDestroy(state) }
        FCKEQConfigure(state, nil, 0, 0, false)
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000, channels: 2, interleaved: interleaved))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_096))
        buffer.frameLength = 4_096
        let list = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        for audioBuffer in list {
            let samples = try XCTUnwrap(audioBuffer.mData).assumingMemoryBound(to: Float.self)
            for frame in 0..<4_096 {
                let value = Float(0.5 * sin(Double(frame) * 2 * .pi * 80 / 48_000))
                for channel in 0..<Int(audioBuffer.mNumberChannels) {
                    samples[frame * Int(audioBuffer.mNumberChannels) + channel] = value
                }
            }
        }
        let asbd = format.streamDescription.pointee
        let nonInterleaved = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let supported = asbd.mFormatID == kAudioFormatLinearPCM
            && asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
            && asbd.mFormatFlags & kAudioFormatFlagIsBigEndian == 0
            && asbd.mBitsPerChannel == 32
            && asbd.mBytesPerFrame == (nonInterleaved ? 4 : 4 * asbd.mChannelsPerFrame)
        XCTAssertTrue(supported)
        FCKEQSetPCMFormat(state, asbd.mSampleRate, asbd.mChannelsPerFrame, nonInterleaved, supported)
        FCKEQProcessAudioBufferList(state, UnsafeMutableRawPointer(buffer.mutableAudioBufferList), buffer.frameLength)
        let levels = FCKEQReadAudioLevels(state)
        XCTAssertGreaterThan(levels.energy, 0.5)
        XCTAssertGreaterThan(levels.bass, 0.5)
        XCTAssertFalse(FCKEQIsUnsupported(state))
        return levels
    }

    func testAppleInterleavedAndPlanarAudioBufferListsReachTheMeter() throws {
        let packed = try renderBuffer(interleaved: true)
        let planar = try renderBuffer(interleaved: false)
        XCTAssertEqual(packed.energy, planar.energy, accuracy: 0.00001)
        XCTAssertEqual(packed.bass, planar.bass, accuracy: 0.00001)
        XCTAssertEqual(packed.beat, planar.beat, accuracy: 0.00001)
    }

    func testTruncatedAppleBufferCannotBeReadOrAdvanceTheMeter() throws {
        let state = try XCTUnwrap(FCKEQCreate())
        defer { FCKEQDestroy(state) }
        FCKEQSetPCMFormat(state, 48_000, 1, false, true)
        let before = FCKEQReadAudioLevels(state).sequence
        var samples = [Float](repeating: 0.5, count: 16)
        samples.withUnsafeMutableBufferPointer { pointer in
            var list = AudioBufferList(mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: 64, mData: pointer.baseAddress.map { UnsafeMutableRawPointer($0) }))
            FCKEQProcessAudioBufferList(state, &list, 1_024)
        }
        XCTAssertEqual(FCKEQReadAudioLevels(state).sequence, before)
        XCTAssertEqual(FCKEQReadAudioLevels(state).energy, 0)
    }
}
#endif
