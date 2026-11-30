import Foundation

/// The short preview notifications show for a copy ("“Meeting at 3”", "an image"), on the Mac and
/// on iOS. Never the content of anything that looks like a password, key or code (`SensitiveText`).
nonisolated enum CopyPreview {
    /// At most this many characters of a line are shown.
    static let maxLength = 40

    /// Said instead of the text of anything that looks like a password, key or code.
    static let sensitive = "sensitive text"

    /// "“first line”", "sensitive text" for something that looks secret, or "some text" when empty.
    static func text(_ text: String) -> String {
        if SensitiveText.detect(text) != nil { return sensitive }
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init)?
            .trimmingCharacters(in: .whitespaces) ?? ""
        return line.isEmpty ? "some text" : quoted(line)
    }

    /// A name or label, quoted and shortened.
    static func quoted(_ line: String) -> String { "“\(shorten(line))”" }

    static func shorten(_ line: String) -> String {
        line.count > maxLength ? line.prefix(maxLength - 1).trimmingCharacters(in: .whitespaces) + "…" : line
    }

    /// What a synced clip is: its label, its files, "an image", or its text.
    static func phrase(of clip: ClipPayload) -> String {
        if let label = clip.label?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty { return quoted(label) }
        switch ClipKind(rawValue: clip.kind) ?? .text {
        case .image:
            return "an image"
        case .file:
            let names = clip.fileBlobs?.map(\.name) ?? clip.files?.compactMap { URL(string: $0)?.lastPathComponent } ?? []
            if names.count == 1 { return quoted(names[0]) }
            return names.isEmpty ? "a file" : "\(names.count) files"
        case .text, .richText:
            return text(clip.text ?? clip.preview ?? "")
        }
    }

    /// "“Meeting at 3” copied on Roham's iPhone"; "An image copied on …".
    static func copiedOn(_ phrase: String, device: String?) -> String {
        let place = device.map { $0.trimmingCharacters(in: .whitespaces) }.flatMap { $0.isEmpty ? nil : $0 } ?? "another device"
        return capitalized(phrase) + " copied on " + place
    }

    /// Several at once: "3 copies from Roham's iPhone".
    static func copies(_ count: Int, device: String?) -> String {
        let place = device.map { $0.trimmingCharacters(in: .whitespaces) }.flatMap { $0.isEmpty ? nil : $0 } ?? "another device"
        return "\(count) copies from \(place)"
    }

    static func capitalized(_ phrase: String) -> String {
        guard let first = phrase.first, first.isLowercase else { return phrase }
        return first.uppercased() + phrase.dropFirst()
    }
}
