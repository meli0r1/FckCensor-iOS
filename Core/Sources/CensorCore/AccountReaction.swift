import Foundation

struct AccountReaction {
    let uid: String
    let trackID: String
    let dislike: Bool
    let remove: Bool
    var path: String { "users/\(uid)/\(dislike ? "dislikes" : "likes")/tracks/\(remove ? "remove" : "add-multiple")" }
    var form: [URLQueryItem] { [URLQueryItem(name: "track-ids", value: trackID)] }
    static func acknowledged(_ result: Any) -> Bool {
        guard let object = result as? [String: Any], let value = CatalogParser.identifier(object["revision"]), let revision = Int64(value) else { return false }
        return revision >= 0
    }
}
