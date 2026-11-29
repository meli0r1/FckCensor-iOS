import XCTest
@testable import CensorCore

final class PlaybackPlanTests: XCTestCase {
    func testContentRangeAndLastShortChunk() {
        XCTAssertEqual(AudioByteRange.parse("bytes 0-262143/1024000"), AudioByteRange(start: 0, end: 262143, total: 1024000))
        let last = AudioByteRange.chunk(containing: 1023999, total: 1024000, size: 262144)
        XCTAssertEqual(last?.start, 786432)
        XCTAssertEqual(last?.end, 1023999)
        XCTAssertEqual(last?.count, 237568)
        XCTAssertNil(AudioByteRange.chunk(containing: 1024000, total: 1024000, size: 262144))
        XCTAssertNil(AudioByteRange.parse("bytes */1024000"))
        XCTAssertNil(AudioByteRange.parse("bytes 10-5/20"))
        XCTAssertNil(AudioByteRange.parse("bytes 0-20/20"))
        XCTAssertNil(AudioByteRange.parse("bytes 0-10/*"))
    }

    func testSeekUsesAlignedChunkWithoutChangingRequestedPosition() {
        let chunk = AudioByteRange.chunk(containing: 350000, total: 900000, size: 262144)
        XCTAssertEqual(chunk?.start, 262144)
        XCTAssertEqual(chunk?.end, 524287)
        XCTAssertEqual(350000 - (chunk?.start ?? 0), 87856)
    }

    func testCrossfadeEndpointsAndConstantPower() {
        XCTAssertEqual(CrossfadeCurve.gains(elapsed: 0, duration: 3).incoming, 0)
        XCTAssertEqual(CrossfadeCurve.gains(elapsed: 0, duration: 3).outgoing, 1)
        XCTAssertEqual(CrossfadeCurve.gains(elapsed: 3, duration: 3).incoming, 1)
        XCTAssertEqual(CrossfadeCurve.gains(elapsed: 3, duration: 3).outgoing, 0, accuracy: 0.00001)
        for step in 0...30 {
            let gains = CrossfadeCurve.gains(elapsed: Double(step) / 10, duration: 3)
            XCTAssertEqual(gains.incoming * gains.incoming + gains.outgoing * gains.outgoing, 1, accuracy: 0.00001)
        }
        XCTAssertEqual(CrossfadeCurve.gains(elapsed: 0, duration: 0).incoming, 1)
        XCTAssertEqual(CrossfadeCurve.gains(elapsed: -2, duration: 3).outgoing, 1)
    }

    func testOldCachedTrackDecodesWithoutNavigationIDs() throws {
        let data = Data(#"{"id":"12","title":"Track","artist":"Artist","audio":"https://media.example/12"}"#.utf8)
        let track = try JSONDecoder().decode(CensorTrack.self, from: data)
        XCTAssertNil(track.artistID)
        XCTAssertNil(track.albumID)
    }
}
