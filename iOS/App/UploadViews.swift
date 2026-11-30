import SwiftUI

/// A row's quiet mark for an item not on the server yet: an arrow while it waits, a warning when
/// it isn't uploading (refused, or failing again and again). Nothing once it's uploaded.
struct UploadBadge: View {
    let state: UploadState

    var body: some View {
        switch state {
        case .uploaded:
            EmptyView()
        case .waiting:
            Image(systemName: "arrow.up.circle")
                .foregroundStyle(.tertiary)
                .accessibilityLabel("Waiting to upload")
        case .failed:
            Image(systemName: "exclamationmark.arrow.circlepath")
                .foregroundStyle(Theme.Tint.warning)
                .accessibilityLabel("Not uploaded")
        }
    }
}

/// The preview's line about uploading: waiting, or not uploaded with why and Retry.
struct UploadStatusBanner: View {
    let state: UploadState
    let retry: () -> Void

    var body: some View {
        switch state {
        case .uploaded:
            EmptyView()
        case .waiting:
            Label("Waiting to upload", systemImage: "arrow.up.circle")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, Theme.Space.xs)
        case .failed(let reason):
            HStack(alignment: .top, spacing: Theme.Space.m) {
                Image(systemName: "exclamationmark.arrow.circlepath").foregroundStyle(Theme.Tint.warning)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Not uploaded").font(.subheadline.weight(.semibold))
                    Text(reason).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Button("Retry", action: retry)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            .padding(Theme.Space.m)
            .background(Theme.Tint.warning.opacity(0.08), in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            .padding(.horizontal, Theme.Space.l)
            .padding(.vertical, Theme.Space.xs)
            .accessibilityElement(children: .combine)
        }
    }
}
