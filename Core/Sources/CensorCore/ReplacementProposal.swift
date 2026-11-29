import Foundation

struct ReplacementProposal: Identifiable, Sendable {
    let id: String
    let title: String
    let artist: String
    let replacementURL: URL?
    var receiptKey: String { (replacementURL == nil ? "track_" : "track-wrong_") + id }
    var receiptValue: String { replacementURL?.absoluteString ?? "sent" }

    func payload(comment: String, source: String, clientID: String) throws -> ModerationReport {
        guard !id.isEmpty, id.utf8.allSatisfy({ (48...57).contains($0) }), let number = Int64(id), number > 0 else {
            throw ProposalError.invalidTrack
        }
        let comment = String(comment.trimmingCharacters(in: .whitespacesAndNewlines).prefix(500))
        return ModerationReport(track_id: number, title: String(title.prefix(300)), artists: String(artist.prefix(300)),
            client_id: clientID, comment: comment.isEmpty ? nil : comment, source_url: try Self.sourceURL(source),
            wrong: replacementURL == nil ? nil : true)
    }

    static func sourceURL(_ text: String) throws -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let forbidden = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
        guard text.count <= 500, !text.unicodeScalars.contains(where: { forbidden.contains($0) }),
              let url = URL(string: text), let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else { throw ProposalError.invalidSource }
        let path = (url.path.removingPercentEncoding ?? url.path).lowercased()
        let blocked = [".exe", ".msi", ".bat", ".cmd", ".scr", ".apk", ".dmg", ".pkg", ".zip", ".rar", ".7z", ".js", ".vbs", ".ps1"]
        guard !blocked.contains(where: { path.hasSuffix($0) }) else { throw ProposalError.invalidSource }
        return url.absoluteString
    }
}

struct ModerationReport: Encodable, Sendable {
    let track_id: Int64
    let type = "track"
    let replaced = false
    let title: String
    let artists: String
    let client_id: String
    let comment: String?
    let source_url: String?
    let wrong: Bool?
}

enum ProposalError: LocalizedError {
    case invalidTrack, invalidSource, response(Int)
    var errorDescription: String? {
        switch self {
        case .invalidTrack: return "Для этого трека нельзя отправить предложение: отсутствует числовой ID Яндекса."
        case .invalidSource: return "Нужна ссылка http:// или https:// на версию без цензуры, до 500 символов, без пробелов. Ссылка на программу или архив не подойдёт."
        case .response(let status): return "Предложение не принято: сервер вернул HTTP \(status). Попробуй отправить позже."
        }
    }
}
