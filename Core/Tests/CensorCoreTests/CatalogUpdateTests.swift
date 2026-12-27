import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import CensorCore

private enum CatalogStubResult {
    case response(Int, Data)
    case failure(URLError)
}

private final class CatalogStubRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: CatalogStubResult] = [:]

    func set(_ value: CatalogStubResult?, for key: String) {
        lock.lock(); defer { lock.unlock() }
        values[key] = value
    }

    func value(for key: String) -> CatalogStubResult? {
        lock.lock(); defer { lock.unlock() }
        return values[key]
    }
}

private final class CatalogStubProtocol: URLProtocol, @unchecked Sendable {
    static let registry = CatalogStubRegistry()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let result = Self.registry.value(for: url.absoluteString) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        switch result {
        case .response(let status, let data):
            let response = HTTPURLResponse(url: url, statusCode: status,
                httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        case .failure(let error):
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class CatalogUpdateTests: XCTestCase {
    private let validData = Data(#"{"sources":[{"tracks":{"42":{"title":"Song","artists":[{"name":"Artist"}]}},"tracksStorages":[{"tracks":{"42":"https://audio.example/42.mp3"}}]}]}"#.utf8)

    private func session(_ result: CatalogStubResult, now: Date) -> URLSession {
        CatalogStubProtocol.registry.set(result, for: CatalogUpdate.request(now: now).url!.absoluteString)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CatalogStubProtocol.self]
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }

    private func finish(_ session: URLSession, now: Date) {
        session.invalidateAndCancel()
        CatalogStubProtocol.registry.set(nil, for: CatalogUpdate.request(now: now).url!.absoluteString)
    }

    func testFreshRequestsBypassDeviceAndCDNCachesWithoutAccountCredentials() throws {
        let first = CatalogUpdate.request(now: Date(timeIntervalSince1970: 10))
        let second = CatalogUpdate.request(now: Date(timeIntervalSince1970: 11))
        XCTAssertEqual(first.url?.host, CatalogParser.source.host)
        XCTAssertEqual(first.url?.path, CatalogParser.source.path)
        XCTAssertNotEqual(first.url, second.url)
        let query = try XCTUnwrap(URLComponents(url: first.url!, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(query.first(where: { $0.name == "t" })?.value, "10000")
        XCTAssertEqual(first.cachePolicy, .reloadIgnoringLocalAndRemoteCacheData)
        XCTAssertEqual(first.value(forHTTPHeaderField: "Cache-Control"), "no-cache")
        XCTAssertNil(first.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(first.httpMethod, "GET")
    }

    func testFetchReturnsValidatedCatalogAndItsOriginalCacheData() async throws {
        let now = Date(timeIntervalSince1970: 100)
        let session = session(.response(200, validData), now: now)
        defer { finish(session, now: now) }
        let update = try await CatalogUpdate.fetch(session: session, now: now)
        XCTAssertEqual(update.data, validData)
        XCTAssertEqual(update.tracks.count, 1)
        XCTAssertEqual(update.tracks.first?.id, "42")
        XCTAssertEqual(update.tracks.first?.title, "Song")
    }

    func testHTTPFailureIsReportedAsHTTPStatusRatherThanMalformedCatalog() async {
        let now = Date(timeIntervalSince1970: 200)
        let session = session(.response(503, Data("Unavailable".utf8)), now: now)
        defer { finish(session, now: now) }
        do {
            _ = try await CatalogUpdate.fetch(session: session, now: now)
            XCTFail("An unsuccessful HTTP response must not be applied")
        } catch {
            XCTAssertEqual(error as? CatalogUpdateError, .response(503))
        }
    }

    func testMalformedSuccessfulResponseCannotReplaceSavedCatalog() async {
        let now = Date(timeIntervalSince1970: 300)
        let session = session(.response(200, Data("{}".utf8)), now: now)
        defer { finish(session, now: now) }
        do {
            _ = try await CatalogUpdate.fetch(session: session, now: now)
            XCTFail("A successful HTTP status alone must not produce a catalog update")
        } catch {
            XCTAssertTrue(error is CatalogError)
        }
    }

    func testURLCancellationIsNormalizedButConnectivityFailureRemainsAnError() async {
        let cancelledAt = Date(timeIntervalSince1970: 400)
        let cancelled = session(.failure(URLError(.cancelled)), now: cancelledAt)
        defer { finish(cancelled, now: cancelledAt) }
        do {
            _ = try await CatalogUpdate.fetch(session: cancelled, now: cancelledAt)
            XCTFail("Cancelled loading must not produce an update")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        let offlineAt = Date(timeIntervalSince1970: 500)
        let offline = session(.failure(URLError(.notConnectedToInternet)), now: offlineAt)
        defer { finish(offline, now: offlineAt) }
        do {
            _ = try await CatalogUpdate.fetch(session: offline, now: offlineAt)
            XCTFail("A real network failure must not be hidden")
        } catch {
            XCTAssertFalse(RefreshCancellation.isCancelled(error))
            XCTAssertEqual((error as NSError).domain, NSURLErrorDomain)
            XCTAssertEqual((error as NSError).code, URLError.notConnectedToInternet.rawValue)
        }
    }
}
