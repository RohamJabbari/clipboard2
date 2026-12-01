import SwiftUI

// Share links and Wi-Fi networks in the panel (docs/features/sharing.md).

/// A QR code on white (phones read it in dark mode too), crisp at any size.
struct QRCodeImage: View {
    let text: String
    var size: CGFloat = 180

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
        .padding(8)
        .background(.white, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityLabel("QR code")
    }
}

/// Share Link / Share as QR in the right pane: how long and whether once, then the link, its QR
/// code, Copy and Send.
struct ShareLinkPane: View {
    @Bindable var draft: ShareLinkDraft
    let model: PanelViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(draft.item.isSecret ? "Share Link" : "Share as QR Code", systemImage: "qrcode")
                .font(.headline)
            Text(draft.title)
                .font(.title3.weight(.semibold))
                .lineLimit(2)
            if let made = draft.made {
                HStack {
                    Spacer()
                    QRCodeImage(text: made.url.absoluteString)
                    Spacer()
                }
                Text(made.url.absoluteString)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .lineLimit(3)
                    .truncationMode(.middle)
                Text(draft.summary)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                HStack {
                    Button("Copy Link") { model.copyShareLink() }
                        .keyboardShortcut(.defaultAction)
                    ShareLink(item: made.url) { Label("Send…", systemImage: "square.and.arrow.up") }
                }
            } else {
                Text("Anyone with the link can open it in a browser. It's encrypted on this Mac; the key is only in the link, never on the server.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Picker("Expires after", selection: $draft.expiry) {
                    ForEach(ShareExpiry.allCases) { Text($0.title).tag($0) }
                }
                .fixedSize()
                Toggle("One-time link (only the first person to open it sees it)", isOn: $draft.oneTime)
                if let error = draft.error {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.orange)
                }
                HStack {
                    if draft.isWorking { ProgressView().controlSize(.small) }
                    Spacer()
                    Button("Make Link") { model.createShareLink() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(draft.isWorking)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// A Wi-Fi network in Auth: its name, security and password, the QR code phones scan to join,
/// and Share Link. Inside an open Auth the password shows without asking (it asked on the way in).
struct WiFiPreview: View {
    let ref: SecretRef
    let network: WiFiInfo
    var onEdit: (() -> Void)?
    var model: PanelViewModel?
    @Environment(AppEnvironment.self) private var env
    @State private var password: String?
    @State private var showsPassword = false
    @State private var copied: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "wifi")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(Color.blue.gradient, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(ref.name).font(.title3.weight(.semibold)).lineLimit(2)
                    if ref.name != network.ssid { Text(network.ssid).foregroundStyle(.secondary).lineLimit(1) }
                }
            }
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    Text("Network").foregroundStyle(.secondary)
                    Text(network.ssid).textSelection(.enabled).lineLimit(2)
                    copyButton("ssid") { copy(network.ssid, field: "ssid", clears: false) }
                }
                GridRow {
                    Text("Security").foregroundStyle(.secondary)
                    Text(network.security.title + (network.isHidden ? " · Hidden network" : ""))
                    Color.clear.frame(width: 1, height: 1)
                }
                if network.security.needsPassword {
                    GridRow {
                        Text("Password").foregroundStyle(.secondary)
                        Text(showsPassword ? (password ?? "") : "••••••••••")
                            .font(.body.monospaced())
                            .foregroundStyle(showsPassword ? .primary : .secondary)
                            .textSelection(.enabled)
                            .lineLimit(3)
                            .accessibilityLabel(showsPassword ? "Password" : "Hidden password")
                        HStack(spacing: 6) {
                            Button(showsPassword ? "Hide" : "Show") { toggle() }
                            copyButton("password") { copyPassword() }
                        }
                    }
                }
            }
            if let joinString {
                VStack(alignment: .leading, spacing: 6) {
                    QRCodeImage(text: joinString, size: 150)
                    Text("Scan with a phone's camera to join.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } else {
                Button("Show QR Code") { Task { await unlock() } }
            }
            HStack {
                if let onEdit { Button("Edit…", action: onEdit) }
                if let model, model.canShareLink(.secret(ref)) {
                    Button("Share Link…") { model.beginShareLink(.secret(ref)) }
                        .help("A link and QR code anyone can open, for 24 hours by default")
                }
                Spacer()
                SecretUnlockControl(secrets: env.secrets)
                    .controlSize(.small)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: ref.id) {
            reset()
            // Inside an open Auth (or the unlock window) it's there at once; otherwise on request.
            if env.secrets.access.allows(.app, now: .now) || env.secrets.isUnlocked { password = SecretVault.value(id: ref.id) }
        }
        .onDisappear { reset() }
    }

    /// The join string once the password is at hand (an open network needs none).
    private var joinString: String? {
        guard !network.security.needsPassword || password != nil else { return nil }
        return network.joinString(password: password ?? "")
    }

    private func unlock() async {
        if password == nil { password = await env.secrets.reveal(ref, reason: "show the password for “\(ref.name)”") }
    }

    private func toggle() {
        if showsPassword {
            showsPassword = false
            return
        }
        Task {
            await unlock()
            showsPassword = password != nil
        }
    }

    private func copyPassword() {
        Task {
            await unlock()
            if let password { copy(password, field: "password", clears: true) }
        }
    }

    /// Never kept in history; the password clears like any secret.
    private func copy(_ text: String, field: String, clears: Bool) {
        model?.noteAuthUse(.secret(ref))
        env.paste.writeSecret(text, clearAfter: clears ? env.prefs.secretClearSeconds : 0)
        copied = field
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            if copied == field { copied = nil }
        }
    }

    private func copyButton(_ field: String, action: @escaping () -> Void) -> some View {
        Button(copied == field ? "Copied" : "Copy", action: action)
            .help("Not kept in history")
    }

    private func reset() {
        password = nil
        showsPassword = false
        copied = nil
    }
}
