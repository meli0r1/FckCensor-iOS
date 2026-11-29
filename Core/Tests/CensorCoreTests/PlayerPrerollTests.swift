#if canImport(AVFoundation)
import AVFoundation
import XCTest
@testable import CensorCore

@MainActor
final class PlayerPrerollTests: XCTestCase {
    func testFreshPlayerWaitsForReadinessAndPrerollsWithoutPlaying() async throws {
        let url = try makeSilentWave()
        defer { try? FileManager.default.removeItem(at: url) }
        let item = AVPlayerItem(url: url)
        let player = AVPlayer(playerItem: item)
        let completed = expectation(description: "Preroll completes after player and item become ready")
        var callbacks = 0
        let preparation = PlayerPreroll(player: player) { ready in
            callbacks += 1
            XCTAssertTrue(ready)
            XCTAssertEqual(player.status, .readyToPlay)
            XCTAssertEqual(item.status, .readyToPlay)
            XCTAssertEqual(player.rate, 0)
            completed.fulfill()
        }
        // This was the crashing case: a newly created player with an asynchronous asset.
        XCTAssertFalse(preparation.hasStarted)
        await fulfillment(of: [completed], timeout: 10)
        XCTAssertTrue(preparation.hasStarted)
        XCTAssertEqual(callbacks, 1)
        preparation.cancel()
        player.replaceCurrentItem(with: nil)
    }

    func testCancelledPreparationCannotStartOrCompleteLater() async throws {
        let url = try makeSilentWave()
        defer { try? FileManager.default.removeItem(at: url) }
        let player = AVPlayer(playerItem: AVPlayerItem(url: url))
        var called = false
        let preparation = PlayerPreroll(player: player) { _ in called = true }
        preparation.cancel()
        player.replaceCurrentItem(with: nil)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(preparation.hasStarted)
        XCTAssertFalse(called)
    }

    func testFailedItemDoesNotAttemptPreroll() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        try Data("This is not audio".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let player = AVPlayer(playerItem: AVPlayerItem(url: url))
        let completed = expectation(description: "Invalid media is discarded without preroll")
        let preparation = PlayerPreroll(player: player) { ready in
            XCTAssertFalse(ready)
            completed.fulfill()
        }
        await fulfillment(of: [completed], timeout: 10)
        XCTAssertFalse(preparation.hasStarted)
        preparation.cancel()
        player.replaceCurrentItem(with: nil)
    }

    private func makeSilentWave() throws -> URL {
        let samples = 44100
        var data = Data()
        func ascii(_ text: String) { data.append(contentsOf: text.utf8) }
        func uint16(_ number: UInt16) {
            var little = number.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        func uint32(_ number: UInt32) {
            var little = number.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        ascii("RIFF"); uint32(UInt32(36 + samples * 2)); ascii("WAVEfmt ")
        uint32(16); uint16(1); uint16(1); uint32(44100); uint32(88200); uint16(2); uint16(16)
        ascii("data"); uint32(UInt32(samples * 2)); data.append(Data(count: samples * 2))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        try data.write(to: url)
        return url
    }
}
#endif
