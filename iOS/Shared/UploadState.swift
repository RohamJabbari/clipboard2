import Foundation

/// Whether an item made or changed here is on the server yet (docs/features/ios.md → Upload
/// state): rows and the preview show it quietly, so nothing looks synced that isn't.
nonisolated enum UploadState: Equatable, Sendable {
    case uploaded
    /// Waiting for the next push (made here, changed, or uploading now).
    case waiting
    /// Refused for good, or failing again and again: with why.
    case failed(String)

    /// Pushes failing in a row before waiting items read as not uploaded.
    static let failingAfter = 3

    var isFailed: Bool {
        if case .failed = self { return true }
        return false
    }

    /// Appended to a row's VoiceOver label: ", waiting to upload", ", not uploaded".
    var spoken: String {
        switch self {
        case .uploaded: ""
        case .waiting: ", waiting to upload"
        case .failed: ", not uploaded"
        }
    }

    var reason: String? {
        if case .failed(let reason) = self { return reason }
        return nil
    }

    /// `refusal`: the server refused this item for good. `failures` and `problem`: pushes failing
    /// in a row now, and the last reason.
    static func of(waiting: Bool, refusal: String? = nil, failures: Int, problem: String?) -> UploadState {
        if let refusal { return .failed(refusal) }
        guard waiting else { return .uploaded }
        if failures >= failingAfter, let problem { return .failed(problem) }
        return .waiting
    }
}

nonisolated extension MobileState {
    /// Changes here not on the server yet: items, folders and deletions.
    var pendingUploads: Int {
        clips.filter(\.needsPush).count + folders.filter { $0.needsPush == true }.count + deletes.count
    }
}

nonisolated extension VaultState {
    var pendingUploads: Int {
        secrets.filter(\.record.needsPush).count + otps.filter { $0.record.needsPush || $0.spaceId == MobileOTP.newSpace }.count
            + origins.filter(\.record.needsPush).count + deletes.count
    }
}
