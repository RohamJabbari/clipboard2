import Foundation
import CryptoKit

// Share links (docs/features/sharing.md → Share links): one item sealed with a fresh key, only the
// ciphertext uploaded, the key carried in the link's fragment, which never reaches the server.

/// How the server stores a share: small JSON, or a header followed by a file's bytes.
nonisolated enum ShareKind: String, Codable, Sendable {
    case text, file
}

/// How long a link works.
nonisolated enum ShareExpiry: Int64, CaseIterable, Identifiable, Sendable {
    case hour = 3_600_000
    case day = 86_400_000
    case week = 604_800_000

    var id: Int64 { rawValue }

    var title: String {
        switch self {
        case .hour: "1 hour"
        case .day: "24 hours"
        case .week: "7 days"
        }
    }
}

/// The JSON at the start of a share's plaintext. Readers ignore unknown fields; empty ones are left out.
nonisolated struct ShareHeader: Codable, Equatable, Sendable {
    var v = 1
    var type: String
    var text: String?
    var name: String?
    var value: String?
    var username: String?
    var password: String?
    var urls: [String]?
    var notes: String?
    var ssid: String?
    var security: String?
    var hidden: Bool?
    /// Wi-Fi: the join QR code as a PNG, one pixel per module (the page shows it scaled up).
    var qr: Data?
    var mime: String?
    var size: Int?
}

/// What the user shares.
nonisolated enum ShareItem: Sendable, Equatable {
    case text(String)
    case secret(name: String, value: String)
    case password(name: String, username: String?, password: String, urls: [String], notes: String?)
    case wifi(name: String, network: WiFiInfo, password: String)
    case image(name: String, mime: String, data: Data)
    case file(name: String, mime: String, data: Data)

    var kind: ShareKind {
        switch self {
        case .image, .file: .file
        default: .text
        }
    }

    /// Passwords, secrets and networks are one-time unless the user says otherwise; copies aren't.
    var isSecret: Bool {
        switch self {
        case .secret, .password, .wifi: true
        default: false
        }
    }

    var header: ShareHeader {
        let nonEmpty = { (text: String?) in text?.isEmpty == false ? text : nil }
        switch self {
        case .text(let text):
            return ShareHeader(type: "text", text: text)
        case .secret(let name, let value):
            return ShareHeader(type: "secret", name: nonEmpty(name), value: value)
        case .password(let name, let username, let password, let urls, let notes):
            return ShareHeader(type: "password", name: nonEmpty(name), username: nonEmpty(username), password: password,
                               urls: urls.isEmpty ? nil : urls, notes: nonEmpty(notes))
        case .wifi(let name, let network, let password):
            return ShareHeader(type: "wifi", name: nonEmpty(name),
                               password: network.security.needsPassword ? password : nil,
                               ssid: network.ssid, security: network.security.rawValue, hidden: network.hidden,
                               qr: QRCode.modulePNG(for: network.joinString(password: password)))
        case .image(let name, let mime, let data):
            return ShareHeader(type: "image", name: name, mime: mime, size: data.count)
        case .file(let name, let mime, let data):
            return ShareHeader(type: "file", name: name, mime: mime, size: data.count)
        }
    }

    var fileData: Data? {
        switch self {
        case .image(_, _, let data), .file(_, _, let data): data
        default: nil
        }
    }
}

nonisolated enum ShareError: Error, Equatable {
    case tooLarge
    case badLink
}

nonisolated enum ShareCrypto {
    /// Largest plaintext the server takes, per kind (it adds the AEAD overhead itself).
    static let maxTextBytes = 64 * 1024
    static let maxFileBytes = 10 * 1024 * 1024

    static func aad(_ kind: ShareKind) -> String { "c2/share/v1/" + kind.rawValue }

    /// `text`: the header JSON. `file`: the header JSON, a zero byte, then the file.
    static func plaintext(header: Data, file: Data?) -> Data {
        guard let file else { return header }
        return header + Data([0]) + file
    }

    static func plaintext(of item: ShareItem) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = plaintext(header: try encoder.encode(item.header), file: item.fileData)
        guard data.count <= (item.kind == .text ? maxTextBytes : maxFileBytes) else { throw ShareError.tooLarge }
        return data
    }

    /// A fresh random key for one share.
    static func newKey() -> Data {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    }

    static func seal(_ plaintext: Data, kind: ShareKind, key: Data, nonce: Data? = nil) throws -> Data {
        try SyncCrypto.seal(plaintext, key: key, aad: aad(kind), nonce: nonce)
    }

    /// The header JSON and (for files) the bytes after it.
    static func open(_ sealed: Data, kind: ShareKind, key: Data) throws -> (header: ShareHeader, file: Data?) {
        let plaintext = try SyncCrypto.open(sealed, key: key, aad: aad(kind))
        let split = kind == .file ? plaintext.firstIndex(of: 0) : nil
        let json = split.map { plaintext[plaintext.startIndex..<$0] } ?? plaintext[...]
        let file = split.map { Data(plaintext[plaintext.index(after: $0)...]) }
        return (try JSONDecoder().decode(ShareHeader.self, from: Data(json)), file)
    }

    /// `<API base>/s/<id>#k=<base64url key>`, plus `&o=1` for one-time links (the page asks before opening those).
    static func link(base: URL, id: String, key: Data, oneTime: Bool) -> URL {
        var text = base.appending(path: "s").appending(path: id).absoluteString + "#k=" + base64url(key)
        if oneTime { text += "&o=1" }
        return URL(string: text)!
    }

    /// The key and one-time flag from a link's fragment.
    static func parse(_ link: URL) throws -> (id: String, key: Data, oneTime: Bool) {
        guard let fragment = link.fragment else { throw ShareError.badLink }
        var fields: [String: String] = [:]
        for pair in fragment.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
            if parts.count == 2 { fields[parts[0]] = parts[1] }
        }
        guard let key = fields["k"].flatMap(fromBase64url), key.count == 32 else { throw ShareError.badLink }
        return (link.lastPathComponent, key, fields["o"] == "1")
    }

    /// RFC 4648 §5 without padding.
    static func base64url(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func fromBase64url(_ text: String) -> Data? {
        var base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        return Data(base64Encoded: base64)
    }
}

/// A link made: what to show, copy and send.
nonisolated struct MadeShare: Sendable, Equatable {
    var url: URL
    var expiresAt: Date
    var oneTime: Bool
}

/// Seals an item, uploads the ciphertext and builds its link.
nonisolated struct ShareLinkMaker: Sendable {
    let api: any SyncService
    var base: URL = SyncConfig.apiBase

    func make(_ item: ShareItem, expiry: ShareExpiry, oneTime: Bool) async throws -> MadeShare {
        let key = ShareCrypto.newKey()
        let sealed = try ShareCrypto.seal(try ShareCrypto.plaintext(of: item), kind: item.kind, key: key)
        let created = try await api.createShare(kind: item.kind, sealed: sealed, expiresIn: expiry.rawValue, oneTime: oneTime)
        return MadeShare(url: ShareCrypto.link(base: base, id: created.id, key: key, oneTime: oneTime),
                         expiresAt: Date(timeIntervalSince1970: TimeInterval(created.expiresAt) / 1000), oneTime: oneTime)
    }
}
