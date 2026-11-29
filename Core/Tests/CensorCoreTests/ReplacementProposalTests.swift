import XCTest
@testable import CensorCore

final class ReplacementProposalTests: XCTestCase {
    func testPayloadMatchesOriginalQueueAndContainsOnlyProposalFields() throws {
        let proposal = ReplacementProposal(id: "600000001000001", title: "Трек", artist: "Артист", replacementURL: nil)
        let payload = try proposal.payload(comment: "  0:45 запикано слово  ", source: " https://example.com/song ", clientID: "installation-id")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(payload)) as? [String: Any])
        XCTAssertEqual(Set(json.keys), Set(["track_id", "type", "replaced", "title", "artists", "client_id", "comment", "source_url"]))
        XCTAssertEqual(json["track_id"] as? Int64, 600000001000001)
        XCTAssertEqual(json["type"] as? String, "track")
        XCTAssertEqual(json["replaced"] as? Bool, false)
        XCTAssertEqual(json["source_url"] as? String, "https://example.com/song")
        XCTAssertEqual(json["comment"] as? String, "0:45 запикано слово")
    }
    func testReplacementReceiptChangesWithAudioURLAndReportKind() throws {
        let original = ReplacementProposal(id: "12", title: "", artist: "", replacementURL: nil)
        let first = ReplacementProposal(id: "12", title: "", artist: "", replacementURL: URL(string: "https://example.com/first.mp3"))
        let newer = ReplacementProposal(id: "12", title: "", artist: "", replacementURL: URL(string: "https://example.com/new.mp3"))
        XCTAssertNotEqual(first.receiptKey, original.receiptKey)
        XCTAssertEqual(first.receiptKey, newer.receiptKey)
        XCTAssertNotEqual(first.receiptValue, newer.receiptValue)
        XCTAssertEqual(try first.payload(comment: "", source: "", clientID: "id").wrong, true)
    }
    func testInvalidSourcesAndIDsAreRejectedBeforeNetworking() throws {
        for source in ["file:///song.mp3", "javascript:alert(1)", "https://example.com/a b", "https://example.com/audio.ZIP?x=1", "https://example.com/a%2Eexe", "https://user:password@example.com/song", "https://example.com/" + String(repeating: "a", count: 500)] {
            XCTAssertThrowsError(try ReplacementProposal.sourceURL(source), source)
        }
        for id in ["", "-1", "+12", "12:34", "99999999999999999999999999999"] {
            XCTAssertThrowsError(try ReplacementProposal(id: id, title: "", artist: "", replacementURL: nil).payload(comment: "", source: "", clientID: "id"))
        }
        XCTAssertNil(try ReplacementProposal.sourceURL(" \n "))
        XCTAssertEqual(try ReplacementProposal.sourceURL("https://example.com/track.mp3?x=1"), "https://example.com/track.mp3?x=1")
    }
    func testCommentAndMetadataStayWithinServerLimits() throws {
        let proposal = ReplacementProposal(id: "1", title: String(repeating: "А", count: 350), artist: String(repeating: "Б", count: 350), replacementURL: nil)
        let payload = try proposal.payload(comment: String(repeating: "В", count: 550), source: "", clientID: "id")
        XCTAssertEqual(payload.title.count, 300)
        XCTAssertEqual(payload.artists.count, 300)
        XCTAssertEqual(payload.comment?.count, 500)
        XCTAssertNil(payload.source_url)
    }
}
