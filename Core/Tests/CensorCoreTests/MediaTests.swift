import XCTest
@testable import CensorCore

final class MediaTests: XCTestCase {
    func testExtensionlessMP3AndOtherContainers() throws {
        XCTAssertEqual(try AudioFormat.fileExtension(Data([0x49, 0x44, 0x33, 3, 0, 0])), "mp3")
        XCTAssertEqual(try AudioFormat.fileExtension(Data([0xff, 0xfb, 0x90, 0x64])), "mp3")
        XCTAssertEqual(try AudioFormat.fileExtension(Data([0xff, 0xf1, 0x50, 0x80])), "aac")
        XCTAssertEqual(try AudioFormat.fileExtension(Data([0, 0, 0, 24] + Array("ftypM4A ".utf8))), "m4a")
        XCTAssertEqual(try AudioFormat.fileExtension(Data("fLaC".utf8)), "flac")
        XCTAssertEqual(try AudioFormat.fileExtension(Data("RIFF0000WAVE".utf8)), "wav")
        XCTAssertThrowsError(try AudioFormat.fileExtension(Data("<html>Access denied</html>".utf8)))
        XCTAssertThrowsError(try AudioFormat.fileExtension(Data()))
    }

    func testDownloadXMLNormalizesHostAndReadsCDATA() throws {
        let xml = Data("""
        <download-info><host>\n  https://media.example.test/ \n</host>
        <path><![CDATA[/audio/a%20b]]></path><ts> 1234 </ts><s> salt </s></download-info>
        """.utf8)
        let document = try DownloadDocument.parse(xml)
        XCTAssertEqual(document.host, "media.example.test")
        XCTAssertEqual(document.path, "/audio/a%20b")
        XCTAssertEqual(document.timestamp, "1234")
        XCTAssertEqual(document.salt, "salt")
        XCTAssertThrowsError(try DownloadDocument.parse(Data("<download-info><host>bad host</host></download-info>".utf8)))
    }

    func testFileInfoPreservesAlternateCDNsAndRejectsEncryptedTransport() throws {
        let data = Data(#"{"result":{"downloadInfo":{"transport":"raw","url":" https://first.example/audio ","urls":["https://first.example/audio","//second.example/audio","http://third.example/audio"]}}}"#.utf8)
        let urls = try MediaAddress.fileInfoURLs(data)
        XCTAssertEqual(urls.map(\.host), ["first.example", "second.example", "third.example"])
        XCTAssertTrue(urls.allSatisfy { $0.scheme == "https" })
        let encrypted = Data(#"{"result":{"downloadInfo":{"transport":"encraw","url":"https://first.example/audio"}}}"#.utf8)
        XCTAssertThrowsError(try MediaAddress.fileInfoURLs(encrypted))
        XCTAssertNil(MediaAddress.https("file:///tmp/audio.mp3"))
        XCTAssertNil(MediaAddress.https("https://user:password@media.example/audio"))
    }

    func testDiagnosticNeverIncludesSignedQuery() {
        let url = URL(string: "https://media.example/audio?token=private&sign=secret")!
        let error = PlaybackFailure.network(URLError(.cannotFindHost), stage: "Аудио", url: url)
        XCTAssertTrue(error.detail.contains("media.example"))
        XCTAssertTrue(error.detail.contains("DNS"))
        XCTAssertFalse(error.detail.contains("private"))
        XCTAssertFalse(error.detail.contains("secret"))
    }
}
