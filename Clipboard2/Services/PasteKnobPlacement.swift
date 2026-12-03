import CoreGraphics
import Foundation

/// Where the paste icon sits around a text field: the pure parts (its default spot, where the user
/// dragged it per app and field kind, and keeping it near the field and on screen). All rects and
/// points are in AppKit screen coordinates (origin bottom-left); positions are the knob's centre.
nonisolated enum PasteKnobPlacement {
    static let size: CGFloat = 22
    static var radius: CGFloat { size / 2 }
    /// Fields shorter than this are single lines: the knob sits centred at their end.
    static let singleLineHeight: CGFloat = 44
    /// How far outside the field the knob may be dragged.
    static let reach: CGFloat = 80
    /// Released this close to one of the snap lines along a field edge, it settles on the line.
    static let snapDistance: CGFloat = 10
    /// Kept this far inside the screen's visible frame.
    static let screenMargin: CGFloat = 4

    /// The kind of field a position is remembered for: password, multi-line area or single line.
    enum FieldKind: String, Sendable {
        case password, area, line

        init(isSecure: Bool, frame: CGRect) {
            self = isSecure ? .password : frame.height < PasteKnobPlacement.singleLineHeight ? .line : .area
        }
    }

    /// Today's spot: single lines at the end, centred; larger areas in the bottom-right corner.
    static func defaultCenter(in field: CGRect) -> CGPoint {
        let x = field.maxX - insideGap
        let y = field.height < singleLineHeight ? field.midY : field.minY + insideGap
        return CGPoint(x: x, y: y)
    }

    /// A dragged position, relative to the field so it follows it when it moves or resizes.
    /// `dx`: points from the trailing edge. `fy`: height fraction (0 bottom, 1 top), and `oy`
    /// points beyond the bottom or top edge when the knob sits above or below the field.
    struct Offset: Codable, Equatable, Sendable {
        var dx: Double
        var fy: Double
        var oy: Double

        init(dx: Double, fy: Double, oy: Double) {
            self.dx = dx
            self.fy = fy
            self.oy = oy
        }

        init(center: CGPoint, in field: CGRect) {
            dx = center.x - field.maxX
            let height = max(field.height, 1)
            fy = min(max((center.y - field.minY) / height, 0), 1)
            oy = center.y - (field.minY + fy * height)
        }

        func center(in field: CGRect) -> CGPoint {
            CGPoint(x: field.maxX + dx, y: field.minY + fy * field.height + oy)
        }
    }

    /// Keeps the knob within `reach` of the field and wholly inside the visible screen area.
    static func clamp(_ center: CGPoint, field: CGRect, visible: CGRect?) -> CGPoint {
        let around = field.insetBy(dx: -reach, dy: -reach)
        var x = min(max(center.x, around.minX), around.maxX)
        var y = min(max(center.y, around.minY), around.maxY)
        if let visible {
            let inner = visible.insetBy(dx: screenMargin + radius, dy: screenMargin + radius)
            if inner.width >= 0 { x = min(max(x, inner.minX), inner.maxX) }
            if inner.height >= 0 { y = min(max(y, inner.minY), inner.maxY) }
        }
        return CGPoint(x: x, y: y)
    }

    /// Lines the knob snaps to: hugging each field edge just outside it, or just inside it.
    private static func snapLines(_ minEdge: CGFloat, _ maxEdge: CGFloat) -> [CGFloat] {
        [minEdge - outsideGap, minEdge + insideGap, maxEdge - insideGap, maxEdge + outsideGap]
    }
    private static var outsideGap: CGFloat { radius + 3 }
    private static var insideGap: CGFloat { radius + 6 }

    /// Released close to a field edge, it settles against it (each axis on its own).
    static func snap(_ center: CGPoint, field: CGRect) -> CGPoint {
        func nearest(_ value: CGFloat, _ lines: [CGFloat]) -> CGFloat {
            guard let line = lines.min(by: { abs($0 - value) < abs($1 - value) }),
                  abs(line - value) <= snapDistance else { return value }
            return line
        }
        // A single line has no room inside above or below: its centre line instead.
        let lines = field.height < singleLineHeight
            ? [field.minY - outsideGap, field.midY, field.maxY + outsideGap]
            : snapLines(field.minY, field.maxY)
        return CGPoint(x: nearest(center.x, snapLines(field.minX, field.maxX)), y: nearest(center.y, lines))
    }

    /// Where the knob goes for a field: the remembered offset or the default, clamped.
    static func center(in field: CGRect, offset: Offset?, visible: CGRect?) -> CGPoint {
        clamp(offset?.center(in: field) ?? defaultCenter(in: field), field: field, visible: visible)
    }

    /// Where a released knob settles: snapped near an edge, then clamped.
    static func dropCenter(_ center: CGPoint, field: CGRect, visible: CGRect?) -> CGPoint {
        clamp(snap(center, field: field), field: field, visible: visible)
    }

    /// Dragged positions per app (bundle ID) and field kind.
    struct Store: Codable, Equatable, Sendable {
        private(set) var offsets: [String: Offset] = [:]

        static func key(bundleID: String, kind: FieldKind) -> String { "\(bundleID)|\(kind.rawValue)" }

        var isEmpty: Bool { offsets.isEmpty }

        func offset(bundleID: String, kind: FieldKind) -> Offset? {
            offsets[Self.key(bundleID: bundleID, kind: kind)]
        }

        mutating func set(_ offset: Offset?, bundleID: String, kind: FieldKind) {
            offsets[Self.key(bundleID: bundleID, kind: kind)] = offset
        }

        mutating func reset() { offsets = [:] }
    }
}
