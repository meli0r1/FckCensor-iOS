import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum MusicRequest {
    static func request(path: String, token: String, query: [URLQueryItem] = [], body: [String: Any]? = nil, form: [URLQueryItem]? = nil) throws -> URLRequest {
        var request = URLRequest(url: url(path: path, query: query), timeoutInterval: 20)
        request.setValue("OAuth " + token, forHTTPHeaderField: "Authorization")
        request.setValue("ru", forHTTPHeaderField: "Accept-Language")
        if let body = body {
            request.httpMethod = "POST"; request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        if let form = form {
            request.httpMethod = "POST"; request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            var encoded = URLComponents(); encoded.queryItems = form
            request.httpBody = encoded.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B").data(using: .utf8)
        }
        return request
    }
    static func searchQuery(_ text: String) -> [URLQueryItem]? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return [URLQueryItem(name: "text", value: text), URLQueryItem(name: "type", value: "all"),
            URLQueryItem(name: "page", value: "0"), URLQueryItem(name: "nocorrect", value: "False"),
            URLQueryItem(name: "playlist-in-best", value: "True")]
    }

    static func url(path: String, query: [URLQueryItem] = []) -> URL {
        var components = URLComponents(string: "https://api.music.yandex.net")!
        components.path = "/" + path
        if !query.isEmpty {
            components.queryItems = query
            // The server decodes query strings as form data, where a literal + means space.
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        return components.url!
    }
}
