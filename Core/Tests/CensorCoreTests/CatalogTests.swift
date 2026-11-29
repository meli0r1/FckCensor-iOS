import XCTest
@testable import CensorCore

final class CatalogTests: XCTestCase {
    func testStoragePriorityMetadataAndVersions() throws {
        let data = Data(#"""
        {"sources":[
          {"tracks":{"42":{"title":"Оригинал","artists":[{"name":"Артист"}]}},
           "tracksStorages":[{"urlTemplate":"https://old.example/%%.mp3","trackIds":[42]}]},
          {"tracks":{"42":{"title":"Не должен победить"}},
           "tracksStorages":[{"urlTemplate":"https://new.example/%%.mp3",
             "tracks":{"42":{"url":99,"v":"a b","durationMs":1234}},"trackIds":[42,43]}]},
          {"supportedVersions":">=3.0.0","tracksStorages":[{"urlTemplate":"https://wrong.example/%%","trackIds":[42]}]}
        ]}
        """#.utf8)
        let tracks = try CatalogParser.parse(data)
        let track = try XCTUnwrap(tracks.first { $0.id == "42" })
        XCTAssertEqual(tracks.count, 2)
        XCTAssertEqual(track.title, "Оригинал")
        XCTAssertEqual(track.artist, "Артист")
        XCTAssertEqual(track.audio.host, "new.example")
        XCTAssertEqual(track.audio.path, "/99.mp3")
        XCTAssertEqual(URLComponents(url: track.audio, resolvingAgainstBaseURL: false)?.queryItems?.first?.value, "a b")
        XCTAssertEqual(track.durationMs, 1234)
    }

    func testVersionBoundaries() {
        XCTAssertTrue(CatalogParser.satisfies("2.0.0", ">=1.0 &")) // Original parser's invalid-constraint fallback.
        XCTAssertFalse(CatalogParser.satisfies("2.0.0", "^1.2.0"))
        XCTAssertTrue(CatalogParser.satisfies("2.0.0", "~2.0"))
        XCTAssertFalse(CatalogParser.satisfies("0.0.4", "^0.0.3"))
        XCTAssertTrue(CatalogParser.supported([">=2.0", "<3"]))
    }

    func testRejectsInvalidAndUnsafeAudio() {
        XCTAssertThrowsError(try CatalogParser.parse(Data("{}".utf8)))
        XCTAssertThrowsError(try CatalogParser.parse(Data(#"{"sources":[{"tracksStorages":[{"tracks":{"1":"file:///etc/passwd"}}]}]}"#.utf8)))
        XCTAssertNil(CatalogParser.secureURL("http://example.com/audio.mp3"))
    }
}
