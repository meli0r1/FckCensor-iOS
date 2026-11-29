import XCTest
@testable import CensorCore

final class DiscoveryTests: XCTestCase {
    private func station(_ id: String, _ title: String) -> WaveStation {
        WaveStation(id: id, title: title, category: id, mood: nil, diversity: nil, language: nil)
    }
    func testActivitiesCollapseRealAPIAliasesAndPreferMixes() {
        let rows = [station("activity:run", "Бег"), station("activity:driving", "В дороге"),
            station("mix-by-activity:2", "Бег"), station("activity:road-trip", "В дороге"),
            station("mix-by-activity:9", "В дороге"), station("activity:workout", "Тренировка"),
            station("mood:calm", "Спокойствие")]
        let result = WaveStation.activities(in: rows)
        XCTAssertEqual(result.map(\.title), ["Бег", "В дороге", "Тренировка"])
        XCTAssertEqual(result.map(\.id), ["mix-by-activity:2", "mix-by-activity:9", "activity:workout"])
    }
    func testActivityNamesIgnoreCaseSpacingAndYo() {
        let result = WaveStation.activities(in: [station("activity:a", "  Лёгкая  работа "),
            station("activity:b", "ЛЕГКАЯ РАБОТА"), station("activity:c", "Работа"), station("activity:d", "  ")])
        XCTAssertEqual(result.map(\.id), ["activity:a", "activity:c"])
    }
    func testSearchArtistUsesServerIDAndPromotesExactNameWithoutScramblingOtherHits() {
        let values: [[String: Any]] = [
            ["id": 41133, "name": "Другой артист"],
            ["id": 453589, "name": "Валентин Стрыкало", "cover": ["uri": "avatars.yandex.net/artist/%%"]],
            ["id": "453589", "name": "Валентин Стрыкало"],
            ["id": 431056, "name": "Ещё артист"], ["name": "Без ID"]]
        let result = MusicArtist.searchResults(values, query: " валентин  стрыкало ")
        XCTAssertEqual(result.map(\.id), ["453589", "41133", "431056"])
        XCTAssertEqual(result.first?.cover?.absoluteString, "https://avatars.yandex.net/artist/400x400")
        XCTAssertNil(result.last?.cover)
    }
}
