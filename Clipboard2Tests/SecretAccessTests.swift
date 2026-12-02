import Foundation
import Testing
@testable import Clipboard2

// Touch ID for secrets: once on the way into Auth, nothing inside it, again after leaving; a
// shortcut paste at most every 10 minutes.

struct SecretAccessRulesTests {
    let start = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func nothingIsAllowedAtFirst() {
        let access = SecretAccess()
        #expect(!access.allows(.app, now: start))
        #expect(!access.allows(.shortcut, now: start))
    }

    @Test func anOpenAuthAllowsEverythingUntilLeft() {
        var access = SecretAccess()
        access.openedAuth()
        #expect(access.allows(.app, now: start))
        #expect(access.allows(.shortcut, now: start.addingTimeInterval(3600)))
        access.leftAuth()
        #expect(!access.allows(.app, now: start))
        #expect(!access.allows(.shortcut, now: start))
    }

    @Test func aShortcutWindowLastsTenMinutes() {
        var access = SecretAccess()
        access.granted(.shortcut, now: start)
        #expect(access.allows(.shortcut, now: start.addingTimeInterval(9 * 60 + 59)))
        #expect(!access.allows(.shortcut, now: start.addingTimeInterval(10 * 60)))
        // It doesn't open Auth or other uses.
        #expect(!access.allows(.app, now: start))
        #expect(!access.authOpen)
    }

    @Test func grantingTheAppDoesNotStartAShortcutWindow() {
        var access = SecretAccess()
        access.granted(.app, now: start)
        #expect(!access.allows(.shortcut, now: start))
    }

    @Test func lockingForgetsBoth() {
        var access = SecretAccess()
        access.openedAuth()
        access.granted(.shortcut, now: start)
        access.lock()
        #expect(!access.authOpen)
        #expect(!access.allows(.shortcut, now: start))
    }
}

@MainActor
struct SecretStoreAccessTests {
    final class Prompt {
        var answer = true
        var count = 0
    }

    let prompt = Prompt()
    let secrets: SecretStore
    var now: Date

    init() throws {
        let defaults = try #require(UserDefaults(suiteName: "Clipboard2Access-\(UUID())"))
        let prefs = Preferences(defaults: defaults)
        prefs.secretGraceMinutes = 0
        secrets = SecretStore(prefs: prefs)
        now = Date(timeIntervalSince1970: 1_800_000_000)
        let prompt = prompt
        secrets.evaluator = { _ in
            prompt.count += 1
            return prompt.answer
        }
    }

    func at(_ date: Date) { secrets.clock = { date } }

    @Test func openingAuthAsksOnceThenNothingInside() async {
        #expect(await secrets.openAuth())
        #expect(await secrets.openAuth())
        #expect(await secrets.allow(.app, reason: "show"))
        #expect(await secrets.allow(.app, reason: "copy"))
        #expect(await secrets.allow(.shortcut, reason: "paste"))
        #expect(prompt.count == 1)
    }

    @Test func insideAuthShowingAndEditingAskNothingMore() async {
        #expect(await secrets.openAuth())
        // Show Secret / QR on an authenticator, Edit: all inside the open Auth.
        #expect(await secrets.authenticate(reason: "show the secret"))
        #expect(await secrets.authenticate(reason: "edit"))
        #expect(prompt.count == 1)
        secrets.leaveAuth()
        #expect(await secrets.authenticate(reason: "edit"))
        #expect(prompt.count == 2)
    }

    @Test func aShareLinkAlwaysAsksEvenInsideAuth() async {
        #expect(await secrets.openAuth())
        #expect(await secrets.confirmShare(reason: "share"))
        #expect(await secrets.confirmShare(reason: "share"))
        #expect(prompt.count == 3)
        prompt.answer = false
        #expect(!(await secrets.confirmShare(reason: "share")))
        #expect(secrets.access.authOpen, "a cancelled share leaves Auth open")
    }

    @Test func leavingAuthAsksAgainOnTheWayBack() async {
        #expect(await secrets.openAuth())
        secrets.leaveAuth()
        #expect(!secrets.access.authOpen)
        #expect(await secrets.openAuth())
        #expect(prompt.count == 2)
    }

    @Test func cancellingKeepsAuthLocked() async {
        prompt.answer = false
        #expect(!(await secrets.openAuth()))
        #expect(!secrets.access.authOpen)
    }

    @Test func shortcutsAskEveryTenMinutes() async {
        at(now)
        #expect(await secrets.allow(.shortcut, reason: "paste"))
        at(now.addingTimeInterval(5 * 60))
        #expect(await secrets.allow(.shortcut, reason: "paste"))
        #expect(prompt.count == 1)
        at(now.addingTimeInterval(10 * 60 + 1))
        #expect(await secrets.allow(.shortcut, reason: "paste"))
        #expect(prompt.count == 2)
        // The new window starts at that prompt.
        at(now.addingTimeInterval(19 * 60))
        #expect(await secrets.allow(.shortcut, reason: "paste"))
        #expect(prompt.count == 2)
    }

    @Test func aCancelledShortcutPromptStartsNoWindow() async {
        at(now)
        prompt.answer = false
        #expect(!(await secrets.allow(.shortcut, reason: "paste")))
        prompt.answer = true
        #expect(await secrets.allow(.shortcut, reason: "paste"))
        #expect(prompt.count == 2)
    }

    @Test func lockNowEndsAuthAndTheShortcutWindow() async {
        at(now)
        #expect(await secrets.openAuth())
        #expect(await secrets.allow(.shortcut, reason: "paste"))
        secrets.lock()
        #expect(!secrets.access.authOpen)
        #expect(await secrets.allow(.shortcut, reason: "paste"))
        #expect(prompt.count == 2)
    }
}
