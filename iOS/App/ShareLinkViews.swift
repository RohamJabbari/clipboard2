import SwiftUI

// Share links and Wi-Fi networks on iOS (docs/features/sharing.md): Share link on Auth's entries,
// Share as QR on copies, and a Wi-Fi network's join QR code.

/// A QR code on white (cameras read it in dark mode too), crisp at any size.
struct QRCodeView: View {
    let text: String
    var size: CGFloat = 220

    var body: some View {
        Group {
            if let image = QRCode.image(for: text, size: size) {
                Image(decorative: image, scale: 2)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: size, height: size)
            } else {
                Image(systemName: "qrcode").font(.system(size: size / 3)).foregroundStyle(.secondary)
            }
        }
        .padding(Theme.Space.m)
        .background(.white, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .accessibilityLabel("QR code")
    }
}

/// Share link / Share as QR: how long and whether once, then the link, its QR code, Copy and Send.
struct ShareLinkSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Bindable var draft: ShareLinkDraft

    var body: some View {
        NavigationStack {
            Form {
                if let made = draft.made {
                    Section {
                        VStack(spacing: Theme.Space.m) {
                            QRCodeView(text: made.url.absoluteString)
                            Text(draft.summary)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .listRowBackground(Color.clear)
                    }
                    Section {
                        Text(made.url.absoluteString)
                            .font(.footnote.monospaced())
                            .textSelection(.enabled)
                            .lineLimit(3)
                        Button("Copy link", systemImage: "doc.on.doc") {
                            UIPasteboard.general.url = made.url
                            model.show("Link copied")
                        }
                        ShareLink(item: made.url) { Label("Send…", systemImage: "square.and.arrow.up") }
                    }
                } else {
                    Section {
                        Picker("Expires after", selection: $draft.expiry) {
                            ForEach(ShareExpiry.allCases) { Text($0.title).tag($0) }
                        }
                        Toggle("One-time link", isOn: $draft.oneTime)
                    } footer: {
                        Text("Anyone with the link can open it in a browser\(draft.oneTime ? ", once" : ""). It's encrypted on this iPhone; the key is only in the link, never on the server.")
                    }
                    if let error = draft.error {
                        Section {
                            Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Theme.Tint.warning)
                        }
                    }
                    Section {
                        Button {
                            Task { await draft.create { try await model.makeShareLink($0, expiry: $1, oneTime: $2) } }
                        } label: {
                            HStack {
                                Text("Make link")
                                Spacer()
                                if draft.isWorking { ProgressView() }
                            }
                        }
                        .disabled(draft.isWorking)
                    }
                }
            }
            .navigationTitle(draft.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}

/// A Wi-Fi network: its join QR code, the password, Copy password and Share link. Auth was
/// unlocked on the way in, so nothing more is asked.
struct WiFiSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let secret: MobileSecret
    let network: WiFiInfo
    @State private var revealed = false
    @State private var sharing: ShareLinkDraft?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(spacing: Theme.Space.m) {
                        QRCodeView(text: network.joinString(password: secret.payload.value))
                        Text("Scan with a phone's camera to join.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                }
                Section {
                    LabeledContent("Network", value: network.ssid)
                    LabeledContent("Security", value: network.security.title + (network.isHidden ? ", hidden" : ""))
                    if network.security.needsPassword {
                        LabeledContent("Password") {
                            Text(revealed ? secret.payload.value : "••••••••")
                                .font(.body.monospaced())
                                .textSelection(.enabled)
                        }
                        Button(revealed ? "Hide password" : "Show password", systemImage: revealed ? "eye.slash" : "eye") {
                            withMotion { revealed.toggle() }
                        }
                        Button("Copy password", systemImage: "doc.on.doc") {
                            model.copySensitive(secret.payload.value, label: "Password copied")
                        }
                    }
                }
                if model.isSignedIn {
                    Section {
                        Button("Share link…", systemImage: "link") { Task { sharing = await model.shareDraft(for: secret) } }
                    }
                }
            }
            .navigationTitle(secret.payload.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .sheet(item: $sharing) { ShareLinkSheet(draft: $0) }
        }
    }
}
