import Testing
import Foundation
import Vision
import ImageIO
@testable import Clipboard2

// Share links and Wi-Fi networks (docs/features/sharing.md), against docs/sync/test-vectors.json →
// `share`: the same vectors the share page's decryption and the server are tested with.

private enum ShareVectors {
    static let share: [String: Any] = {
        let url = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "docs/sync/test-vectors.json")
        let json = (try? JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]) ?? [:]
        return json["share"] as? [String: Any] ?? [:]
    }()

    static func bytes(_ v: [String: Any], _ key: String) -> Data { Data(base64Encoded: v[key] as? String ?? "") ?? Data([0xFF]) }
    static var items: [[String: Any]] { share["items"] as? [[String: Any]] ?? [] }
    static var wifi: [[String: Any]] { share["wifi"] as? [[String: Any]] ?? [] }
}

struct WiFiJoinStringTests {
    @Test func matchesTheVectors() throws {
        #expect(ShareVectors.wifi.count == 4)
        for v in ShareVectors.wifi {
            let security = try #require(WiFiSecurity(rawValue: v["security"] as? String ?? ""))
            let network = WiFiInfo(ssid: v["ssid"] as? String ?? "", security: security, hidden: v["hidden"] as? Bool ?? false)
            #expect(network.joinString(password: v["password"] as? String ?? "") == v["qr"] as? String)
        }
    }

    @Test func escapesEverySpecialCharacter() {
        #expect(WiFiInfo.escape(#"a\b;c,d:e"f"#) == #"a\\b\;c\,d\:e\"f"#)
        #expect(WiFiInfo.escape("Café 🚀") == "Café 🚀")
    }

    @Test func theQRCodeReadsBackAsTheJoinString() throws {
        let network = WiFiInfo(ssid: "Home;Net", security: .wpa3, hidden: true)
        let text = network.joinString(password: #"p@ss:w"rd"#)
        let image = try #require(QRCode.image(for: text))
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        try VNImageRequestHandler(cgImage: image).perform([request])
        #expect(request.results?.first?.payloadStringValue == text)
    }

    @Test func wifiFieldsSurviveTheSecretPayloadAndUnknownSecurityReadsAsWPA2() throws {
        let payload = SecretPayload(name: "Home", value: "pw", createdAt: 1, wifi: WiFiInfo(ssid: "Home Net", security: .wep))
        let json = try SyncPayload.secret(payload).canonicalJSON()
        #expect(String(decoding: json, as: UTF8.self).contains(#""wifi":{"security":"WEP","ssid":"Home Net"}"#))
        guard case .secret(let back) = try SyncPayload.decode(json) else { Issue.record("not a secret"); return }
        #expect(back.wifi == payload.wifi)
        let newer = Data(#"{"v":1,"type":"secret","name":"x","value":"y","createdAt":1,"wifi":{"ssid":"S","security":"WPA4"}}"#.utf8)
        guard case .secret(let read) = try SyncPayload.decode(newer) else { Issue.record("not a secret"); return }
        #expect(read.wifi?.security == .wpa2)
        // Secrets without a network keep their bytes (and fingerprints).
        let plain = try SyncPayload.secret(SecretPayload(name: "a", value: "b", createdAt: 1)).canonicalJSON()
        #expect(!String(decoding: plain, as: UTF8.self).contains("wifi"))
    }

    @Test func keychainDescriptionCarriesTheNetwork() {
        let extras = SecretExtras(wifi: WiFiInfo(ssid: "Home", security: .wpa2, hidden: true))
        #expect(SecretExtras(descriptionValue: extras.descriptionValue).wifi == extras.wifi)
        #expect(SecretExtras().descriptionValue == SecretExtras.plainDescription)
    }

    @Test func networksAreListedUnderWiFiInAuth() {
        let ref = SecretRef(id: "1", name: "Home", wifi: WiFiInfo(ssid: "Home"))
        #expect(AuthSource.of(ref) == .issuer(AuthSource.wifiGroup))
        #expect(!ref.isPassword)
    }
}

struct ShareCryptoTests {
    @Test func sealsEveryVectorByteForByteAndOpensIt() throws {
        let key = ShareVectors.bytes(ShareVectors.share, "key")
        let nonce = ShareVectors.bytes(ShareVectors.share, "nonce")
        #expect(ShareVectors.items.count == 4)
        for v in ShareVectors.items {
            let kind = try #require(ShareKind(rawValue: v["kind"] as? String ?? ""))
            #expect(ShareCrypto.aad(kind) == v["aad"] as? String)
            let plaintext = ShareVectors.bytes(v, "plaintext")
            let header = Data((v["header"] as? String ?? "").utf8)
            let file = v["file"] == nil ? nil : ShareVectors.bytes(v, "file")
            #expect(ShareCrypto.plaintext(header: header, file: file) == plaintext)
            #expect(try ShareCrypto.seal(plaintext, kind: kind, key: key, nonce: nonce) == ShareVectors.bytes(v, "sealed"))
            let opened = try ShareCrypto.open(ShareVectors.bytes(v, "sealed"), kind: kind, key: key)
            #expect(opened.header == (try JSONDecoder().decode(ShareHeader.self, from: header)))
            #expect(opened.file == file)
        }
    }

    @Test func theLinkCarriesTheKeyOnlyInItsFragment() throws {
        let link = try #require(ShareVectors.share["link"] as? [String: Any])
        let key = ShareVectors.bytes(ShareVectors.share, "key")
        #expect(ShareCrypto.base64url(key) == ShareVectors.share["keyBase64url"] as? String)
        let url = ShareCrypto.link(base: try #require(URL(string: link["base"] as? String ?? "")), id: link["id"] as? String ?? "",
                                   key: key, oneTime: true)
        #expect(url.absoluteString == link["url"] as? String)
        #expect(url.query == nil && !url.path.contains(ShareCrypto.base64url(key)))
        let parsed = try ShareCrypto.parse(url)
        #expect(parsed.key == key && parsed.oneTime && parsed.id == link["id"] as? String)
    }

    @Test func aWiFiShareCarriesItsJoinQRCode() throws {
        let item = ShareItem.wifi(name: "Home", network: WiFiInfo(ssid: "Home", security: .wpa2), password: "secret123")
        let key = ShareCrypto.newKey()
        let sealed = try ShareCrypto.seal(try ShareCrypto.plaintext(of: item), kind: .text, key: key)
        let header = try ShareCrypto.open(sealed, kind: .text, key: key).header
        #expect(header.type == "wifi" && header.ssid == "Home" && header.password == "secret123" && header.hidden == nil)
        let png = try #require(header.qr)
        let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        // One pixel per module: a version-2 code with its quiet zone is a few dozen pixels wide.
        #expect(image.width < 60)
        #expect(item.isSecret && item.kind == .text)
    }

    @Test func imagesGoAsFilesAndOversizedItemsAreRefused() throws {
        let image = ShareItem.image(name: "a.png", mime: "image/png", data: Data([1, 2, 3]))
        let key = ShareCrypto.newKey()
        let opened = try ShareCrypto.open(try ShareCrypto.seal(try ShareCrypto.plaintext(of: image), kind: .file, key: key), kind: .file, key: key)
        #expect(opened.file == Data([1, 2, 3]) && opened.header.size == 3 && opened.header.mime == "image/png")
        #expect(throws: ShareError.tooLarge) { try ShareCrypto.plaintext(of: .text(String(repeating: "x", count: 70_000))) }
        #expect(!image.isSecret)
    }

    @Test func eachLinkHasItsOwnKey() {
        #expect(ShareCrypto.newKey() != ShareCrypto.newKey())
        #expect(ShareCrypto.newKey().count == 32)
    }
}

@MainActor
struct ShareLinkDraftTests {
    @Test func makesOneLinkAndExplainsFailures() async {
        let draft = ShareLinkDraft(item: .secret(name: "API", value: "k"), title: "API")
        #expect(draft.oneTime)
        await draft.create { _, _, _ in throw SyncAPIError.server(status: 404, code: "not_found", message: "", retryAfter: nil) }
        #expect(draft.error == "This sync server doesn't have share links yet.")
        var calls = 0
        let made = MadeShare(url: URL(string: "https://example.com/s/x#k=y")!, expiresAt: .now, oneTime: true)
        await draft.create { _, expiry, oneTime in
            calls += 1
            #expect(expiry == .day && oneTime)
            return made
        }
        await draft.create { _, _, _ in
            calls += 1
            return made
        }
        #expect(calls == 1 && draft.made == made && draft.error == nil)
        #expect(!ShareLinkDraft(item: .text("hi"), title: "Text").oneTime)
    }
}

struct ShareAPITests {
    @Test func uploadsOnlyCiphertextAndBuildsTheLinkLocally() async throws {
        let transport = StubTransport(status: 201, body: #"{"id":"AAECAwQFBgcICQoLDA0ODw","expiresAt":1800000000000}"#)
        let api = SyncAPI(base: URL(string: "https://api.example/clipboard2")!, transport: transport) { "T" }
        let made = try await ShareLinkMaker(api: api, base: URL(string: "https://api.example/clipboard2")!)
            .make(.password(name: "GitHub", username: "me", password: "hunter2", urls: [], notes: nil), expiry: .week, oneTime: true)
        let request = try #require(transport.requests.first)
        #expect(request.url?.absoluteString == "https://api.example/clipboard2/v1/shares")
        let body = try #require(request.httpBody)
        let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(Set(json.keys) == ["kind", "ciphertext", "expiresIn", "oneTime"])
        #expect(json["expiresIn"] as? Int == 604_800_000 && json["oneTime"] as? Bool == true)
        #expect(!String(decoding: body, as: UTF8.self).contains("hunter2"))
        // The key is only in the link, and the link's key opens what was uploaded.
        let parsed = try ShareCrypto.parse(made.url)
        #expect(!String(decoding: body, as: UTF8.self).contains(ShareCrypto.base64url(parsed.key)))
        let sealed = try #require(Data(base64Encoded: json["ciphertext"] as? String ?? ""))
        #expect(try ShareCrypto.open(sealed, kind: .text, key: parsed.key).header.password == "hunter2")
        #expect(made.url.absoluteString.hasPrefix("https://api.example/clipboard2/s/AAECAwQFBgcICQoLDA0ODw#k="))
    }

    @Test func filesGoAsRawBytes() async throws {
        let transport = StubTransport(status: 201, body: #"{"id":"AAECAwQFBgcICQoLDA0ODw","expiresAt":1}"#)
        let api = SyncAPI(base: URL(string: "https://api.example")!, transport: transport) { "T" }
        _ = try await api.createShare(kind: .file, sealed: Data([1, 2, 3]), expiresIn: 3_600_000, oneTime: false)
        let request = try #require(transport.requests.first)
        #expect(request.url?.absoluteString == "https://api.example/v1/shares/file?expiresIn=3600000&oneTime=0")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/octet-stream")
        #expect(request.httpBody == Data([1, 2, 3]))
    }
}
