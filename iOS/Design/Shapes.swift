import SwiftUI

// The three shapes of Clipboard2's look. The Mac app draws them too (project.yml), so nothing here
// needs the rest of this folder.

/// The board on Austrian hiking paths: it points to the next step.
nonisolated struct SignShape: Shape {
    func path(in rect: CGRect) -> Path {
        let tip = min(rect.height * 0.36, 26)
        return Path { path in
            path.addLines([
                CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX - tip, y: rect.minY), CGPoint(x: rect.maxX, y: rect.midY),
                CGPoint(x: rect.maxX - tip, y: rect.maxY), CGPoint(x: rect.minX, y: rect.maxY),
            ])
            path.closeSubpath()
        }
    }
}

/// The wire from edge to edge, with the clip in the middle.
nonisolated struct WireShape: Shape {
    /// How much of the wire is drawn, from the left.
    var share: CGFloat = 1

    var animatableData: CGFloat {
        get { share }
        set { share = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let unit = rect.height / 40
        let length = min(rect.width * 0.36, 130 * unit)
        let left = rect.midX - length / 2, right = rect.midX + length / 2
        func y(_ value: CGFloat) -> CGFloat { rect.minY + value * unit }
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: y(38)))
        path.addLine(to: CGPoint(x: right, y: y(38)))
        path.addArc(center: CGPoint(x: right, y: y(20)), radius: 18 * unit, startAngle: .degrees(90), endAngle: .degrees(-90), clockwise: true)
        path.addLine(to: CGPoint(x: left, y: y(2)))
        path.addArc(center: CGPoint(x: left, y: y(15)), radius: 13 * unit, startAngle: .degrees(-90), endAngle: .degrees(90), clockwise: true)
        path.addLine(to: CGPoint(x: rect.maxX, y: y(28)))
        return share >= 1 ? path : path.trimmedPath(from: 0, to: max(0, share))
    }
}

/// The bend of the wire, over the open tab.
nonisolated struct BendShape: Shape {
    func path(in rect: CGRect) -> Path {
        let radius = rect.width / 2
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + radius))
        path.addArc(center: CGPoint(x: rect.midX, y: rect.minY + radius), radius: radius, startAngle: .degrees(180), endAngle: .degrees(0), clockwise: false)
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        return path
    }
}
