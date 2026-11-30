import Foundation

extension DeviceIdentity {
    /// This Mac: the name it signs in with (the one in Sharing settings), so copies and the device
    /// list name it alike. Read once; a rename shows from the next launch.
    nonisolated static let current = DeviceIdentity(
        id: id(in: .standard),
        name: name(system: Host.current().localizedName ?? "", model: "Mac", username: nil))
}
