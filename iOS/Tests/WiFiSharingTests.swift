import Foundation
import Testing
@testable import Clipboard2iOS

// Wi-Fi networks in Auth and share links on iOS (docs/features/sharing.md).

struct WiFiSharingTests {
    @Test func aWiFiDraftSavesTheNetworkAndKeepsItWhenEdited() {
        var draft = SecretDraft.newWiFi()
        #expect(draft.problem == "Enter the network name.")
        draft.ssid = "Home;Net"
        #expect(draft.problem == "Enter the password.")
        draft.value = "pw"
        draft.hidden = true
        #expect(draft.problem == nil)
        let payload = draft.payload(updating: nil)
        #expect(payload.name == "Home;Net" && payload.value == "pw" && payload.username == nil && payload.urls == nil)
        #expect(payload.wifi == WiFiInfo(ssid: "Home;Net", security: .wpa2, hidden: true))
        // Editing it opens as a network again, and keeps its creation time.
        var edited = SecretDraft(payload)
        #expect(edited.isWiFi && edited.ssid == "Home;Net" && edited.hidden)
        edited.security = .none
        let open = edited.payload(updating: payload)
        #expect(open.value == "" && open.wifi?.security == WiFiSecurity.none && open.createdAt == payload.createdAt)
        #expect(open.wifi?.joinString(password: open.value) == #"WIFI:T:nopass;S:Home\;Net;H:true;;"#)
    }

    @Test func loginsStayLogins() {
        var draft = SecretDraft(isLogin: true, site: "github.com")
        draft.username = "me"
        draft.value = "pw"
        #expect(draft.payload(updating: nil).wifi == nil)
    }

    @Test func networksAreListedUnderWiFi() {
        let secret = MobileSecret(id: "1", spaceId: "me",
                                  payload: SecretPayload(name: "Home", value: "pw", createdAt: 1, wifi: WiFiInfo(ssid: "Home")))
        #expect(AuthEntry.secret(secret).source(origins: [:]) == .issuer(AuthSource.wifiGroup))
    }

    @Test func aShareLinkSealsWhatThePageOpens() throws {
        let item = ShareItem.wifi(name: "Home", network: WiFiInfo(ssid: "Home"), password: "pw")
        let key = ShareCrypto.newKey()
        let sealed = try ShareCrypto.seal(try ShareCrypto.plaintext(of: item), kind: item.kind, key: key)
        let header = try ShareCrypto.open(sealed, kind: .text, key: key).header
        #expect(header.ssid == "Home" && header.password == "pw" && header.qr != nil)
        let link = ShareCrypto.link(base: SyncConfig.defaultAPIBase, id: "AAECAwQFBgcICQoLDA0ODw", key: key, oneTime: true)
        #expect(link.absoluteString.hasPrefix("https://origin.tail9bf9d6.ts.net/clipboard2/s/AAECAwQFBgcICQoLDA0ODw#k="))
        #expect(try ShareCrypto.parse(link).key == key)
    }
}
