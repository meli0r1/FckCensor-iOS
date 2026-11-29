import XCTest
@testable import CensorCore

final class MiniPlayerSwipeTests: XCTestCase {
    func testCardFollowsFingerInEitherDirection() {
        XCTAssertEqual(PlayerSwipe.offset(x: -84, width: 340, hasPrevious: true, hasNext: true), -84)
        XCTAssertEqual(PlayerSwipe.offset(x: 112, width: 340, hasPrevious: true, hasNext: true), 112)
        XCTAssertEqual(PlayerSwipe.offset(x: -600, width: 340, hasPrevious: true, hasNext: true), -340)
    }

    func testMissingNeighborHasBoundedResistanceAndCannotBeSelected() {
        let short = PlayerSwipe.offset(x: 30, width: 340, hasPrevious: false, hasNext: true)
        let long = PlayerSwipe.offset(x: 600, width: 340, hasPrevious: false, hasNext: true)
        XCTAssertGreaterThan(short, 0)
        XCTAssertLessThan(short, 30)
        XCTAssertGreaterThan(long, short)
        XCTAssertLessThan(long, 42)
        XCTAssertNil(PlayerSwipe.destination(x: 250, y: 0, predictedX: 500, width: 340, hasPrevious: false, hasNext: true))
        XCTAssertNil(PlayerSwipe.destination(x: -250, y: 0, predictedX: -500, width: 340, hasPrevious: true, hasNext: false))
    }

    func testSlowShortDragReturnsAndLongDragCommits() {
        XCTAssertNil(PlayerSwipe.destination(x: -45, y: 3, predictedX: -48, width: 340, hasPrevious: true, hasNext: true))
        XCTAssertEqual(PlayerSwipe.destination(x: -100, y: 4, predictedX: -120, width: 340, hasPrevious: true, hasNext: true), .next)
        XCTAssertEqual(PlayerSwipe.destination(x: 100, y: -4, predictedX: 120, width: 340, hasPrevious: true, hasNext: true), .previous)
    }

    func testFlickRequiresRealTravelAndCannotReverseTheDestination() {
        XCTAssertEqual(PlayerSwipe.destination(x: -32, y: 2, predictedX: -240, width: 340, hasPrevious: true, hasNext: true), .next)
        XCTAssertNil(PlayerSwipe.destination(x: -14, y: 0, predictedX: -300, width: 340, hasPrevious: true, hasNext: true))
        XCTAssertNil(PlayerSwipe.destination(x: -110, y: 0, predictedX: 220, width: 340, hasPrevious: true, hasNext: true))
        XCTAssertNil(PlayerSwipe.destination(x: 110, y: 180, predictedX: 220, width: 340, hasPrevious: true, hasNext: true))
        XCTAssertFalse(PlayerSwipe.isHorizontal(x: 1, y: 0))
    }

    func testInvalidGeometryNeverProducesAPageOrOffset() {
        for width in [0, -1, Double.nan, Double.infinity] {
            XCTAssertEqual(PlayerSwipe.offset(x: -100, width: width, hasPrevious: true, hasNext: true), 0)
            XCTAssertNil(PlayerSwipe.destination(x: -100, y: 0, predictedX: -200, width: width, hasPrevious: true, hasNext: true))
        }
        XCTAssertFalse(PlayerSwipe.isHorizontal(x: .nan, y: 0))
        XCTAssertNil(PlayerSwipe.destination(x: -100, y: 0, predictedX: .nan, width: 340, hasPrevious: true, hasNext: true))
    }

    func testPreviewCanIdentifyRepeatedSongAndManualRepeatOne() {
        let song = YandexTrack(id: "7", title: "Song", artist: "Artist", cover: nil)
        var order = PlaybackOrder()
        order.start([.yandex(song), .yandex(song)], at: song.id)
        let origin = order.current!.id
        let shownNext = order.next(repeatMode: 0, manual: true)!.id
        XCTAssertNotEqual(origin, shownNext)
        XCTAssertEqual(order.next(repeatMode: 0, manual: true)?.id, shownNext)
        order.select(shownNext)
        XCTAssertEqual(order.previous()?.id, origin)
        XCTAssertNil(order.next(repeatMode: 2))
        XCTAssertEqual(order.next(repeatMode: 2, manual: true)?.id, origin)
    }
}
