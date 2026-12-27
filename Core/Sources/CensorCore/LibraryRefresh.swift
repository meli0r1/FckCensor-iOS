import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Owns refresh work independently of the view that happens to await it.
/// A second caller joins the same operation instead of returning early or
/// starting another request. A new account/key invalidates the previous work.
@MainActor
final class RefreshOperation {
    private struct Active {
        let id: UUID
        let key: String
        let task: Task<Void, Never>
    }
    private var active: Active?

    var isRunning: Bool { active != nil }

    func run(key: String = "default", operation: @escaping @MainActor () async -> Void) async {
        if let current = active, current.key == key {
            await current.task.value
            return
        }
        active?.task.cancel()
        let id = UUID()
        let task = Task { @MainActor [weak self] in
            defer { self?.finish(id) }
            guard !Task.isCancelled else { return }
            await operation()
        }
        active = Active(id: id, key: key, task: task)
        await task.value
    }

    func cancel() {
        active?.task.cancel()
        active = nil
    }

    private func finish(_ id: UUID) {
        if active?.id == id { active = nil }
    }
}

enum RefreshCancellation {
    static func isCancelled(_ error: Error) -> Bool {
        var current: Error? = error
        // Foundation can wrap URL loading errors. Bound traversal in case an
        // external error supplies a cyclic or excessively deep cause chain.
        for _ in 0..<8 {
            guard let error = current else { return false }
            if error is CancellationError { return true }
            let value = error as NSError
            if value.domain == NSURLErrorDomain && value.code == URLError.cancelled.rawValue { return true }
            current = value.userInfo[NSUnderlyingErrorKey] as? Error
        }
        return false
    }
}

enum CatalogUpdateError: LocalizedError, Equatable {
    case invalidResponse
    case response(Int)

    var errorDescription: String? {
        switch self {
        case .invalidResponse: return "Сервер базы замен вернул некорректный ответ."
        case .response(let status): return "Сервер базы замен ответил HTTP \(status)."
        }
    }
}

struct CatalogUpdate: Sendable {
    let data: Data
    let tracks: [CensorTrack]

    static func request(now: Date = Date()) -> URLRequest {
        var components = URLComponents(url: CatalogParser.source, resolvingAgainstBaseURL: false)!
        let milliseconds = now.timeIntervalSince1970 * 1000
        let nonce = milliseconds.isFinite ? String(format: "%.0f", milliseconds) : UUID().uuidString
        components.queryItems = (components.queryItems ?? []) + [URLQueryItem(name: "t", value: nonce)]
        var request = URLRequest(url: components.url!, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
            timeoutInterval: 40)
        request.httpMethod = "GET"
        request.setValue("F_ckCensor-iOS", forHTTPHeaderField: "User-Agent")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        return request
    }

    static func fetch(session: URLSession = .shared, now: Date = Date()) async throws -> CatalogUpdate {
        do {
            try Task.checkCancellation()
            let (data, response) = try await session.data(for: request(now: now))
            try Task.checkCancellation()
            guard let response = response as? HTTPURLResponse else { throw CatalogUpdateError.invalidResponse }
            guard response.statusCode == 200 else { throw CatalogUpdateError.response(response.statusCode) }
            let tracks = try await Task.detached(priority: .userInitiated) {
                try CatalogParser.parse(data)
            }.value
            try Task.checkCancellation()
            return CatalogUpdate(data: data, tracks: tracks)
        } catch {
            if Task.isCancelled || RefreshCancellation.isCancelled(error) { throw CancellationError() }
            throw error
        }
    }
}
