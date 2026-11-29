import XCTest
@testable import CensorCore

final class CatalogSearchTests: XCTestCase {
    func testFaceHumoristRestorationFromCatalogWithoutAnyYandexResponse() throws {
        // Minimal regression fixture from the public catalog's restored FACE single.
        let data = Data(#"""
        {"sources":[{
          "tracks":{"600000001000091":{"title":"ЮМОРИСТ","artists":[{"id":5330511,"name":"FACE"}]}},
          "albums":{"2000000010":{"title":"ЮМОРИСТ","artists":[{"id":5330511,"name":"FACE"}],"releaseDate":"2019-02-12T00:00:00+03:00","coverUri":"raw.githubusercontent.com/fcensor-data/FkCensorData/refs/heads/main/covers/2000000010.png","volumes":[[{"id":"600000001000091"}]]}},
          "tracksStorages":[{"urlTemplate":"raw.githubusercontent.com/fcensor-data/FkCensorData_11/refs/heads/main/tracks/%%","trackIds":["600000001000091"]}]
        }]}
        """#.utf8)
        let catalog = try CatalogParser.parse(data)
        let track = try XCTUnwrap(CatalogSearch.tracks(query: "FACE Юморист", catalog: catalog).first)
        XCTAssertEqual(track.id, "600000001000091")
        XCTAssertEqual(track.audio.absoluteString, "https://raw.githubusercontent.com/fcensor-data/FkCensorData_11/refs/heads/main/tracks/600000001000091")
        XCTAssertEqual(track.albumTitle, "ЮМОРИСТ")
        XCTAssertEqual(track.albumYear, 2019)
        XCTAssertEqual(track.albumPosition, 0)
        XCTAssertNotNil(track.cover)
        XCTAssertEqual(CatalogSearch.artists(query: "face", catalog: catalog).first?.id, "5330511")
        XCTAssertEqual(CatalogSearch.tracks(forArtistID: "5330511", name: "FACE", catalog: catalog).count, 1)
        let persisted = try JSONDecoder().decode(CensorTrack.self, from: JSONEncoder().encode(track))
        XCTAssertEqual(persisted.albumTitle, track.albumTitle)
    }
    private func track(_ id: String, _ title: String, artist: String = "FACE", artistID: String? = "1", cover: URL? = nil) -> CensorTrack {
        CensorTrack(id: id, title: title, artist: artist, cover: cover,
            audio: URL(string: "https://audio.example/\(id).mp3")!, durationMs: 120000, artistID: artistID)
    }

    func testRemovedSongCanBeFoundByTitleArtistOrCombinedQueryWithoutRemoteResults() {
        let catalog = [track("123", "Юморист"), track("124", "Другой трек"), track("125", "Новый юморист", artist: "Другой", artistID: "2")]
        XCTAssertEqual(CatalogSearch.tracks(query: "Юморист", catalog: catalog).map(\.id), ["123", "125"])
        XCTAssertEqual(Set(CatalogSearch.tracks(query: "face", catalog: catalog).map(\.id)), ["123", "124"])
        let result = CatalogSearch.tracks(query: " FACE — юморист ", catalog: catalog)
        XCTAssertEqual(result.map(\.id), ["123"])
        XCTAssertEqual(result.first?.audio.absoluteString, "https://audio.example/123.mp3")
    }

    func testSearchRequiresEveryWordAndNormalizesCaseSpacingYoAndAccents() {
        let catalog = [track("1", "Лёгкий дождь", artist: "Beyoncé"), track("2", "Легкий ветер", artist: "Другой")]
        XCTAssertEqual(CatalogSearch.tracks(query: " BEYONCE   легкий-дождь ", catalog: catalog).map(\.id), ["1"])
        XCTAssertTrue(CatalogSearch.tracks(query: "легкий снег", catalog: catalog).isEmpty)
        XCTAssertTrue(CatalogSearch.tracks(query: " -- ", catalog: catalog).isEmpty)
        XCTAssertTrue(CatalogSearch.artists(query: "  ", catalog: catalog).isEmpty)
    }

    func testExactSongRanksBeforePartialMatchAndDuplicateIDsAreRemoved() {
        let catalog = [track("2", "Юморист live"), track("1", "Юморист"), track("1", "Юморист")]
        XCTAssertEqual(CatalogSearch.tracks(query: "юморист", catalog: catalog).map(\.id), ["1", "2"])
        XCTAssertEqual(CatalogSearch.tracks(query: "юморист", catalog: Array(catalog.reversed())).map(\.id), ["1", "2"])
    }

    func testLocalArtistUsesKnownIDOrStableSyntheticIdentity() throws {
        let cover = URL(string: "https://images.example/face.jpg")!
        let catalog = [track("2", "Два", artistID: nil), track("1", "Один", artistID: nil, cover: cover)]
        let artist = try XCTUnwrap(CatalogSearch.artists(query: "face", catalog: catalog).first)
        XCTAssertEqual(artist.id, "local:face")
        XCTAssertEqual(artist.name, "FACE")
        XCTAssertEqual(artist.cover, cover)
        let known = CatalogSearch.artists(query: "face", catalog: catalog + [track("3", "Три", artistID: "42")])
        XCTAssertEqual(known.map(\.id), ["42"])
        XCTAssertEqual(known.first?.cover, cover)
    }

    func testArtistPageMatchesExactIdentityInsteadOfSubstring() {
        let catalog = [track("1", "Песня"), track("2", "Не та", artist: "FACE2", artistID: "2"),
            track("3", "Совместная", artist: "Другой, FACE", artistID: "3"),
            track("4", "Псевдоним", artist: "Другой псевдоним", artistID: "1")]
        XCTAssertEqual(Set(CatalogSearch.tracks(forArtistID: "1", name: "FACE", catalog: catalog).map(\.id)), ["1", "3", "4"])
        XCTAssertEqual(Set(CatalogSearch.tracks(forArtistID: "local:face", name: "face", catalog: catalog).map(\.id)), ["1", "3"])
        XCTAssertFalse(CatalogSearch.matchesArtist(catalog[1], id: nil, name: "FACE"))
    }

    func testCombinedArtistsAreIndividualResultsWithoutSplittingBandNames() {
        let catalog = [track("1", "Совместная", artist: "FACE, Гость", artistID: "42"),
            track("2", "Песня", artist: "Король и Шут", artistID: "43")]
        XCTAssertEqual(CatalogSearch.artists(query: "face", catalog: catalog).map(\.id), ["42"])
        XCTAssertEqual(CatalogSearch.artists(query: "гость", catalog: catalog).map(\.id), ["local:гость"])
        XCTAssertEqual(CatalogSearch.artists(query: "король", catalog: catalog).map(\.name), ["Король и Шут"])
    }

    func testMergeRetainsRemoteIdentityAndRelevanceAndPromotesExactName() {
        let cover = URL(string: "https://images.example/face.jpg")!
        let remote = [MusicArtist(id: "2", name: "Другой", cover: nil), MusicArtist(id: "42", name: "FACE", cover: nil)]
        let local = [MusicArtist(id: "local:face", name: " face ", cover: cover),
            MusicArtist(id: "local:гость", name: "Гость", cover: nil), MusicArtist(id: "42", name: "Face alias", cover: nil)]
        let merged = CatalogSearch.mergedArtists(remote: remote, local: local, query: "FACE")
        XCTAssertEqual(merged.map(\.id), ["42", "2", "local:гость"])
        XCTAssertEqual(merged.first?.name, "FACE")
        XCTAssertEqual(merged.first?.cover, cover)
    }

    func testUnknownArtistPlaceholderDoesNotBecomeArtistCardAndSearchIsBounded() {
        let unknown = track("0", "Трек", artist: "Исполнитель не указан", artistID: nil)
        XCTAssertTrue(CatalogSearch.artists(query: "исполнитель", catalog: [unknown]).isEmpty)
        let catalog = (1...250).map { track(String($0), "Песня \($0)") }
        XCTAssertEqual(CatalogSearch.tracks(query: "песня", catalog: catalog).count, 200)
        XCTAssertEqual(CatalogSearch.tracks(forArtistID: "1", name: "FACE", catalog: catalog).count, 250)
    }
    func testDifferentKnownArtistsWithSameNameKeepSeparateCardsAndSongs() {
        let remote = MusicArtist(id: "99", name: "FACE", cover: nil)
        let restored = MusicArtist(id: "42", name: "FACE", cover: nil)
        XCTAssertEqual(CatalogSearch.mergedArtists(remote: [remote], local: [restored], query: "FACE").map(\.id), ["99", "42"])
        XCTAssertEqual(CatalogSearch.mergedArtists(remote: [remote], local: [MusicArtist(id: "local:face", name: "FACE", cover: nil)], query: "FACE").count, 1)
        let anotherArtist = track("1", "Песня", artistID: "99")
        XCTAssertFalse(CatalogSearch.matchesArtist(anotherArtist, id: "42", name: "FACE"))
        XCTAssertTrue(CatalogSearch.matchesArtist(anotherArtist, id: nil, name: "FACE"))
    }
}
