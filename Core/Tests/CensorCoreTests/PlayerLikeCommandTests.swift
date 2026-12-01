import XCTest
@testable import CensorCore

final class PlayerLikeCommandTests: XCTestCase {
    private func track(_ id: String) -> YandexTrack {
        YandexTrack(id: id, title: "Song \(id)", artist: "Artist", cover: nil)
    }

    func testUnavailableWithoutTrackOrAccountAndWhileDisabled() {
        var state = PlayerLikeCommandState()
        state.update(track: nil, accountID: "1", liked: false, enabled: true)
        guard case .noContent = state.claim(desiredLiked: true) else { return XCTFail("No target") }
        state.update(track: track("a"), accountID: "", liked: false, enabled: true)
        guard case .noContent = state.claim(desiredLiked: true) else { return XCTFail("No account") }
        state.update(track: track("a"), accountID: "1", liked: false, enabled: false)
        guard case .unavailable = state.claim(desiredLiked: true) else { return XCTFail("Disabled") }
        XCTAssertFalse(state.isEnabled)
    }

    func testExplicitPositiveAndNegativeActionsAreIdempotent() {
        var state = PlayerLikeCommandState()
        state.update(track: track("a"), accountID: "1", liked: true, enabled: true)
        guard case .alreadySet = state.claim(desiredLiked: true) else { return XCTFail("Repeated like must be a no-op") }
        guard case .request(let removal) = state.claim(desiredLiked: false) else { return XCTFail("Unlike must be admitted") }
        XCTAssertFalse(removal.desiredLiked)
        state.update(track: track("a"), accountID: "1", liked: false, enabled: true)
        state.complete(removal)
        guard case .alreadySet = state.claim(desiredLiked: false) else { return XCTFail("Repeated unlike must be a no-op") }
        guard case .request(let addition) = state.claim(desiredLiked: true) else { return XCTFail("Like must be admitted") }
        XCTAssertTrue(addition.desiredLiked)
    }

    func testFavoriteStarPositiveEventsToggleSyncedStateAndNegativeOnlyRemoves() {
        var state = PlayerLikeCommandState()
        state.update(track: track("a"), accountID: "1", liked: false, enabled: true)
        guard case .request(let addition) = state.claimFeedback(isNegative: false) else { return XCTFail("First star tap adds") }
        XCTAssertTrue(addition.desiredLiked)
        guard case .unavailable = state.claimFeedback(isNegative: false) else { return XCTFail("Pending duplicate must not toggle") }
        state.update(track: track("a"), accountID: "1", liked: true, enabled: true)
        state.complete(addition)
        guard case .request(let removal) = state.claimFeedback(isNegative: false) else { return XCTFail("Second star tap removes even without a negative flag") }
        XCTAssertFalse(removal.desiredLiked)
        state.update(track: track("a"), accountID: "1", liked: false, enabled: true)
        state.complete(removal)
        guard case .alreadySet = state.claimFeedback(isNegative: true) else { return XCTFail("Negative on an unliked track must be a no-op") }
        XCTAssertTrue(state.isEnabled)
        state.update(track: track("a"), accountID: "1", liked: true, enabled: true)
        guard case .request(let explicitRemoval) = state.claimFeedback(isNegative: true) else { return XCTFail("Negative on a liked track removes") }
        XCTAssertFalse(explicitRemoval.desiredLiked)
    }

    func testDuplicateRequestsAreSuppressedAndTargetSurvivesTrackChange() {
        var state = PlayerLikeCommandState()
        state.update(track: track("a"), accountID: "1", liked: false, enabled: true)
        guard case .request(let request) = state.claim(desiredLiked: true) else { return XCTFail("Expected request") }
        XCTAssertFalse(state.isEnabled)
        guard case .unavailable = state.claim(desiredLiked: true) else { return XCTFail("Duplicate must not be sent") }
        state.update(track: track("b"), accountID: "1", liked: false, enabled: true)
        XCTAssertEqual(request.track.id, "a")
        XCTAssertEqual(state.track?.id, "b")
        XCTAssertTrue(state.canPerform(request))
        state.complete(request)
        XCTAssertTrue(state.isEnabled)
        XCTAssertFalse(state.liked)
    }

    func testDisabledBeforeDispatchPreventsExecutionAndCompletionDoesNotEnableIt() {
        var state = PlayerLikeCommandState()
        state.update(track: track("a"), accountID: "1", liked: false, enabled: true)
        guard case .request(let request) = state.claim(desiredLiked: true) else { return XCTFail("Expected request") }
        state.update(track: track("a"), accountID: "1", liked: false, enabled: false)
        XCTAssertFalse(state.canPerform(request))
        state.complete(request)
        XCTAssertFalse(state.isEnabled)
        XCTAssertFalse(state.liked)
    }

    func testOldAccountCompletionCannotChangeNewAccountOrClearItsPendingRequest() {
        var state = PlayerLikeCommandState()
        state.update(track: track("a"), accountID: "1", liked: false, enabled: true)
        guard case .request(let old) = state.claim(desiredLiked: true) else { return XCTFail("Expected request") }
        state.update(track: nil, accountID: nil, liked: false, enabled: false)
        state.update(track: track("b"), accountID: "2", liked: true, enabled: true)
        XCTAssertFalse(state.canPerform(old))
        guard case .request(let current) = state.claim(desiredLiked: false) else { return XCTFail("New account can react") }
        state.complete(old)
        XCTAssertTrue(state.canPerform(current))
        XCTAssertTrue(state.liked)
        XCTAssertFalse(state.isEnabled)
        state.complete(current)
        XCTAssertTrue(state.isEnabled)
    }

    func testLogoutAndLoginToSameUIDStillInvalidatesOldRequest() {
        var state = PlayerLikeCommandState()
        state.update(track: track("a"), accountID: "1", liked: false, enabled: true)
        guard case .request(let old) = state.claim(desiredLiked: true) else { return XCTFail("Expected request") }
        state.update(track: nil, accountID: nil, liked: false, enabled: false)
        state.update(track: track("a"), accountID: "1", liked: false, enabled: true)
        XCTAssertFalse(state.canPerform(old))
        state.complete(old)
        XCTAssertTrue(state.isEnabled)
        XCTAssertFalse(state.liked)
    }

    func testFailedRequestCompletionDoesNotInventLikedState() {
        var state = PlayerLikeCommandState()
        state.update(track: track("a"), accountID: "1", liked: false, enabled: true)
        guard case .request(let request) = state.claim(desiredLiked: true) else { return XCTFail("Expected request") }
        state.complete(request)
        XCTAssertFalse(state.liked)
        XCTAssertTrue(state.isEnabled)
    }
}
