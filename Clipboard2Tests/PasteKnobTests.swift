import Testing
import CoreGraphics
import Foundation
@testable import Clipboard2

// MARK: - The paste icon can be dragged around its field; the spot is remembered per app and kind

struct PasteKnobPlacementTests {
    typealias P = PasteKnobPlacement
    let line = CGRect(x: 100, y: 500, width: 300, height: 30)
    let area = CGRect(x: 100, y: 200, width: 400, height: 200)
    let screen = CGRect(x: 0, y: 0, width: 1440, height: 875)

    @Test func defaultIsTheEndOfTheFieldAsBefore() {
        #expect(P.defaultCenter(in: line) == CGPoint(x: 400 - 6 - 11, y: 515))
        #expect(P.defaultCenter(in: area) == CGPoint(x: 500 - 6 - 11, y: 200 + 6 + 11))
        #expect(P.center(in: line, offset: nil, visible: screen) == P.defaultCenter(in: line))
    }

    @Test func fieldKinds() {
        #expect(P.FieldKind(isSecure: true, frame: area) == .password)
        #expect(P.FieldKind(isSecure: false, frame: line) == .line)
        #expect(P.FieldKind(isSecure: false, frame: area) == .area)
    }

    @Test func offsetRoundTripsAndFollowsTheField() {
        // Inside: a point offset from the trailing edge and a height fraction.
        let inside = CGPoint(x: 360, y: 300)
        let offset = P.Offset(center: inside, in: area)
        #expect(offset.dx == -140 && offset.fy == 0.5 && offset.oy == 0)
        #expect(offset.center(in: area) == inside)
        // The field moves and grows: same distance from its end, same height fraction.
        let moved = CGRect(x: 50, y: 100, width: 600, height: 300)
        #expect(offset.center(in: moved) == CGPoint(x: 650 - 140, y: 250))
        // Above the field: the points beyond its top edge are kept, whatever its height.
        let above = P.Offset(center: CGPoint(x: 420, y: 418), in: area)
        #expect(above.fy == 1 && above.oy == 18)
        #expect(above.center(in: moved) == CGPoint(x: 570, y: 418))
        // Below.
        let below = P.Offset(center: CGPoint(x: 420, y: 190), in: area)
        #expect(below.fy == 0 && below.oy == -10)
    }

    @Test func clampsNearTheFieldAndOnScreen() {
        // Far from the field: pulled back within reach.
        let far = P.clamp(CGPoint(x: 1000, y: 900), field: line, visible: nil)
        #expect(far == CGPoint(x: 400 + P.reach, y: 530 + P.reach))
        // Past the screen's edge: fully inside the visible frame with its margin.
        let edgeField = CGRect(x: 1300, y: 840, width: 140, height: 30)
        let clamped = P.clamp(CGPoint(x: 1450, y: 880), field: edgeField, visible: screen)
        #expect(clamped == CGPoint(x: 1440 - 4 - 11, y: 875 - 4 - 11))
        // A remembered spot that no longer fits is clamped too.
        let offset = P.Offset(dx: 500, fy: 0.5, oy: 0)
        #expect(P.center(in: line, offset: offset, visible: screen).x == 400 + P.reach)
    }

    @Test func snapsToANearbyEdgeOnly() {
        // Just past the trailing edge: hugs it from outside.
        #expect(P.snap(CGPoint(x: 505, y: 300), field: area).x == 514)
        // Just inside the leading edge: hugs it from inside.
        #expect(P.snap(CGPoint(x: 110, y: 300), field: area).x == 117)
        #expect(P.snap(CGPoint(x: 410, y: 600), field: line).x == 414)
        // Near a single line's centre line: back on it.
        #expect(P.snap(CGPoint(x: 250, y: 518), field: line).y == 515)
        // Nothing near: untouched.
        let free = CGPoint(x: 300, y: 300)
        #expect(P.snap(free, field: area) == free)
        // A drop just outside the screen is snapped, then kept on screen.
        let drop = P.dropCenter(CGPoint(x: 2000, y: 515), field: line, visible: screen)
        #expect(drop.x == 400 + P.reach && drop.y == 515)
    }

    @Test func storeIsPerAppAndKindAndResets() {
        var store = P.Store()
        #expect(store.isEmpty)
        let a = P.Offset(dx: -40, fy: 1, oy: 12)
        let b = P.Offset(dx: 8, fy: 0.5, oy: 0)
        store.set(a, bundleID: "com.tinyspeck.slackmacgap", kind: .area)
        store.set(b, bundleID: "com.tinyspeck.slackmacgap", kind: .line)
        #expect(store.offset(bundleID: "com.tinyspeck.slackmacgap", kind: .area) == a)
        #expect(store.offset(bundleID: "com.tinyspeck.slackmacgap", kind: .line) == b)
        #expect(store.offset(bundleID: "com.tinyspeck.slackmacgap", kind: .password) == nil)
        #expect(store.offset(bundleID: "com.apple.Safari", kind: .area) == nil)
        store.set(nil, bundleID: "com.tinyspeck.slackmacgap", kind: .line)
        #expect(store.offset(bundleID: "com.tinyspeck.slackmacgap", kind: .line) == nil)
        store.reset()
        #expect(store.isEmpty)
    }

    @Test func deformationIsNeutralAtRestAndBounded() {
        let rest = PasteKnobDeformation(velocity: .zero, lift: 0)
        #expect(rest == .identity)
        let fast = PasteKnobDeformation(velocity: CGVector(dx: 10_000, dy: 0), lift: 1)
        #expect(fast.stretch == PasteKnobDeformation.maxStretch)
        #expect(fast.tilt == -PasteKnobDeformation.maxTilt)
        #expect(fast.scale == 1 + PasteKnobDeformation.grabScale)
        // The centre stays put whatever the deformation.
        let c = CGPoint(x: 11, y: 11)
        let t = fast.transform(center: c)
        let x = c.x * t.m11 + c.y * t.m21 + t.m41, y = c.x * t.m12 + c.y * t.m22 + t.m42
        #expect(abs(x - c.x) < 0.0001 && abs(y - c.y) < 0.0001)
    }
}

@MainActor
struct PasteKnobPreferencesTests {
    @Test func positionsPersistAndReset() throws {
        let defaults = try #require(UserDefaults(suiteName: "Clipboard2Prefs-\(UUID().uuidString)"))
        let prefs = Preferences(defaults: defaults)
        #expect(prefs.pasteIconPositions.isEmpty)
        let offset = PasteKnobPlacement.Offset(dx: -60, fy: 1, oy: 14)
        prefs.setPasteIconOffset(offset, bundleID: "com.example.chat", kind: .area)
        let reloaded = Preferences(defaults: defaults)
        #expect(reloaded.pasteIconPositions.offset(bundleID: "com.example.chat", kind: .area) == offset)
        reloaded.resetPasteIconPositions()
        #expect(Preferences(defaults: defaults).pasteIconPositions.isEmpty)
    }
}
