import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import CensorCore

final class ModerationClientTests: XCTestCase {
    private final class Recorder {
        private let lock = NSLock()
        private var captured: [URLRequest] = []
        let statuses: [Int]
        init(_ statuses: [Int]) { self.statuses = statuses }
        func receive(_ request: URLRequest) -> Int {
            lock.lock(); defer { lock.unlock() }
            let index = captured.count
            captured.append(request)
            return index < statuses.count ? statuses[index] : 500
        }
        var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return captured }
    }
    private func makeClient(_ statuses: [Int]) -> (ModerationClient, Recorder, URLSession) {
        let recorder = Recorder(statuses)
        ReportProtocol.setHandler { recorder.receive($0) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ReportProtocol.self]
        let session = URLSession(configuration: config)
        return (ModerationClient(session: session), recorder, session)
    }
    private func report(wrong: Bool = false) throws -> ModerationReport {
        try ReplacementProposal(id: "123", title: "Track", artist: "Artist", replacementURL: wrong ? URL(string: "https://example.com/old.mp3") : nil)
            .payload(comment: "0:45", source: "https://example.com/song", clientID: "test-installation")
    }
    func testAcknowledgedProposalUsesOriginalQueuesAndOnlyPublicAuthorization() async throws {
        let (client, recorder, session) = makeClient([201, 201])
        defer { session.invalidateAndCancel() }
        let result = try await client.send(report())
        XCTAssertEqual(result, .sent)
        let requests = recorder.requests
        XCTAssertEqual(requests.map { $0.url?.path }, ["/rest/v1/reports", "/rest/v1/reported_tracks"])
        XCTAssertEqual(requests.count, 2)
        for request in requests {
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + (request.value(forHTTPHeaderField: "apikey") ?? ""))
            XCTAssertFalse((request.value(forHTTPHeaderField: "Authorization") ?? "").contains("OAuth"))
        }
        XCTAssertTrue(requests.last?.value(forHTTPHeaderField: "apikey")?.hasPrefix("eyJ") == true)
    }
    func testOwnQueueFailureDoesNotReportSuccessOrSendMetadataOnlyMirror() async throws {
        let (client, recorder, session) = makeClient([503])
        defer { session.invalidateAndCancel() }
        do {
            _ = try await client.send(report())
            XCTFail("A source URL proposal was not accepted")
        } catch ProposalError.response(let status) { XCTAssertEqual(status, 503) }
        XCTAssertEqual(recorder.requests.count, 1)
    }
    func testComplaintAboutReplacementUsesOnlyOurQueue() async throws {
        let (client, recorder, session) = makeClient([201])
        defer { session.invalidateAndCancel() }
        let result = try await client.send(report(wrong: true))
        XCTAssertEqual(result, .sent)
        XCTAssertEqual(recorder.requests.count, 1)
        XCTAssertEqual(recorder.requests.first?.url?.path, "/rest/v1/reports")
    }
    func testAcceptedProposalSurvivesMirrorFailureAndConflictIsDistinct() async throws {
        let (client, _, session) = makeClient([201, 500])
        defer { session.invalidateAndCancel() }
        let result = try await client.send(report())
        XCTAssertEqual(result, .sent)
        let (retry, _, retrySession) = makeClient([409, 201])
        defer { retrySession.invalidateAndCancel() }
        let duplicate = try await retry.send(report())
        XCTAssertEqual(duplicate, .alreadyReceived)
    }
}

// Every URL is intercepted; these tests never submit real moderator messages.
private final class ReportProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var handler: ((URLRequest) -> Int)?
    static func setHandler(_ value: @escaping (URLRequest) -> Int) {
        lock.lock(); defer { lock.unlock() }; handler = value
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock(); let handler = Self.handler; Self.lock.unlock()
        let status = handler?(request) ?? 500
        guard let url = request.url, let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL)); return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
