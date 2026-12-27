import XCTest
@testable import CensorCore

final class MusicPlaylistTests: XCTestCase {
    private func result(_ json: String) throws -> Any {
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        return try XCTUnwrap(object["result"])
    }
    private func playlist(_ owner: String, _ kind: String, title: String = "Playlist") -> MusicPlaylist {
        MusicPlaylist(owner: owner, kind: kind, title: title, cover: nil, count: 10)
    }

    func testLikedRowsAcceptNestedAndDirectPlaylistsAndOwnerIDVariants() throws {
        let json = #"{"result":[{"id":"like-record","playlist":{"owner":{"uid":123.0},"kind":1000,"title":"Nested","trackCount":"23","cover":{"uri":"avatars.yandex.net/cover/%%"}}},{"ownerId":"456","kind":"1001","title":"Direct","trackCount":7,"cover":{"itemsUri":["//avatars.yandex.net/second/%%"]}},{"ownerUid":789,"kind":1002,"title":"Another"},{"owner":"890","kind":"1003"}]}"#
        let parsed = try MusicPlaylist.parseList(result(json))
        XCTAssertEqual(parsed.map(\.id), ["123:1000", "456:1001", "789:1002", "890:1003"])
        XCTAssertEqual(parsed.map(\.title), ["Nested", "Direct", "Another", "Плейлист"])
        XCTAssertEqual(parsed[0].count, 23)
        XCTAssertEqual(parsed[1].count, 7)
        XCTAssertEqual(parsed[0].cover?.absoluteString, "https://avatars.yandex.net/cover/400x400")
        XCTAssertEqual(parsed[1].cover?.absoluteString, "https://avatars.yandex.net/second/400x400")
    }

    func testCompositeKindAndCompositeLikeIDKeepForeignPlaylistOwner() throws {
        let parsed = try MusicPlaylist.parseList(result(#"{"result":[{"kind":" 000123:001000 ","title":"Composite kind"},{"id":"456:1001","playlist":{"title":"Composite like ID"}},{"owner":{"uid":"789"},"kind":"789:1002"}]}"#))
        XCTAssertEqual(parsed.map(\.id), ["123:1000", "456:1001", "789:1002"])
        XCTAssertNil(MusicPlaylist.parse(["ownerId": "999", "kind": "123:1000"]))
        XCTAssertNil(MusicPlaylist.parse(["kind": "123:1000:2000"]))
    }

    func testOnlyOwnEndpointMaySupplyMissingOwner() throws {
        let rows: [[String: Any]] = [["kind": 1000, "title": "Own"]]
        XCTAssertEqual(try MusicPlaylist.parseList(rows, owner: "123").map(\.id), ["123:1000"])
        XCTAssertThrowsError(try MusicPlaylist.parseList(rows))
        let foreign = try XCTUnwrap(MusicPlaylist.parse(["ownerId": "456", "kind": 1000], owner: "123"))
        XCTAssertEqual(foreign.owner, "456")
    }

    func testMalformedNonemptyResponseDoesNotMasqueradeAsEmptyLibrary() throws {
        XCTAssertTrue(try MusicPlaylist.parseList([]).isEmpty)
        for invalid in [#"{"result":{}}"#, #"{"result":null}"#, #"{"result":[{}]}"#,
                        #"{"result":[{"ownerId":123,"kind":1000},false]}"#,
                        #"{"result":[{"ownerId":123,"kind":1000},{"unexpected":"schema"}]}"#] {
            XCTAssertThrowsError(try MusicPlaylist.parseList(result(invalid)))
        }
    }

    func testDeletedLikedRowsAreSkippedAndDuplicatesUseCompositeIdentity() throws {
        let parsed = try MusicPlaylist.parseList(result(#"{"result":[{"playlist":null},{"ownerId":123,"kind":1000,"title":"First"},{"playlist":{"owner":{"uid":"123"},"kind":"1000","title":"Duplicate"}},{"ownerId":456,"kind":1000,"title":"Same kind, other owner"}]}"#))
        XCTAssertEqual(parsed.map(\.id), ["123:1000", "456:1000"])
        XCTAssertEqual(parsed[0].title, "First")
    }

    func testInvalidNumericIDsCannotBecomeWrongPlaylistPaths() {
        for value: Any in [true, -1, 123.5, "123/456", "../123", "١٢٣", "1:2:3"] {
            XCTAssertNil(MusicPlaylist.parse(["ownerId": value, "kind": 1000]))
            XCTAssertNil(MusicPlaylist.parse(["ownerId": 123, "kind": value]))
        }
        XCTAssertEqual(MusicPlaylist.parse(["ownerId": "123.0", "kind": "1000.000"])?.id, "123:1000")
    }

    func testCompleteSnapshotAppliesRemovalsAndDeduplicatesOwnLikedOverlap() {
        let own = playlist("1", "1000", title: "Updated own")
        let liked = playlist("2", "1000", title: "New liked")
        let snapshot = MusicPlaylistSnapshot(own: [own], liked: [own, liked], notice: nil)
        let cached = [playlist("1", "1000", title: "Old own"), playlist("1", "1001"), playlist("3", "1000")]
        XCTAssertEqual(snapshot.merged(with: cached, owner: "1"), [own, liked])
        XCTAssertTrue(MusicPlaylistSnapshot(own: [], liked: [], notice: nil).merged(with: cached, owner: "1").isEmpty)
    }

    func testLikedFailureKeepsCachedForeignPlaylistsWhileUpdatingOwn() {
        let own = playlist("1", "1000", title: "Updated own")
        let cachedLiked = playlist("2", "1000")
        let cached = [playlist("1", "1000"), playlist("1", "1001"), cachedLiked]
        let partial = MusicPlaylistSnapshot(own: [own], liked: nil, notice: "Likes unavailable")
        XCTAssertEqual(partial.merged(with: cached, owner: "1"), [own, cachedLiked])
    }

    func testOwnFailureKeepsCachedOwnPlaylistsWhileNewLikesAndRemovalsArrive() {
        let own = playlist("1", "1000")
        let newLiked = playlist("3", "1000")
        let partial = MusicPlaylistSnapshot(own: nil, liked: [newLiked], notice: "Own unavailable")
        XCTAssertEqual(partial.merged(with: [own, playlist("2", "1000")], owner: "1"), [own, newLiked])
        let emptyLikes = MusicPlaylistSnapshot(own: nil, liked: [], notice: "Own unavailable")
        XCTAssertEqual(emptyLikes.merged(with: [own, playlist("2", "1000")], owner: "1"), [own])
    }

    func testExistingPlaylistCacheRemainsCodableAfterModelMovesToCore() throws {
        let oldCache = #"[{"owner":"123","kind":"1000","title":"Saved","count":8}]"#
        let cached = try JSONDecoder().decode([MusicPlaylist].self, from: Data(oldCache.utf8))
        XCTAssertEqual(cached.first?.id, "123:1000")
        XCTAssertEqual(cached.first?.count, 8)
        XCTAssertEqual(try JSONDecoder().decode([MusicPlaylist].self, from: JSONEncoder().encode(cached)), cached)
    }
}
