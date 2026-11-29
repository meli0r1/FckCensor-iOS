import Foundation
import Security

enum YandexError: LocalizedError {
    case unauthorized, response(Int), malformed, keychain(OSStatus)
    var errorDescription: String? {
        switch self {
        case .unauthorized: return "Яндекс отклонил токен. Введите действующий токен Яндекс Музыки."
        case .response(let code): return "Яндекс ответил ошибкой \(code). Повторите позже."
        case .malformed: return "Формат ответа Яндекс Музыки изменился."
        case .keychain: return "Не удалось сохранить токен в защищённом хранилище."
        }
    }
}

@MainActor
enum TokenStore {
    private static var migrated = false
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "FckCensor") + ".yandex",
         kSecAttrAccount as String: "music-token"]
    }
    static func read() -> String? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        if !migrated {
            // Playback and preparing the next track must also work while the phone is locked.
            migrated = SecItemUpdate(query as CFDictionary, [kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly] as CFDictionary) == errSecSuccess
        }
        return String(data: data, encoding: .utf8)
    }
    static func save(_ token: String) throws {
        let data = Data(token.utf8)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly] as CFDictionary)
        if status == errSecItemNotFound {
            var request = query
            request[kSecValueData as String] = data
            request[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let added = SecItemAdd(request as CFDictionary, nil)
            guard added == errSecSuccess else { throw YandexError.keychain(added) }
        } else if status != errSecSuccess { throw YandexError.keychain(status) }
        migrated = true
    }
    static func delete() { SecItemDelete(query as CFDictionary); migrated = false }
}

enum YandexLibrary {
    // Dedicated ephemeral session: credentials only go to the fixed API origin.
    static func load(token: String) async throws -> (uid: String, tracks: [YandexTrack]) {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        func get(_ path: String, query: [URLQueryItem] = []) async throws -> [String: Any] {
            var components = URLComponents(string: "https://api.music.yandex.net/" + path)!
            if !query.isEmpty { components.queryItems = query }
            var request = URLRequest(url: components.url!)
            request.timeoutInterval = 30
            request.setValue("OAuth " + token, forHTTPHeaderField: "Authorization")
            let (data, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 401 || status == 403 { throw YandexError.unauthorized }
            guard status == 200 else { throw YandexError.response(status) }
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any], object["result"] != nil else {
                throw YandexError.malformed
            }
            return object
        }
        let status = try await get("account/status")
        guard let result = status["result"] as? [String: Any], let account = result["account"] as? [String: Any],
              let uid = CatalogParser.identifier(account["uid"]), uid.allSatisfy({ $0.isNumber }), !uid.isEmpty else {
            throw YandexError.malformed
        }
        let likes = try await get("users/\(uid)/likes/tracks")
        guard let likedResult = likes["result"] as? [String: Any],
              let library = likedResult["library"] as? [String: Any],
              let entries = library["tracks"] as? [[String: Any]] else { throw YandexError.malformed }
        var seen = Set<String>()
        let ids = entries.compactMap { CatalogParser.identifier($0["id"]) }.filter { seen.insert($0).inserted }
        var tracks: [String: YandexTrack] = [:]
        for start in stride(from: 0, to: ids.count, by: 100) {
            try Task.checkCancellation()
            let batch = Array(ids[start..<min(start + 100, ids.count)])
            let response = try await get("tracks", query: [URLQueryItem(name: "track-ids", value: batch.joined(separator: ","))])
            guard let values = response["result"] as? [[String: Any]] else { throw YandexError.malformed }
            for value in values {
                if let track = YandexTrack.parse(value) { tracks[track.id] = track }
            }
        }
        return (uid, ids.map { tracks[$0] ?? YandexTrack(id: $0, title: "Трек \($0)", artist: "Метаданные недоступны", cover: nil) })
    }
}
