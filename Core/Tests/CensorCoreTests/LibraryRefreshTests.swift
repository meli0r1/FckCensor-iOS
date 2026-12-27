import XCTest
@testable import CensorCore

@MainActor
private final class RefreshTestGate {
    private var open = false
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
        guard !open else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        open = true
        continuation?.resume()
        continuation = nil
    }
}

@MainActor
private final class RefreshTestProbe {
    var starts = 0
    var completedCallers = 0
    var cancelled = false
}

@MainActor
final class LibraryRefreshTests: XCTestCase {
    func testConcurrentCallersJoinOneRefreshAndBothAwaitItsResult() async {
        let refresh = RefreshOperation(), gate = RefreshTestGate(), probe = RefreshTestProbe()
        let started = expectation(description: "Shared refresh started")
        let secondEntered = expectation(description: "Second caller joined")
        defer { gate.release(); refresh.cancel() }
        let first = Task { @MainActor in
            await refresh.run {
                probe.starts += 1
                started.fulfill()
                await gate.wait()
            }
            probe.completedCallers += 1
        }
        await fulfillment(of: [started], timeout: 2)
        let second = Task { @MainActor in
            secondEntered.fulfill()
            await refresh.run { probe.starts += 1; XCTFail("A joined caller must not start another refresh") }
            probe.completedCallers += 1
        }
        await fulfillment(of: [secondEntered], timeout: 2)
        XCTAssertTrue(refresh.isRunning)
        XCTAssertEqual(probe.starts, 1)
        XCTAssertEqual(probe.completedCallers, 0)
        gate.release()
        await first.value
        await second.value
        XCTAssertEqual(probe.completedCallers, 2)
        XCTAssertFalse(refresh.isRunning)
    }

    func testCancellingTheViewCallerDoesNotCancelOwnedRefreshWork() async {
        let refresh = RefreshOperation(), gate = RefreshTestGate(), probe = RefreshTestProbe()
        let started = expectation(description: "Owned work started")
        let joinedEntered = expectation(description: "Second view joined the pending request")
        defer { gate.release(); refresh.cancel() }
        let caller = Task { @MainActor in
            await refresh.run {
                probe.starts += 1
                started.fulfill()
                await gate.wait()
                probe.cancelled = Task.isCancelled
            }
            probe.completedCallers += 1
        }
        await fulfillment(of: [started], timeout: 2)
        caller.cancel()
        XCTAssertTrue(refresh.isRunning)
        let joined = Task { @MainActor in
            joinedEntered.fulfill()
            await refresh.run { XCTFail("Cancelled view must leave the shared request available to join") }
            probe.completedCallers += 1
        }
        await fulfillment(of: [joinedEntered], timeout: 2)
        gate.release()
        await caller.value
        await joined.value
        XCTAssertFalse(probe.cancelled)
        XCTAssertEqual(probe.starts, 1)
        XCTAssertEqual(probe.completedCallers, 2)
        XCTAssertFalse(refresh.isRunning)
    }

    func testExplicitCancellationStopsOwnedWorkAndClearsRunningState() async {
        let refresh = RefreshOperation(), gate = RefreshTestGate(), probe = RefreshTestProbe()
        let started = expectation(description: "Work to cancel started")
        defer { gate.release(); refresh.cancel() }
        let caller = Task { @MainActor in
            await refresh.run {
                started.fulfill()
                await gate.wait()
                probe.cancelled = Task.isCancelled
            }
        }
        await fulfillment(of: [started], timeout: 2)
        refresh.cancel()
        XCTAssertFalse(refresh.isRunning)
        gate.release()
        await caller.value
        XCTAssertTrue(probe.cancelled)
        XCTAssertFalse(refresh.isRunning)
    }

    func testNewAccountReplacesOldWorkAndOldCompletionCannotClearNewWork() async {
        let refresh = RefreshOperation(), oldGate = RefreshTestGate(), newGate = RefreshTestGate()
        let oldProbe = RefreshTestProbe(), newProbe = RefreshTestProbe()
        let oldStarted = expectation(description: "Old account started")
        let newStarted = expectation(description: "New account started")
        let joinedEntered = expectation(description: "Another caller joined the new account")
        defer { oldGate.release(); newGate.release(); refresh.cancel() }
        let oldCaller = Task { @MainActor in
            await refresh.run(key: "account-a") {
                oldProbe.starts += 1
                oldStarted.fulfill()
                await oldGate.wait()
                oldProbe.cancelled = Task.isCancelled
            }
        }
        await fulfillment(of: [oldStarted], timeout: 2)
        let newCaller = Task { @MainActor in
            await refresh.run(key: "account-b") {
                newProbe.starts += 1
                newStarted.fulfill()
                await newGate.wait()
                newProbe.cancelled = Task.isCancelled
            }
        }
        await fulfillment(of: [newStarted], timeout: 2)
        oldGate.release()
        await oldCaller.value
        XCTAssertTrue(oldProbe.cancelled)
        XCTAssertTrue(refresh.isRunning, "Old completion must not clear the new account's active request")
        let joined = Task { @MainActor in
            joinedEntered.fulfill()
            await refresh.run(key: "account-b") { XCTFail("The new account's request must still be joinable") }
        }
        await fulfillment(of: [joinedEntered], timeout: 2)
        newGate.release()
        await newCaller.value
        await joined.value
        XCTAssertFalse(newProbe.cancelled)
        XCTAssertEqual(newProbe.starts, 1)
        XCTAssertFalse(refresh.isRunning)
    }

    func testCancellationClassificationDoesNotHideNetworkOrUnrelatedErrors() {
        XCTAssertTrue(RefreshCancellation.isCancelled(CancellationError()))
        XCTAssertTrue(RefreshCancellation.isCancelled(URLError(.cancelled)))
        let wrapped = NSError(domain: "RefreshWrapper", code: 1,
            userInfo: [NSUnderlyingErrorKey: URLError(.cancelled)])
        XCTAssertTrue(RefreshCancellation.isCancelled(wrapped))
        XCTAssertFalse(RefreshCancellation.isCancelled(URLError(.notConnectedToInternet)))
        XCTAssertFalse(RefreshCancellation.isCancelled(NSError(domain: NSCocoaErrorDomain, code: -999)))
    }
}
