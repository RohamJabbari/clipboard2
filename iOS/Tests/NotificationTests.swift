import Foundation
import Testing
@testable import Clipboard2iOS

// Notifications on the iPhone: sources, switches, wording and what shows (PushNotice).

struct NotificationSourceTests {
    @Test func thePhoneOffersDevicesGroupsAndContacts() {
        #expect(NotificationSource.phone == [.devices, .groups, .contacts])
        #expect(NotificationSource.phone.map(\.title) == ["My devices", "Groups", "Contacts"])
        // Codes are found on the Mac: the server never pushes them.
        #expect(NotificationSource.messages.pushName == nil && NotificationSource.email.pushName == nil)
    }

    @Test func categoriesAndThreadsAreTheSourcesOwn() {
        #expect(NotificationSource.devices.category(copyable: true) == "c2.devices")
        #expect(NotificationSource.groups.category(copyable: false) == "c2.groups.open")
        #expect(NotificationSource(category: "c2.contacts.open") == .contacts)
        #expect(NotificationSource(category: "") == nil && NotificationSource(category: "other.devices") == nil)
        #expect(NotificationSource.groups.thread(group: "g1") == "groups:g1")
        #expect(NotificationSource.contacts.thread(group: "g1") == "contacts")
        #expect(NotificationAction.categories.count == NotificationSource.allCases.count * 2)
        let copyable = NotificationAction.categories.first { $0.identifier == "c2.devices" }
        #expect(copyable?.actions.map(\.identifier) == [NotificationAction.copy, NotificationAction.open])
        // On iOS, Copy opens the app (which copies), so the clipboard is written in front.
        #expect(copyable?.actions.first?.options.contains(.foreground) == true)
    }

    @Test func codesAreTimeSensitiveAndBurstsPassive() {
        #expect(NotificationSource.email.urgency() == .timeSensitive)
        #expect(NotificationSource.devices.urgency() == .active && NotificationSource.devices.urgency(count: 3) == .passive)
        #expect(NotificationText.code("482913", from: "paypal.com", channel: .email, detail: nil)
                == NotificationText(title: "Code 482913 from paypal.com", body: "In an email"))
        #expect(NotificationText.copies(3, device: "Roham's Mac").body == "3 copies from Roham's Mac")
        #expect(NotificationText.group("Softmaze", member: "Ali", count: 2) == NotificationText(title: "Ali in Softmaze", body: "2 new items"))
    }
}

struct NotificationPrefsTests {
    let defaults = UserDefaults(suiteName: "NotificationPrefs-\(UUID())")!

    @Test func eachSourceSwitchesOnItsOwnAndTheServerIsTold() {
        var prefs = NotificationPrefs.load(defaults)
        #expect(prefs.anyOn && prefs.pushOff.isEmpty)
        prefs.off = [.groups]
        prefs.save(defaults)
        let loaded = NotificationPrefs.load(defaults)
        #expect(!loaded.notifies(.groups) && loaded.notifies(.devices) && loaded.notifies(.contacts))
        #expect(loaded.pushOff == ["groups"])
        prefs.off = Set(NotificationSource.phone)
        #expect(!prefs.anyOn && prefs.pushOff == ["devices", "groups", "contacts"])
    }

    @Test func theOneSwitchFromBeforeCarriesOver() {
        defaults.set(false, forKey: NotificationPrefs.legacyKey)
        #expect(!NotificationPrefs.load(defaults).anyOn)
        NotificationPrefs.load(defaults).save(defaults)
        #expect(defaults.object(forKey: NotificationPrefs.legacyKey) == nil && !NotificationPrefs.load(defaults).anyOn)
        let fresh = UserDefaults(suiteName: "NotificationPrefs-\(UUID())")!
        fresh.set(true, forKey: NotificationPrefs.legacyKey)
        #expect(NotificationPrefs.load(fresh) == NotificationPrefs())
    }
}

struct PushNoticeTests {
    var seen = NotificationLedger()

    @Test func inFrontOnlyOthersNewItemsShow() {
        let prefs = NotificationPrefs()
        #expect(PushNotice.showsInFront(source: .groups, itemId: "a", prefs: prefs, seen: seen))
        #expect(PushNotice.showsInFront(source: .contacts, itemId: "a", prefs: prefs, seen: seen))
        // Your own copies show in Copies as they arrive; a summary names no item.
        #expect(!PushNotice.showsInFront(source: .devices, itemId: "a", prefs: prefs, seen: seen))
        #expect(!PushNotice.showsInFront(source: .groups, itemId: nil, prefs: prefs, seen: seen))
        #expect(!PushNotice.showsInFront(source: nil, itemId: nil, prefs: prefs, seen: seen))
    }

    @Test func whatALiveSyncBroughtIsNotToldAgain() {
        var seen = seen
        seen.insert(["a"])
        let prefs = NotificationPrefs()
        #expect(!PushNotice.showsInFront(source: .groups, itemId: "a", prefs: prefs, seen: seen))
        #expect(PushNotice.showsInFront(source: .groups, itemId: "b", prefs: prefs, seen: seen))
        // Away from the app it can't be withdrawn, only made quiet.
        #expect(PushNotice.isQuiet(source: .groups, itemId: "a", prefs: prefs, seen: seen))
        #expect(!PushNotice.isQuiet(source: .groups, itemId: "b", prefs: prefs, seen: seen))
        // Kept where the extension reads it.
        let defaults = UserDefaults(suiteName: "Seen-\(UUID())")!
        seen.save(defaults, key: PushNotice.seenKey)
        #expect(NotificationLedger.load(defaults, key: PushNotice.seenKey).contains("a"))
    }

    @Test func aSwitchedOffSourceStaysQuietOnAServerThatStillSendsIt() {
        let prefs = NotificationPrefs(off: [.contacts])
        #expect(PushNotice.isQuiet(source: .contacts, itemId: "x", prefs: prefs, seen: seen))
        #expect(!PushNotice.showsInFront(source: .contacts, itemId: "x", prefs: prefs, seen: seen))
        #expect(!PushNotice.isQuiet(source: .groups, itemId: "x", prefs: prefs, seen: seen))
    }
}
