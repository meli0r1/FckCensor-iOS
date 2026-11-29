import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

struct PlaybackFailure: LocalizedError {
    let detail: String
    var errorDescription: String? { detail }

    static func network(_ error: Error, stage: String, url: URL) -> PlaybackFailure {
        let ns = error as NSError
        let host = url.host ?? "неизвестный сервер"
        let reason: String
        switch ns.code {
        case URLError.cannotFindHost.rawValue, URLError.dnsLookupFailed.rawValue:
            reason = "DNS не нашёл сервер. Попробуйте другую сеть: мобильный интернет вместо Wi-Fi или наоборот."
        case URLError.notConnectedToInternet.rawValue: reason = "Нет подключения к интернету."
        case URLError.timedOut.rawValue: reason = "Сервер не ответил вовремя."
        default: reason = "Сетевая ошибка \(ns.domain), код \(ns.code)."
        }
        // Never include a signed media URL, request headers, or account token.
        return PlaybackFailure(detail: "\(stage) · \(host)\n\(reason)")
    }
}

enum MediaAddress {
    static func https(_ value: String) -> URL? {
        var text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("//") { text = "https:" + text }
        else if !text.contains("://") { text = "https://" + text }
        guard var components = URLComponents(string: text),
              let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = components.host, !host.isEmpty,
              !host.contains(where: { $0.isWhitespace }), components.user == nil, components.password == nil else { return nil }
        components.scheme = "https"
        return components.url
    }

    static func fileInfoURLs(_ data: Data) throws -> [URL] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = root["result"] as? [String: Any],
              let info = result["downloadInfo"] as? [String: Any],
              info["transport"] as? String == "raw", info["preview"] as? Bool != true else {
            throw PlaybackFailure(detail: "Яндекс не предоставил обычный аудиофайл для этого аккаунта.")
        }
        var values = info["urls"] as? [String] ?? []
        if let primary = info["url"] as? String { values.insert(primary, at: 0) }
        var seen = Set<URL>()
        let urls = values.compactMap(https).filter { seen.insert($0).inserted }
        guard !urls.isEmpty else { throw PlaybackFailure(detail: "В ответе Яндекса нет адресов аудиофайла.") }
        return urls
    }
}

enum AudioFormat {
    // GitHub serves extensionless tracks as application/octet-stream + nosniff.
    // Identify the container from bytes before saving it with a usable extension.
    static func fileExtension(_ data: Data) throws -> String {
        let bytes = Array(data.prefix(16))
        if bytes.starts(with: [0x49, 0x44, 0x33]) { return "mp3" }
        if bytes.count >= 2, bytes[0] == 0xff, bytes[1] & 0xe0 == 0xe0 {
            return bytes[1] & 0xf6 == 0xf0 ? "aac" : "mp3"
        }
        if bytes.count >= 8, String(bytes: bytes[4..<8], encoding: .ascii) == "ftyp" { return "m4a" }
        if bytes.starts(with: Array("fLaC".utf8)) { return "flac" }
        if bytes.count >= 12, bytes.starts(with: Array("RIFF".utf8)),
           String(bytes: bytes[8..<12], encoding: .ascii) == "WAVE" { return "wav" }
        throw PlaybackFailure(detail: "Сервер вернул файл, который не удалось распознать как поддерживаемое аудио.")
    }
}

struct DownloadDocument {
    let host: String
    let path: String
    let timestamp: String
    let salt: String

    static func parse(_ data: Data) throws -> DownloadDocument {
        let delegate = DownloadXML()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        guard parser.parse(), delegate.root == "download-info",
              let hostText = delegate.value("host"), let hostURL = MediaAddress.https(hostText),
              let host = hostURL.host, hostURL.path.isEmpty || hostURL.path == "/",
              let path = delegate.value("path"), path.hasPrefix("/"),
              let timestamp = delegate.value("ts"), let salt = delegate.value("s") else {
            throw PlaybackFailure(detail: "Яндекс вернул некорректное описание аудиофайла.")
        }
        return DownloadDocument(host: host, path: path, timestamp: timestamp, salt: salt)
    }
}

private final class DownloadXML: NSObject, XMLParserDelegate {
    var root: String?
    private var values: [String: String] = [:]
    private var element = ""
    func value(_ key: String) -> String? {
        guard let text = values[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }
    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName qName: String?, attributes: [String: String]) {
        if root == nil { root = name }
        element = name
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if ["host", "path", "ts", "s"].contains(element) { values[element, default: ""] += string }
    }
    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        if let string = String(data: CDATABlock, encoding: .utf8) { self.parser(parser, foundCharacters: string) }
    }
    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName qName: String?) { element = "" }
}
