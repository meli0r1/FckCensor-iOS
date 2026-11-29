import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum ProposalDelivery: Equatable, Sendable { case sent, alreadyReceived }

// Same moderation queues and public insert-only API keys as assets/inject.js.
// This client has no access to TokenStore or an authenticated Yandex session.
struct ModerationClient {
    private let session: URLSession
    private static let ownURL = URL(string: "https://mrqlfhiqjinueibsxnof.supabase.co/rest/v1/reports")!
    private static let ownKey = "sb_publishable_6yhyZv93vTD26vz-F4VQSQ_pN12qEMn"
    private static let upstreamURL = URL(string: "https://pzomqvgckpgkshxhpite.supabase.co/rest/v1/reported_tracks")!
    private static let upstreamKey: String? = {
        let encoded = "nkrikZXlKaGJHY2lPaUpJVXpJMU5pSXNJblI1Y0NJNklrcFhWQ0o5LmV5SnBjM01pT2lKemRYQmhZbUZ6WlNJc0luSmxaaUk2SW5CNmIyMXhkbWRqYTNCbmEzTm9lR2h3YVhSbElpd2ljbTlzWlNJNkltRnViMjRpTENKcFlYUWlPakUzTnpVd05UZ3pOREVzSW1WNGNDSTZNakE1TURZek5ETTBNWDAuZ2dDeE0tdmVyM2dEV1VCV3loU0JmeTNuN3JwZFc4anRseFJRVkNYa2hOZ3x5b3VyIG1vbSBpcyBmYXR0o6O55"
        guard let data = Data(base64Encoded: String(encoded.dropFirst(5).dropLast(5))),
              let decoded = String(data: data, encoding: .utf8) else { return nil }
        return decoded.components(separatedBy: "|").first
    }()

    init(session: URLSession? = nil) {
        if let session = session { self.session = session }
        else {
            let config = URLSessionConfiguration.ephemeral
            config.httpShouldSetCookies = false
            config.httpCookieStorage = nil
            self.session = URLSession(configuration: config)
        }
    }

    func send(_ report: ModerationReport) async throws -> ProposalDelivery {
        // Require the queue that stores comments and source URLs to acknowledge the proposal.
        // A successful metadata-only mirror must never hide the loss of the proposed audio link.
        let status = try await post(Self.ownURL, key: Self.ownKey, body: JSONEncoder().encode(report), timeout: 20)
        if report.wrong != true, let key = Self.upstreamKey {
            let minimal = MirrorReport(track_id: report.track_id)
            // Like the original, complaints about an existing replacement go only to our queue.
            _ = try? await post(Self.upstreamURL, key: key, body: JSONEncoder().encode(minimal), timeout: 5)
        }
        return status == 409 ? .alreadyReceived : .sent
    }

    private struct MirrorReport: Encodable {
        let track_id: Int64
        let type = "track"
        let replaced = false
    }
    private func post(_ url: URL, key: String, body: Data, timeout: TimeInterval) async throws -> Int {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(key, forHTTPHeaderField: "apikey")
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        let result: (Data, URLResponse)
        do { result = try await session.data(for: request) }
        catch { throw PlaybackFailure.network(error, stage: "Отправка предложения", url: url) }
        let status = (result.1 as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(status) || status == 409 else { throw ProposalError.response(status) }
        return status
    }
}
