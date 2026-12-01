import Foundation

/// How a Wi-Fi network is secured (docs/features/sharing.md → Wi-Fi entries).
nonisolated enum WiFiSecurity: String, CaseIterable, Codable, Identifiable, Sendable {
    case wpa = "WPA"
    case wpa2 = "WPA2"
    case wpa3 = "WPA3"
    case wep = "WEP"
    case none

    var id: String { rawValue }

    var title: String {
        switch self {
        case .wpa: "WPA"
        case .wpa2: "WPA2"
        case .wpa3: "WPA3"
        case .wep: "WEP"
        case .none: "None"
        }
    }

    var needsPassword: Bool { self != .none }

    /// `T:` in the join string: every WPA flavour is `WPA` there.
    var qrType: String {
        switch self {
        case .wpa, .wpa2, .wpa3: "WPA"
        case .wep: "WEP"
        case .none: "nopass"
        }
    }

    /// Unknown values (a newer client's) read as WPA2, the most common.
    init(from decoder: any Decoder) throws {
        self = WiFiSecurity(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .wpa2
    }
}

/// What makes a secret a Wi-Fi network: `wifi` on a `secret` payload. Its value is the password.
nonisolated struct WiFiInfo: Codable, Equatable, Hashable, Sendable {
    var ssid: String
    var security: WiFiSecurity
    /// Omitted when false.
    var hidden: Bool?

    init(ssid: String, security: WiFiSecurity = .wpa2, hidden: Bool = false) {
        self.ssid = ssid
        self.security = security
        self.hidden = hidden ? true : nil
    }

    var isHidden: Bool { hidden == true }

    /// The standard join string phones read from a QR code:
    /// `WIFI:T:WPA;S:<ssid>;P:<password>;H:true;;`, with `\ ; , : "` escaped.
    func joinString(password: String) -> String {
        var fields = ["T:" + security.qrType, "S:" + Self.escape(ssid)]
        if security.needsPassword { fields.append("P:" + Self.escape(password)) }
        if isHidden { fields.append("H:true") }
        return "WIFI:" + fields.map { $0 + ";" }.joined() + ";"
    }

    static func escape(_ text: String) -> String {
        var out = ""
        for character in text {
            if #"\;,:""#.contains(character) { out.append("\\") }
            out.append(character)
        }
        return out
    }
}
