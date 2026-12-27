import XCTest
@testable import CensorCore

final class PlaybackInterruptionTests: XCTestCase {
    private enum ActivationFailure: Error { case unavailable }
    private func failActivation() throws { throw ActivationFailure.unavailable }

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
    func testExplicitSuccessfulActivationRecoversWhenInterruptionEndIsMissing() {
        let id = UUID(); var state = PlaybackInterruption()
        state.begin(entry: id, intendedToPlay: true)
        state.requestPlay(entry: id)
        XCTAssertTrue(state.isInterrupted)
        // No end notification arrives. The user's Play successfully activates
        // the session, so the state must no longer block actual playback.
        state.explicitActivationSucceeded()
        XCTAssertFalse(state.isInterrupted)
        XCTAssertFalse(state.end(shouldResume: true, selectedEntry: id), "A late end must not start playback again")
    }
    func testFailedExplicitActivationPreservesInterruptedStateAndNewPlayIntent() {
        let first = UUID(), next = UUID(); var state = PlaybackInterruption()
        state.begin(entry: first, intendedToPlay: true)
        state.requestPlay(entry: next)
        do {
            try failActivation()
            state.explicitActivationSucceeded()
            XCTFail("The simulated session activation must fail")
        } catch { }
        XCTAssertTrue(state.isInterrupted)
        XCTAssertTrue(state.end(shouldResume: true, selectedEntry: next), "Failed activation must leave the requested selection eligible for a real end")
    }
    func testRecoveredActivationDoesNotLeakOldResumeIntentIntoAnotherInterruption() {
        let first = UUID(), next = UUID(); var state = PlaybackInterruption()
        state.begin(entry: first, intendedToPlay: true)
        state.explicitActivationSucceeded()
        state.cancelResume() // A subsequent manual Pause still wins over a late end.
        XCTAssertFalse(state.end(shouldResume: true, selectedEntry: first))
        state.begin(entry: next, intendedToPlay: false)
        XCTAssertFalse(state.end(shouldResume: true, selectedEntry: next))
        state.begin(entry: next, intendedToPlay: true)
        XCTAssertTrue(state.end(shouldResume: true, selectedEntry: next), "Future genuine interruptions retain automatic recovery")
    }
    func testFailedActivationDoesNotOverrideManualPauseOrChangedSelection() {
        let first = UUID(), next = UUID(); var state = PlaybackInterruption()
        state.begin(entry: first, intendedToPlay: true)
        state.cancelResume()
        do { try failActivation(); state.explicitActivationSucceeded() } catch { }
        XCTAssertTrue(state.isInterrupted)
        XCTAssertFalse(state.end(shouldResume: true, selectedEntry: first))
        state.begin(entry: first, intendedToPlay: true)
        do { try failActivation(); state.explicitActivationSucceeded() } catch { }
        XCTAssertFalse(state.end(shouldResume: true, selectedEntry: next))
    }
    func testAutomaticPlayAttemptCannotRearmCancelledIntentOrReplaceAllowedSelection() {
        let first = UUID(), next = UUID(); var state = PlaybackInterruption()
        state.begin(entry: first, intendedToPlay: true)
        state.cancelResume()
        state.requestPlay(entry: first, userInitiated: false)
        XCTAssertFalse(state.end(shouldResume: true, selectedEntry: first), "Automatic callbacks must respect a manual pause")
        state.begin(entry: first, intendedToPlay: true)
        state.requestPlay(entry: next, userInitiated: false)
        XCTAssertTrue(state.end(shouldResume: true, selectedEntry: first), "An automatic callback must preserve the original eligible selection")
    }
}
