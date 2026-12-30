import SwiftUI

/// The preview's line about uploading: waiting, or not uploaded with why and Retry.
struct UploadStatusBanner: View {
    let state: UploadState
    let retry: () -> Void

    var body: some View {
        switch state {
        case .uploaded:
            EmptyView()
        case .waiting:
            Text("Waiting to upload")
                .font(.footnote)
                .foregroundStyle(Theme.soft)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Theme.Space.edge)
        case .failed(let reason):
            HStack(alignment: .firstTextBaseline, spacing: Theme.Space.m) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Not uploaded").font(Theme.Font.rowTitle).foregroundStyle(Theme.Tint.warning)
                    Text(reason).font(.footnote).foregroundStyle(Theme.soft)
                }
                Spacer(minLength: 0)
                Button("Retry", action: retry).buttonStyle(.word)
            }
            .padding(.horizontal, Theme.Space.edge)
            .accessibilityElement(children: .combine)
        }
    }
}
