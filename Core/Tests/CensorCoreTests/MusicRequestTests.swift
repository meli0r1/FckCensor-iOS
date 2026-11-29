import XCTest
@testable import CensorCore

final class MusicRequestTests: XCTestCase {
    func testSearchContainsRequiredServerParameters() throws {
        let query = try XCTUnwrap(MusicRequest.searchQuery("  Валентин Стрыкало \n"))
        let url = MusicRequest.url(path: "search", query: query)
        let parsed = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        let values = Dictionary(uniqueKeysWithValues: parsed.map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(url.host, "api.music.yandex.net")
        XCTAssertEqual(url.path, "/search")
        XCTAssertEqual(values["text"], "Валентин Стрыкало")
        XCTAssertEqual(values["type"], "all")
        // Omitting page produces HTTP 400 even for a valid search and account.
        XCTAssertEqual(values["page"], "0")
        XCTAssertEqual(values["nocorrect"], "False")
        XCTAssertEqual(values["playlist-in-best"], "True")
    }

    func testSearchPreservesPlusAndQueryDelimiters() throws {
        let text = "С++ & A=B? #1"
        let url = MusicRequest.url(path: "search", query: try XCTUnwrap(MusicRequest.searchQuery(text)))
        XCTAssertFalse(url.absoluteString.contains("+"))
        let items = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(items.first(where: { $0.name == "text" })?.value, text)
        XCTAssertEqual(items.count, 5)
    }

    func testBlankSearchDoesNotSendAnInvalidRequest() {
        XCTAssertNil(MusicRequest.searchQuery(" \n\t "))
    }
}
