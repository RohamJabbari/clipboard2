import Foundation
import UniformTypeIdentifiers

// Share Link / Share as QR (docs/features/sharing.md): the item sealed on this Mac, a link and its
// QR code in the right pane, with Copy and Send (SwiftUI's ShareLink: the system sharing picker).

extension PanelViewModel {
    /// Offered on copied text and images, and on passwords, secrets and Wi-Fi networks, once signed in.
    func canShareLink(_ entry: PanelEntry) -> Bool {
        guard env.sync.isSignedIn else { return false }
        switch entry {
        case .clip(let item): return item.kind.isTextual || (item.kind == .image && item.imageFile != nil)
        case .secret: return true
        default: return false
        }
    }

    /// Opens the share pane for the entry. A secret's value is read first, after Touch ID (or the login
    /// password) every time, even inside an open Auth.
    func beginShareLink(_ entry: PanelEntry) {
        Task {
            guard let draft = await shareDraft(for: entry) else { return }
            showShareLink(draft)
        }
    }

    /// Seals and uploads; the pane then shows the link.
    func createShareLink() {
        guard let draft = shareLinkDraft else { return }
        let sync = env.sync
        Task { await draft.create { try await sync.makeShareLink($0, expiry: $1, oneTime: $2) } }
    }

    func copyShareLink() {
        guard let url = shareLinkDraft?.made?.url else { return }
        env.paste.writeSecret(url.absoluteString, clearAfter: 0)
        showNotice("Link copied")
    }

    private func shareDraft(for entry: PanelEntry) async -> ShareLinkDraft? {
        switch entry {
        case .clip(let item) where item.kind == .image:
            guard let file = item.imageFile, let data = try? Data(contentsOf: env.blobs.url(for: file)) else {
                showNotice("Couldn't read this image")
                return nil
            }
            guard data.count <= ShareCrypto.maxFileBytes - 4096 else {
                showNotice("Images up to 10 MB can be shared")
                return nil
            }
            let ext = (file as NSString).pathExtension
            let mime = UTType(filenameExtension: ext)?.preferredMIMEType ?? "image/png"
            let name = (item.label ?? "Image") + (ext.isEmpty ? "" : "." + ext)
            return ShareLinkDraft(item: .image(name: name, mime: mime, data: data), title: item.label ?? "Image")
        case .clip(let item):
            return ShareLinkDraft(item: .text(item.text), title: item.label ?? "Text")
        case .secret(let ref):
            guard let value = await env.secrets.revealForSharing(ref, reason: "share “\(ref.name)”") else { return nil }
            return ShareLinkDraft(item: Self.shareItem(for: ref, value: value, notes: env.secrets.notes(of: ref)), title: ref.name)
        default:
            return nil
        }
    }

    static func shareItem(for ref: SecretRef, value: String, notes: String?) -> ShareItem {
        if let wifi = ref.wifi { return .wifi(name: ref.name, network: wifi, password: value) }
        if ref.isPassword {
            return .password(name: ref.name, username: ref.username, password: value, urls: ref.urls, notes: notes)
        }
        return .secret(name: ref.name, value: value)
    }
}
