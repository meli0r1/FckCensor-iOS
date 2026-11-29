import XCTest
@testable import CensorCore

final class ContinuationAndSearchTests: XCTestCase {
    private func eligible(enabled: Bool = true, current: Bool = true, next: Bool = false,
                          repeatMode: Int = 0, sleep: Bool = false, radio: Bool = false) -> Bool {
        PlaybackContinuation.eligible(enabled: enabled, hasCurrent: current, hasNext: next,
            repeatMode: repeatMode, sleepAtEnd: sleep, isRadio: radio)
    }
    func testContinuationOnlyStartsAtAnOrdinaryQueueEnd() {
        XCTAssertTrue(eligible())
        XCTAssertFalse(eligible(enabled: false))
        XCTAssertFalse(eligible(current: false))
        XCTAssertFalse(eligible(next: true))
        XCTAssertFalse(eligible(repeatMode: 1))
        XCTAssertFalse(eligible(repeatMode: 2))
        XCTAssertFalse(eligible(sleep: true))
        XCTAssertFalse(eligible(radio: true))
    }
    func testQueueEditingAndShuffleDetermineWhetherContinuationIsNeeded() {
        func entry(_ id: String) -> PlaybackEntry { .yandex(YandexTrack(id: id, title: id, artist: "A", cover: nil)) }
        var order = PlaybackOrder(); order.start([entry("1")], at: "1")
        XCTAssertTrue(eligible(next: order.next(repeatMode: 0) != nil))
        order.enqueue(entry("2"), next: true); order.shuffleUpcoming(true)
        XCTAssertFalse(eligible(next: order.next(repeatMode: 0) != nil))
        order.removeUpcoming(Set(order.upcoming.map(\.id)))
        XCTAssertTrue(eligible(next: order.next(repeatMode: 0) != nil))
    }
    func testContinuationPreservesRankingAndExcludesSeedDuplicatesAndNewDislikes() {
        let tracks = ["10", "20", "30", "20", "40"].map { YandexTrack(id: $0, title: $0, artist: "A", cover: nil) }
        let prefetched = PlaybackContinuation.candidates(tracks, seed: "10", disliked: ["30"])
        XCTAssertEqual(prefetched.map(\.id), ["20", "40"])
        XCTAssertEqual(PlaybackContinuation.candidates(prefetched, seed: "10", disliked: ["20", "30"]).map(\.id), ["40"])
    }
    func testSearchHistoryPromotesNormalizedQueryAndKeepsLatestSpelling() {
        let old = ["Земфира", "МУМий тролль", "Кино"]
        XCTAssertEqual(RecentSearches.adding("  мумий тролль\n", to: old), ["мумий тролль", "Земфира", "Кино"])
        XCTAssertEqual(RecentSearches.adding("  ", to: old), old)
        XCTAssertEqual(RecentSearches.adding("Я", to: old), old)
    }
    func testSearchHistoryHasBoundedCountAndLengthWithoutLongQueryDuplicates() {
        let long = String(repeating: "а", count: 400)
        let first = RecentSearches.adding(long, to: [])
        XCTAssertEqual(first.first?.count, 150)
        XCTAssertEqual(RecentSearches.adding(long, to: first).count, 1)
        let history = (1...40).reduce([String]()) { RecentSearches.adding("Запрос \($1)", to: $0) }
        XCTAssertEqual(history.count, 15)
        XCTAssertEqual(history.first, "Запрос 40")
        XCTAssertEqual(history.last, "Запрос 26")
    }
}
