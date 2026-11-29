import Foundation
import CryptoKit

actor AudioFiles {
    static let shared = AudioFiles()
    private let manager = FileManager.default
    private let limit = 200 * 1024 * 1024

    func cachedFile(for url: URL) throws -> URL? {
        let directory = manager.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("FckCensorAudio", isDirectory: true)
        let key = SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
        for ext in ["mp3", "m4a", "aac", "flac", "wav"] {
            let file = directory.appendingPathComponent(key).appendingPathExtension(ext)
            if manager.fileExists(atPath: file.path) {
                try? manager.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
                return file
            }
        }
        return nil
    }

    func prepare(_ url: URL, protecting currentFile: URL?, allowsCellular: Bool = true) async throws -> URL {
        let directory = manager.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("FckCensorAudio", isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let key = SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
        for ext in ["mp3", "m4a", "aac", "flac", "wav"] {
            let file = directory.appendingPathComponent(key).appendingPathExtension(ext)
            if manager.fileExists(atPath: file.path) {
                try? manager.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
                return file
            }
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.allowsCellularAccess = allowsCellular
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 180
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.setValue("audio/*, application/octet-stream;q=0.9", forHTTPHeaderField: "Accept")
        let downloaded: (URL, URLResponse)
        do { downloaded = try await session.download(for: request) }
        catch {
            if Task.isCancelled { throw CancellationError() }
            throw PlaybackFailure.network(error, stage: "Загрузка аудио", url: url)
        }
        let (temporary, response) = downloaded
        defer { try? manager.removeItem(at: temporary) }
        try Task.checkCancellation()
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw PlaybackFailure(detail: "Загрузка аудио · \(url.host ?? "")\nHTTP \(status). Файл недоступен.") }
        let size = (try manager.attributesOfItem(atPath: temporary.path)[.size] as? NSNumber)?.intValue ?? 0
        guard size > 0, size <= limit else { throw PlaybackFailure(detail: "Аудиофайл пуст или превышает размер кэша (200 МБ).") }
        let handle = try FileHandle(forReadingFrom: temporary)
        defer { try? handle.close() }
        let prefix = try handle.read(upToCount: 32) ?? Data()
        let ext = try AudioFormat.fileExtension(prefix)
        let destination = directory.appendingPathComponent(key).appendingPathExtension(ext)
        try Task.checkCancellation()
        if !manager.fileExists(atPath: destination.path) { try manager.moveItem(at: temporary, to: destination) }
        // Continue reading the audio cache when the screen locks during playback.
        try manager.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: destination.path)
        trim(directory, keeping: [destination, currentFile].compactMap { $0 })
        return destination
    }

    private func trim(_ directory: URL, keeping: [URL]) {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        let files = (try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))) ?? []
        let entries = files.compactMap { file -> (URL, Int, Date)? in
            guard let values = try? file.resourceValues(forKeys: keys) else { return nil }
            return (file, values.fileSize ?? 0, values.contentModificationDate ?? .distantPast)
        }.sorted { $0.2 < $1.2 }
        var total = entries.reduce(0) { $0 + $1.1 }
        for (file, size, _) in entries where total > limit && !keeping.contains(file) {
            do { try manager.removeItem(at: file); total -= size } catch { continue }
        }
    }
}
