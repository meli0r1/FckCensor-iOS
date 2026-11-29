import Foundation

struct OfflineRecord: Identifiable, Codable, Sendable {
    let id: String
    let track: YandexTrack
    let metadata: CensorTrack
    let fileName: String
    let coverName: String?
    let bytes: Int64
    let replacement: Bool
    let fingerprint: String
    let saved: Date
    var requestedQuality: ResolvedAudioQuality? = nil

    static func safeFile(_ name: String, in directory: URL) -> URL? {
        guard !name.isEmpty, name != ".", name != "..", name.utf8.allSatisfy({
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45,46,95].contains($0)
        }) else { return nil }
        return directory.appendingPathComponent(name)
    }
    func media(in directory: URL) -> CensorTrack? {
        guard let file = Self.safeFile(fileName, in: directory), FileManager.default.fileExists(atPath: file.path) else { return nil }
        let cover = coverName.flatMap { Self.safeFile($0, in: directory) }.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
        return CensorTrack(id: metadata.id, title: metadata.title, artist: metadata.artist, cover: cover ?? metadata.cover,
            audio: file, durationMs: metadata.durationMs, artistID: metadata.artistID, albumID: metadata.albumID, lyricsURL: metadata.lyricsURL)
    }
}
