import XCTest
@testable import CensorCore

final class PlayerCoverDragTests: XCTestCase {
    func testHorizontalCoverDragStaysHorizontalAndCannotCollapsePlayer() {
        var gesture = PlayerCoverDrag()
        XCTAssertEqual(gesture.update(x: -35, y: 3), .horizontal)
        XCTAssertEqual(gesture.update(x: -35, y: 180), .horizontal)
        XCTAssertEqual(gesture.dismissalOffset(y: 180), 0)
        XCTAssertFalse(gesture.shouldDismiss(x: 0, y: 200, predictedY: 500))
        XCTAssertEqual(PlayerSwipe.destination(x: -110, y: 5, predictedX: -160, width: 337, hasPrevious: true, hasNext: true), .next)
    }

    func testVerticalDragDoesNotBecomePagingWhenFingerTurnsSideways() {
        var gesture = PlayerCoverDrag()
        XCTAssertEqual(gesture.update(x: 2, y: 32), .vertical)
        XCTAssertEqual(gesture.update(x: -200, y: 35), .vertical)
        XCTAssertFalse(gesture.shouldDismiss(x: -200, y: 35, predictedY: 90))
        XCTAssertEqual(gesture.dismissalOffset(y: 35), 35)
    }

    func testDiagonalWaitsForClearDirectionAndFreshGestureHasNoAxis() {
        var gesture = PlayerCoverDrag()
        XCTAssertNil(gesture.update(x: 5, y: 4))
        XCTAssertNil(gesture.update(x: 20, y: 20))
        XCTAssertEqual(gesture.update(x: 60, y: 25), .horizontal)
        gesture = PlayerCoverDrag()
        XCTAssertNil(gesture.axis)
        XCTAssertEqual(gesture.update(x: 4, y: -30), .vertical)
        XCTAssertEqual(gesture.dismissalOffset(y: -30), 0)
        XCTAssertFalse(gesture.shouldDismiss(x: 4, y: -180, predictedY: -400))
    }

    func testDownwardCollapseUsesDistanceOrFlickButRejectsShortPull() {
        var gesture = PlayerCoverDrag(); gesture.update(x: 0, y: 20)
        XCTAssertFalse(gesture.shouldDismiss(x: 3, y: 30, predictedY: 100))
        XCTAssertFalse(gesture.shouldDismiss(x: 3, y: 30, predictedY: 500))
        XCTAssertTrue(gesture.shouldDismiss(x: 4, y: 120, predictedY: 140))
        XCTAssertTrue(gesture.shouldDismiss(x: 4, y: 55, predictedY: 300))
        XCTAssertFalse(gesture.shouldDismiss(x: 180, y: 120, predictedY: 300))
        XCTAssertEqual(gesture.dismissalOffset(y: 600), 280)
    }

    func testCancelledPullCanStartInOtherDirectionAndQueueEdgesNeverSelectMissingCover() {
        var gesture = PlayerCoverDrag(); gesture.update(x: -50, y: 1)
        gesture = PlayerCoverDrag()
        XCTAssertEqual(gesture.update(x: 1, y: 60), .vertical)
        XCTAssertNil(PlayerSwipe.destination(x: -200, y: 4, predictedX: -300, width: 360, hasPrevious: true, hasNext: false))
        XCTAssertNil(PlayerSwipe.destination(x: 200, y: 4, predictedX: 300, width: 360, hasPrevious: false, hasNext: true))
        XCTAssertNil(PlayerSwipe.destination(x: -40, y: 2, predictedX: -45, width: 360, hasPrevious: true, hasNext: true))
    }

    func testInvalidCoordinatesCannotStartOrDismissGesture() {
        var gesture = PlayerCoverDrag()
        XCTAssertNil(gesture.update(x: .nan, y: 20))
        XCTAssertNil(gesture.update(x: 20, y: .infinity))
        XCTAssertFalse(gesture.shouldDismiss(x: 0, y: 200, predictedY: 500))
        gesture.update(x: 0, y: 30)
        XCTAssertEqual(gesture.dismissalOffset(y: .nan), 0)
        XCTAssertFalse(gesture.shouldDismiss(x: .nan, y: 200, predictedY: 500))
        XCTAssertFalse(gesture.shouldDismiss(x: 0, y: 200, predictedY: .infinity))
    }
}
