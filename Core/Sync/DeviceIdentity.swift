import Foundation

/// This device, as copies name it: a random id made once (kept in `defaults`, so on iOS the share
/// extension and widgets stamp the same id as the app) and the name people know it by.
nonisolated struct DeviceIdentity: Equatable, Sendable {
    var id: String
    var name: String

    static let idKey = "deviceIdentityId"

    /// The id stored in `defaults`, made the first time it's asked for.
    static func id(in defaults: UserDefaults) -> String {
        if let id = defaults.string(forKey: idKey), !id.isEmpty { return id }
        let id = UUID().uuidString.lowercased()
        defaults.set(id, forKey: idKey)
        return id
    }

    /// iOS only tells apps a generic name ("iPhone"): with the account's username that becomes
    /// "Roham's iPhone". A real name (a Mac's, or an iPhone that gives it) is kept as it is.
    static func name(system: String, model: String, username: String?) -> String {
        let system = system.trimmingCharacters(in: .whitespaces)
        guard system.isEmpty || system == model else { return system }
        guard let username, let first = username.first else { return model }
        return "\(first.uppercased())\(username.dropFirst())’s \(model)"
    }
}
