import UIKit

nonisolated extension DeviceIdentity {
    private static let nameKey = "deviceIdentityName"

    /// This iPhone, as the copies it makes name it. The app keeps the name current
    /// (`rememberPhoneName`); the share extension and widgets read it from the App Group.
    static var thisPhone: DeviceIdentity {
        let defaults = SharedContainer.defaults
        return DeviceIdentity(id: id(in: defaults), name: defaults.string(forKey: nameKey) ?? "iPhone")
    }

    /// Stores "Roham's iPhone" for the signed-in account (iOS itself only says "iPhone").
    @MainActor static func rememberPhoneName(username: String?) {
        let device = UIDevice.current
        SharedContainer.defaults.set(name(system: device.name, model: device.model, username: username), forKey: nameKey)
    }
}
