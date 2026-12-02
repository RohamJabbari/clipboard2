import Foundation
import Testing
@testable import Clipboard2iOS

// Auth asks for Face ID (or the passcode) each time it's opened, and never again inside.

@MainActor
struct AuthLockTests {
    final class Prompt {
        var answer = true
        var count = 0
        /// Runs while the prompt is up (the user leaves the tab, say).
        var meanwhile: (() -> Void)?
    }

    let prompt = Prompt()
    let lock: AuthLock

    init() {
        let prompt = prompt
        lock = AuthLock { _ in
            prompt.count += 1
            prompt.meanwhile?()
            return prompt.answer
        }
    }

    @Test func aShareLinkAsksEvenWhenUnlocked() async {
        await lock.show()
        #expect(await lock.confirm(reason: "Share"))
        #expect(prompt.count == 2)
        prompt.answer = false
        #expect(!(await lock.confirm(reason: "Share")))
        #expect(lock.isUnlocked, "a cancelled share leaves Auth unlocked")
    }

    @Test func startsLocked() {
        #expect(lock.state == .locked)
        #expect(!lock.isUnlocked)
    }

    @Test func openingAuthAsksOnceAndUnlocks() async {
        await lock.show()
        #expect(lock.isUnlocked)
        #expect(prompt.count == 1)
        // Inside, nothing asks again: unlocking an open Auth doesn't prompt.
        await lock.unlock()
        await lock.unlock()
        #expect(prompt.count == 1)
        #expect(lock.isUnlocked)
    }

    @Test func cancellingStaysLockedUntilUnlockIsTapped() async {
        prompt.answer = false
        await lock.show()
        #expect(lock.state == .locked)
        // The prompt going away makes the app active again: that alone doesn't ask again.
        await lock.becameActive()
        #expect(prompt.count == 1)
        prompt.answer = true
        await lock.unlock()
        #expect(lock.isUnlocked)
        #expect(prompt.count == 2)
    }

    @Test func leavingTheTabLocksAndComingBackAsksAgain() async {
        await lock.show()
        lock.hide()
        #expect(lock.state == .locked)
        await lock.show()
        #expect(lock.isUnlocked)
        #expect(prompt.count == 2)
    }

    @Test func theBackgroundLocksAndReturningToAuthAsksAgain() async {
        await lock.show()
        lock.enteredBackground()
        #expect(lock.state == .locked)
        await lock.becameActive()
        #expect(lock.isUnlocked)
        #expect(prompt.count == 2)
        // Active again without having been in the background: no prompt.
        await lock.becameActive()
        #expect(prompt.count == 2)
    }

    @Test func returningOnAnotherTabDoesNotAsk() async {
        await lock.show()
        lock.hide()
        lock.enteredBackground()
        await lock.becameActive()
        #expect(lock.state == .locked)
        #expect(prompt.count == 1)
    }

    @Test func anAnswerAfterLeavingIsIgnored() async {
        prompt.meanwhile = { [lock] in lock.hide() }
        await lock.show()
        #expect(lock.state == .locked)
    }
}
