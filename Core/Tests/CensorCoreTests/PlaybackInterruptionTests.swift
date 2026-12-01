import XCTest
@testable import CensorCore

final class PlaybackInterruptionTests: XCTestCase {
    func testRecordingEndResumesOnlyPreviouslyPlayingSelectionWithSystemPermission() {
        let id = UUID(); var state = PlaybackInterruption()
        state.begin(entry: id, intendedToPlay: true)
        XCTAssertTrue(state.end(shouldResume: true, selectedEntry: id))
        XCTAssertFalse(state.end(shouldResume: true, selectedEntry: id))
        state.begin(entry: id, intendedToPlay: false)
        XCTAssertFalse(state.end(shouldResume: true, selectedEntry: id))
        state.begin(entry: id, intendedToPlay: true)
        XCTAssertFalse(state.end(shouldResume: false, selectedEntry: id))
    }
    func testManualPauseSleepOrDisconnectedHeadphonesCancelAutomaticResume() {
        let id = UUID(); var state = PlaybackInterruption()
        state.begin(entry: id, intendedToPlay: true); state.cancelResume()
        XCTAssertFalse(state.end(shouldResume: true, selectedEntry: id))
    }
    func testDuplicateBeginDoesNotForgetOriginalPlayIntentAndNewSelectionDoesNotResumeOldSong() {
        let id = UUID(); var state = PlaybackInterruption()
        state.begin(entry: id, intendedToPlay: true); state.begin(entry: id, intendedToPlay: false)
        XCTAssertTrue(state.end(shouldResume: true, selectedEntry: id))
        state.begin(entry: id, intendedToPlay: true)
        XCTAssertFalse(state.end(shouldResume: true, selectedEntry: UUID()))
    }
    func testExplicitPlayDuringRecordingWaitsForEndAndCanSelectDifferentSong() {
        let first = UUID(), next = UUID(); var state = PlaybackInterruption()
        state.begin(entry: first, intendedToPlay: false); state.requestPlay(entry: next)
        XCTAssertTrue(state.isInterrupted)
        XCTAssertTrue(state.end(shouldResume: true, selectedEntry: next))
    }
}
