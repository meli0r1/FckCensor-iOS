import XCTest
@testable import CensorCore

final class BackgroundDownloadTests: XCTestCase {
    private var track: YandexTrack { YandexTrack(id: "123", title: "Song", artist: "Artist", cover: nil, durationMs: 240000) }
    func testTransferLedgerPreservesIdentityResumeProgressAndAccountAfterRelaunch() throws {
        var job = BackgroundDownload(account: "100", track: track, replacement: nil, qualityMode: .economy)
        job.state = .paused; job.quality = .economy; job.received = 20; job.expected = 80
        job.urls = [URL(string: "https://cdn.example/audio?signature=test")!]
        job.sessionID = "app.downloads.wifi"; job.taskID = 15; job.usedResumeData = true
        let restored = try JSONDecoder().decode([BackgroundDownload].self, from: JSONEncoder().encode([job]))[0]
        XCTAssertEqual(restored.id, job.id)
        XCTAssertEqual(restored.account, "100")
        XCTAssertEqual(restored.state, .paused)
        XCTAssertEqual(restored.progress, 0.25)
        XCTAssertEqual(restored.urls, job.urls)
        XCTAssertEqual(restored.sessionID, job.sessionID)
        XCTAssertEqual(restored.taskID, 15)
        XCTAssertTrue(restored.usedResumeData)
        XCTAssertFalse(restored.isActive)
        XCTAssertEqual(restored.fingerprint, "original:nq")
    }
    func testOriginalAndReplacementHaveSeparateIdentitiesAndQualityFingerprints() {
        let replacement = CensorTrack(id: "123", title: "Song", artist: "Artist", cover: nil, audio: URL(string: "https://cdn.example/uncensored.mp3")!, durationMs: nil)
        var original = BackgroundDownload(account: "100", track: track, replacement: nil, qualityMode: .high)
        var uncensored = BackgroundDownload(account: "100", track: track, replacement: replacement, qualityMode: .high)
        XCTAssertNotEqual(original.key, uncensored.key)
        let originalHQ = original.fingerprint, replacementHQ = uncensored.fingerprint
        original.quality = .economy; uncensored.quality = .economy
        XCTAssertNotEqual(original.fingerprint, originalHQ)
        XCTAssertEqual(uncensored.fingerprint, replacementHQ)
    }
    func testProgressHandlesUnknownLengthsAndResumeServerMismatches() {
        var job = BackgroundDownload(account: "100", track: track, replacement: nil, qualityMode: .high)
        XCTAssertNil(job.progress)
        job.expected = -1; XCTAssertNil(job.progress)
        job.expected = 80; job.received = -10; XCTAssertEqual(job.progress, 0)
        job.received = 160; XCTAssertEqual(job.progress, 1)
        job.state = .waiting; XCTAssertTrue(job.isActive)
        job.state = .failed; XCTAssertFalse(job.isActive)
        job.state = .ready; XCTAssertFalse(job.isActive)
    }
    func testQuotaAllowsNetReplacementButRejectsOverflowAndOversizedFiles() {
        XCTAssertTrue(DownloadBudget.fits(file: 40, used: 90, replacing: 30, limit: 100))
        XCTAssertFalse(DownloadBudget.fits(file: 41, used: 90, replacing: 30, limit: 100))
        XCTAssertFalse(DownloadBudget.fits(file: 1, used: .max, replacing: 0, limit: .max))
        XCTAssertFalse(DownloadBudget.fits(file: 1, used: 5, replacing: 6, limit: 100))
        XCTAssertFalse(DownloadBudget.fits(file: 0, used: 0, replacing: 0, limit: 100))
        XCTAssertFalse(DownloadBudget.fits(file: DownloadBudget.maxFileBytes + 1, used: 0, replacing: 0, limit: .max))
    }
    func testAccountDirectoryCannotEscapeThroughNonAsciiOrPathCharacters() {
        XCTAssertTrue(BackgroundDownload.validAccount("1234567890"))
        for invalid in ["", "../1", "1/2", "1\\2", "１２３", "١٢٣", String(repeating: "1", count: 100)] {
            XCTAssertFalse(BackgroundDownload.validAccount(invalid), invalid)
        }
    }
}
