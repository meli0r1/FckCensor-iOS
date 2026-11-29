import XCTest
@testable import CensorCore

final class PlaybackLibraryTests: XCTestCase {
    func testCatalogSelectionKeepsDirectSourceEvenWithSavedOriginalPreference() {
        let track = CensorTrack(id: "123", title: "Юморист", artist: "FACE", cover: nil,
            audio: URL(string: "https://audio.example/123.mp3")!, durationMs: nil)
        let catalog = PlaybackEntry.replacement(track)
        XCTAssertEqual(catalog.resolvedVersion(preference: .original), .replacement)
        XCTAssertEqual(catalog.resolvedVersion(preference: .automatic), .replacement)
        let remote = PlaybackEntry.yandex(catalog.track)
        XCTAssertEqual(remote.resolvedVersion(preference: .original), .original)
        XCTAssertEqual(remote.resolvedVersion(preference: .automatic), .automatic)
    }
    private func entry(_ id: String) -> PlaybackEntry { .yandex(YandexTrack(id: id, title: id, artist: "Artist", cover: nil)) }
    func testDuplicateSongsHaveSeparateQueueIdentityAndRestoreAtExactOccurrence() throws {
        var order = PlaybackOrder()
        order.start([entry("1"), entry("2"), entry("1"), entry("3")], at: "1", selectedIndex: 2)
        XCTAssertEqual(order.cursor, 2)
        XCTAssertNotEqual(order.items[0].id, order.items[2].id)
        XCTAssertEqual(order.previous()?.track.id, "2")
        let saved = PlaybackSnapshot(order: order, position: 87.5, shuffle: false, repeatMode: 1, station: nil, batches: [:])
        let restored = try JSONDecoder().decode(PlaybackSnapshot.self, from: JSONEncoder().encode(saved))
        XCTAssertTrue(restored.order.isValid)
        XCTAssertEqual(restored.order.current?.id, order.items[2].id)
        XCTAssertEqual(restored.position, 87.5)
        XCTAssertEqual(restored.order.next(repeatMode: 1)?.track.id, "3")
    }
    func testEditedQueueAndPrefetchAlwaysAgreeOnNext() {
        var order = PlaybackOrder(); order.start([entry("1"), entry("2"), entry("3"), entry("4")], at: "1")
        order.enqueue(entry("5"), next: true)
        XCTAssertEqual(order.next(repeatMode: 0)?.track.id, "5")
        order.moveUpcoming(from: IndexSet(integer: 0), to: 3)
        XCTAssertEqual(order.upcoming.map { $0.track.id }, ["2", "3", "5", "4"])
        let planned = order.next(repeatMode: 0)
        XCTAssertEqual(order.next(repeatMode: 0)?.id, planned?.id)
        order.removeUpcoming(Set([planned!.id, order.current!.id]))
        XCTAssertEqual(order.current?.track.id, "1")
        XCTAssertEqual(order.next(repeatMode: 0)?.track.id, "3")
    }
    func testShuffleChangesOnlyFutureAndPreviousReturnsActualPlayedItem() {
        var order = PlaybackOrder(); order.start((1...10).map { entry(String($0)) }, at: "3")
        let first = order.current!.id
        let past = order.items.prefix(3).map(\.id)
        let future = Set(order.upcoming.map(\.id))
        order.shuffleUpcoming(true)
        XCTAssertEqual(Array(order.items.prefix(3).map(\.id)), Array(past))
        XCTAssertEqual(Set(order.upcoming.map(\.id)), future)
        let next = order.next(repeatMode: 0)!
        for _ in 0..<5 { XCTAssertEqual(order.next(repeatMode: 0)?.id, next.id) }
        order.select(next.id)
        XCTAssertEqual(order.previous()?.id, first)
        order.shuffleUpcoming(false)
        XCTAssertEqual(order.current?.id, next.id)
    }
    func testQueueEndRepeatAndRapidNextSelection() {
        var order = PlaybackOrder(); order.start([entry("1"), entry("2")], at: "2")
        XCTAssertNil(order.next(repeatMode: 0))
        XCTAssertEqual(order.next(repeatMode: 1)?.track.id, "1")
        XCTAssertNil(order.next(repeatMode: 2))
        XCTAssertEqual(order.next(repeatMode: 2, manual: true)?.track.id, "1")
        XCTAssertEqual(order.next(repeatMode: 0, after: order.items[0].id)?.id, order.items[1].id)
    }
    func testLyricsMultiTimestampsOffsetFractionsAndPlainSectionNames() {
        let lines = LyricsParser.parse("[ar:Artist]\n[offset:+500]\n[00:02.00][00:04.125]Припев\n[00:01.5]Начало\n[00:06]\n")
        XCTAssertEqual(lines.map(\.time), [1, 1.5, 3.625, 5.5])
        XCTAssertEqual(lines.map(\.text), ["Начало", "Припев", "Припев", ""])
        XCTAssertNil(LyricsParser.activeLine(lines, position: 0.9))
        XCTAssertEqual(LyricsParser.activeLine(lines, position: 3.7), 2)
        XCTAssertEqual(LyricsParser.activeLine(lines, position: 1.1), 0)
        let plain = LyricsParser.parse("[ti:Title]\n[Припев]\nСтрока песни")
        XCTAssertEqual(plain.map(\.text), ["[Припев]", "Строка песни"])
        XCTAssertTrue(plain.allSatisfy { $0.time == nil })
    }
    func testOfflinePathsCannotEscapeDirectoryAndMissingFilesAreNotPlayable() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        XCTAssertNil(OfflineRecord.safeFile("../token", in: root))
        XCTAssertNil(OfflineRecord.safeFile("a/b.mp3", in: root))
        XCTAssertNil(OfflineRecord.safeFile("C:\\secret.mp3", in: root))
        let metadata = CensorTrack(id: "1", title: "T", artist: "A", audio: URL(string: "https://music.yandex.ru/track/1")!, durationMs: nil)
        let record = OfflineRecord(id: "1:original", track: entry("1").track, metadata: metadata, fileName: "missing.mp3", coverName: nil, bytes: 3, replacement: false, fingerprint: "original", saved: Date())
        XCTAssertNil(record.media(in: root))
    }
    func testLikeAndDislikeUseCorrectEndpointsFormEncodingAndAcknowledgement() throws {
        for dislike in [false, true] {
            for remove in [false, true] {
                let action = AccountReaction(uid: "123", trackID: "456", dislike: dislike, remove: remove)
                let request = try MusicRequest.request(path: action.path, token: "test-token", form: action.form)
                XCTAssertEqual(request.url?.host, "api.music.yandex.net")
                XCTAssertEqual(request.url?.path, "/users/123/\(dislike ? "dislikes" : "likes")/tracks/\(remove ? "remove" : "add-multiple")")
                XCTAssertEqual(request.httpMethod, "POST")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/x-www-form-urlencoded")
                XCTAssertEqual(String(data: request.httpBody!, encoding: .utf8), "track-ids=456")
            }
        }
        XCTAssertTrue(AccountReaction.acknowledged(["revision": 42]))
        XCTAssertTrue(AccountReaction.acknowledged(["revision": "43"]))
        XCTAssertFalse(AccountReaction.acknowledged(["revision": NSNull()]))
        XCTAssertFalse(AccountReaction.acknowledged(["error": "rejected"]))
        XCTAssertFalse(AccountReaction.acknowledged("ok"))
    }
}
