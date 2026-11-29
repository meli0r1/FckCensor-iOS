import XCTest
@testable import CensorCore

final class SeedAndQualityTests: XCTestCase {
    func testTrackAndArtistSeedsUseYandexStationIdentifiers() throws {
        let track = try WaveStation.seeded(.track, id: "141264656", title: "Песня")
        let artist = try WaveStation.seeded(.artist, id: "453589", title: "Артист")
        XCTAssertEqual(track.id, "track:141264656")
        XCTAssertEqual(artist.id, "artist:453589")
        XCTAssertFalse(track.isActivity)
        XCTAssertFalse(artist.isMood)
        XCTAssertEqual(MusicRequest.url(path: "rotor/station/\(track.id)/tracks").path, "/rotor/station/track:141264656/tracks")
        XCTAssertEqual(try JSONDecoder().decode(WaveStation.self, from: JSONEncoder().encode(artist)).id, artist.id)
        XCTAssertEqual(try WaveStation.seeded(.track, id: "000123", title: "").id, "track:123")
        for invalid in ["", "0", "-1", "12:34", "123/tracks", "../123", "99999999999999999999999"] {
            XCTAssertThrowsError(try WaveStation.seeded(.track, id: invalid, title: "Name"))
        }
    }
    func testAutoQualityRespectsMeteringAndLowDataMode() {
        let wifi = QualityConnection(known: true, connected: true, unmetered: true, expensive: false, constrained: false)
        let cellular = QualityConnection(known: true, connected: true, unmetered: false, expensive: true, constrained: false)
        let hotspot = QualityConnection(known: true, connected: true, unmetered: true, expensive: true, constrained: false)
        let saver = QualityConnection(known: true, connected: true, unmetered: true, expensive: false, constrained: true)
        XCTAssertEqual(AudioQualityMode.automatic.resolved(on: wifi), .high)
        for connection in [QualityConnection(), cellular, hotspot, saver] {
            XCTAssertEqual(AudioQualityMode.automatic.resolved(on: connection), .economy)
            XCTAssertEqual(AudioQualityMode.high.resolved(on: connection), .high)
        }
        XCTAssertEqual(AudioQualityMode.economy.resolved(on: wifi), .economy)
    }
    func testLegacyEconomyChoosesLowestFullMP3AndHighChoosesHighest() {
        let variants: [[String: Any]] = [
            ["codec": "mp3", "preview": false, "bitrateInKbps": 320],
            ["codec": "mp3", "preview": true, "bitrateInKbps": 64],
            ["codec": "aac", "preview": false, "bitrateInKbps": 96],
            ["codec": "mp3", "preview": false],
            ["codec": "mp3", "preview": false, "bitrateInKbps": 128]]
        XCTAssertEqual(ResolvedAudioQuality.economy.orderedLegacyVariants(variants).compactMap { $0["bitrateInKbps"] as? Int }, [128, 320])
        XCTAssertEqual(ResolvedAudioQuality.high.orderedLegacyVariants(variants).compactMap { $0["bitrateInKbps"] as? Int }, [320, 128])
        XCTAssertEqual(ResolvedAudioQuality.economy.orderedLegacyVariants(variants).count, 3)
    }
    func testDownloadQualityChangesOriginalFingerprintButNotReplacementFile() throws {
        XCTAssertNotEqual(ResolvedAudioQuality.high.downloadFingerprint(replacement: nil), ResolvedAudioQuality.economy.downloadFingerprint(replacement: nil))
        let url = URL(string: "https://example.com/replacement.mp3")!
        XCTAssertEqual(ResolvedAudioQuality.high.downloadFingerprint(replacement: url), ResolvedAudioQuality.economy.downloadFingerprint(replacement: url))
        let json = #"{"id":"1:original","track":{"id":"1","title":"Song","artist":"Artist"},"metadata":{"id":"1","title":"Song","artist":"Artist","audio":"https://music.yandex.ru/track/1"},"fileName":"abc.mp3","bytes":42,"replacement":false,"fingerprint":"original","saved":0}"#
        let old = try JSONDecoder().decode(OfflineRecord.self, from: Data(json.utf8))
        XCTAssertNil(old.requestedQuality)
        XCTAssertEqual(old.fileName, "abc.mp3")
    }
    #if canImport(CryptoKit)
    func testQualityIsIncludedInBothSignedMessageAndAPIParameters() throws {
        for (quality, signature) in [(ResolvedAudioQuality.economy, "oNIPt1gUOEuKtr0Cxir5H82W2ft/4Ez0OqaehFk0V94"), (.high, "Nglg3kZY+S4Nj3od4Tx3XFZ6F679o6dKw7AZw8vbsa8")] {
            let url = MusicFileRequest.url(trackID: "123", timestamp: "1700000000", quality: quality)
            let items = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
            let query = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
            XCTAssertEqual(query["quality"], quality.rawValue)
            XCTAssertEqual(query["sign"], signature)
            XCTAssertEqual(query["transports"], "raw")
            XCTAssertEqual(query["codecs"], "mp3")
            XCTAssertFalse(url.absoluteString.contains("+"))
        }
    }
    #endif
}
