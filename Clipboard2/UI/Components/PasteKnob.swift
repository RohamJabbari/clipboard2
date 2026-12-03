import AppKit
import QuartzCore
import SwiftUI

/// The paste icon's window: a round knob that can be hovered, clicked, double-clicked and dragged
/// around its field. Dragging runs on a display link with spring physics (a slight lag behind the
/// pointer, a stretch and tilt with the motion, a lift on grab, an overshoot on release) that
/// stops as soon as the knob settles, so it costs nothing while idle. With Reduce Motion it follows
/// the pointer exactly and eases into place without wobbling.
final class PasteKnob: NSObject {
    var onHover: (Bool) -> Void = { _ in }
    var onClick: () -> Void = {}
    var onDoubleClick: () -> Void = {}
    var onDragBegan: () -> Void = {}
    /// Given where the knob was let go (its centre), returns where it settles.
    var onDrop: (CGPoint) -> CGPoint = { $0 }
    /// The motion ended and the knob is at rest.
    var onSettled: () -> Void = {}

    let panel: FloatingPanel
    private let view: PasteKnobView

    /// The knob's centre, its velocity (points per second) and where it's heading.
    private var position = CGPoint.zero
    private var velocity = CGVector.zero
    private var target = CGPoint.zero
    /// 0 resting, 1 held: scale and shadow.
    private var lift: CGFloat = 0
    private var liftVelocity: CGFloat = 0
    private var liftTarget: CGFloat = 0
    private var grabOffset = CGVector.zero
    private var displayLink: CADisplayLink?
    private var lastTimestamp: CFTimeInterval = 0
    private(set) var isDragging = false
    /// Dragging or settling: the window is enlarged so the motion isn't clipped.
    var isMoving: Bool { displayLink != nil }

    // Feel. Follow: a slight lag behind the pointer. Settle: a soft overshoot on release.
    static let followSpring = PanelSpring(response: 0.14, dampingRatio: 0.74)
    static let settleSpring = PanelSpring(response: 0.42, dampingRatio: 0.52)
    static let liftSpring = PanelSpring(response: 0.24, dampingRatio: 0.62)
    /// Reduce Motion: a quick ease, no overshoot.
    static let easeSpring = PanelSpring(response: 0.16, dampingRatio: 1)
    /// Room around the knob while it moves, for the scale, stretch and shadow.
    private static let motionMargin: CGFloat = 14
    private static let size = PasteKnobPlacement.size

    override init() {
        panel = FloatingPanel(size: CGSize(width: Self.size, height: Self.size))
        view = PasteKnobView(size: Self.size)
        super.init()
        panel.contentView = view
        view.owner = self
    }

    /// The knob's rect on screen (not the enlarged window while it moves).
    var frame: CGRect {
        CGRect(x: position.x - Self.size / 2, y: position.y - Self.size / 2, width: Self.size, height: Self.size)
    }

    /// Puts the knob at `center`: at once, or springing there (a reset). Ignored mid-drag.
    func place(at center: CGPoint, animated: Bool = false) {
        guard !isDragging else { return }
        target = center
        if animated && panel.isVisible {
            startMoving()
        } else if !isMoving {
            position = center
            velocity = .zero
            applyFrame()
        }
    }

    func hide() {
        isDragging = false
        liftTarget = 0
        stopMoving()
        panel.orderOut(nil)
    }

    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    // MARK: Pointer (from the view)

    fileprivate func dragBegan(at mouse: CGPoint) {
        isDragging = true
        grabOffset = CGVector(dx: position.x - mouse.x, dy: position.y - mouse.y)
        target = position
        liftTarget = 1
        startMoving()
        onDragBegan()
    }

    fileprivate func dragEnded() {
        guard isDragging else { return }
        isDragging = false
        target = onDrop(pointerTarget())
        liftTarget = 0
    }

    private func pointerTarget() -> CGPoint {
        let mouse = NSEvent.mouseLocation
        return CGPoint(x: mouse.x + grabOffset.dx, y: mouse.y + grabOffset.dy)
    }

    // MARK: Motion

    private func startMoving() {
        guard displayLink == nil else { return }
        panel.hasShadow = false   // the knob's own shadow lifts with it instead
        view.setShadow(lift: lift, visible: true)
        applyFrame()
        let link = view.displayLink(target: self, selector: #selector(step(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        displayLink = link
        lastTimestamp = 0
    }

    private func stopMoving() {
        displayLink?.invalidate()
        displayLink = nil
        position = target
        velocity = .zero
        lift = liftTarget
        liftVelocity = 0
        view.setDeformation(.identity)
        view.setShadow(lift: 0, visible: false)
        panel.hasShadow = true
        applyFrame()
    }

    @objc private func step(_ link: CADisplayLink) {
        let now = link.targetTimestamp
        let dt = lastTimestamp == 0 ? link.duration : min(max(now - lastTimestamp, 0), 1.0 / 30)
        lastTimestamp = now
        let reduce = reduceMotion
        if isDragging { target = pointerTarget() }

        if isDragging && reduce {
            position = target
            velocity = .zero
        } else {
            let spring = reduce ? Self.easeSpring : isDragging ? Self.followSpring : Self.settleSpring
            integrate(spring, dt: dt)
        }
        integrateLift(reduce ? Self.easeSpring : Self.liftSpring, dt: dt)

        let settled = !isDragging
            && hypot(target.x - position.x, target.y - position.y) < 0.3
            && hypot(velocity.dx, velocity.dy) < 8
            && abs(liftTarget - lift) < 0.01 && abs(liftVelocity) < 0.1
        if settled {
            stopMoving()
            onSettled()
            return
        }
        applyFrame()
        view.setDeformation(reduce ? .identity : deformation())
        view.setShadow(lift: lift, visible: true)
    }

    /// Semi-implicit Euler in small fixed steps: stable at any frame rate.
    private func integrate(_ spring: PanelSpring, dt: Double) {
        let k = spring.stiffness, c = spring.damping
        var remaining = dt
        while remaining > 0 {
            let h = min(remaining, 1.0 / 240)
            remaining -= h
            velocity.dx += (k * (target.x - position.x) - c * velocity.dx) * h
            velocity.dy += (k * (target.y - position.y) - c * velocity.dy) * h
            position.x += velocity.dx * h
            position.y += velocity.dy * h
        }
    }

    private func integrateLift(_ spring: PanelSpring, dt: Double) {
        let k = spring.stiffness, c = spring.damping
        var remaining = dt
        while remaining > 0 {
            let h = min(remaining, 1.0 / 240)
            remaining -= h
            liftVelocity += (k * (liftTarget - lift) - c * liftVelocity) * h
            lift += liftVelocity * h
        }
    }

    private func deformation() -> PasteKnobDeformation {
        PasteKnobDeformation(velocity: velocity, lift: lift)
    }

    /// The window around the knob's centre: just the knob at rest, with room while it moves.
    private func applyFrame() {
        let side = Self.size + (isMoving ? 2 * Self.motionMargin : 0)
        let frame = CGRect(x: position.x - side / 2, y: position.y - side / 2, width: side, height: side)
        if panel.frame.size != frame.size {
            panel.setFrame(frame, display: true)
        } else {
            panel.setFrameOrigin(frame.origin)
        }
    }
}

/// Stretch along the motion, squash across it, a tilt with horizontal speed and the lift's scale.
nonisolated struct PasteKnobDeformation: Equatable {
    var stretch: CGFloat = 0
    var direction: CGFloat = 0
    var tilt: CGFloat = 0
    var scale: CGFloat = 1

    static let identity = PasteKnobDeformation()
    /// Growth when held.
    static let grabScale: CGFloat = 0.16
    /// Most stretch along the motion (and half as much squash across it), and most tilt (radians).
    static let maxStretch: CGFloat = 0.22
    static let maxTilt: CGFloat = 0.2
    /// Speed (points per second) at which stretch and tilt reach their most.
    static let fullDeformSpeed: CGFloat = 2400

    init() {}

    init(velocity: CGVector, lift: CGFloat) {
        let speed = hypot(velocity.dx, velocity.dy)
        stretch = min(speed / Self.fullDeformSpeed, 1) * Self.maxStretch
        direction = speed > 1 ? atan2(velocity.dy, velocity.dx) : 0
        tilt = max(-1, min(1, -velocity.dx / Self.fullDeformSpeed)) * Self.maxTilt
        scale = 1 + Self.grabScale * lift
    }

    /// About the knob's centre `c`, in its layer's coordinates.
    func transform(center c: CGPoint) -> CATransform3D {
        var t = CATransform3DMakeTranslation(-c.x, -c.y, 0)
        t = CATransform3DConcat(t, CATransform3DMakeRotation(-direction, 0, 0, 1))
        t = CATransform3DConcat(t, CATransform3DMakeScale(1 + stretch, 1 - stretch / 2, 1))
        t = CATransform3DConcat(t, CATransform3DMakeRotation(direction + tilt, 0, 0, 1))
        t = CATransform3DConcat(t, CATransform3DMakeScale(scale, scale, 1))
        return CATransform3DConcat(t, CATransform3DMakeTranslation(c.x, c.y, 0))
    }
}

/// The knob's view: the round icon in the middle, taking the pointer only over the circle.
private final class PasteKnobView: NSView {
    weak var owner: PasteKnob?
    private let knob: NSView
    private var mouseDownAt: CGPoint?
    private static let dragThreshold: CGFloat = 3

    init(size: CGFloat) {
        let host = NSHostingView(rootView: PasteKnobGlyph())
        host.frame = CGRect(x: 0, y: 0, width: size, height: size)
        knob = NSView(frame: host.frame)
        super.init(frame: host.frame)
        knob.wantsLayer = true
        knob.addSubview(host)
        knob.autoresizingMask = [.minXMargin, .maxXMargin, .minYMargin, .maxYMargin]
        addSubview(knob)
        if let layer = knob.layer {
            layer.shadowColor = NSColor.black.cgColor
            layer.shadowPath = CGPath(ellipseIn: knob.bounds.insetBy(dx: 1, dy: 1), transform: nil)
            layer.shadowOpacity = 0
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("Paste a recent copy")
        toolTip = "Paste a recent copy. Drag to move it; double-click to put it back."
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func accessibilityPerformPress() -> Bool {
        owner?.onClick()
        return true
    }

    func setDeformation(_ deformation: PasteKnobDeformation) {
        guard let layer = knob.layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = deformation == .identity
            ? CATransform3DIdentity
            : deformation.transform(center: CGPoint(x: knob.bounds.midX, y: knob.bounds.midY))
        CATransaction.commit()
    }

    /// A shadow that grows and drops as the knob lifts (the window's shadow is off meanwhile).
    func setShadow(lift: CGFloat, visible: Bool) {
        guard let layer = knob.layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let lift = max(0, lift)
        layer.shadowOpacity = visible ? Float(0.22 + 0.16 * lift) : 0
        layer.shadowRadius = 1.5 + 5 * lift
        layer.shadowOffset = CGSize(width: 0, height: -(0.5 + 4 * lift))
        CATransaction.commit()
    }

    // MARK: Pointer

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        let circle = knob.frame
        let dx = local.x - circle.midX, dy = local.y - circle.midY
        return dx * dx + dy * dy <= (circle.width / 2) * (circle.width / 2) ? self : nil
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: knob.frame, options: [.mouseEnteredAndExited, .activeAlways],
                                       owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) { owner?.onHover(true) }
    override func mouseExited(with event: NSEvent) { owner?.onHover(false) }

    override func mouseDown(with event: NSEvent) {
        mouseDownAt = NSEvent.mouseLocation
    }

    override func mouseDragged(with event: NSEvent) {
        guard let owner, !owner.isDragging, let start = mouseDownAt else { return }
        let mouse = NSEvent.mouseLocation
        guard hypot(mouse.x - start.x, mouse.y - start.y) >= Self.dragThreshold else { return }
        owner.dragBegan(at: start)
    }

    override func mouseUp(with event: NSEvent) {
        defer { mouseDownAt = nil }
        guard let owner else { return }
        if owner.isDragging {
            owner.dragEnded()
        } else if event.clickCount == 2 {
            owner.onDoubleClick()
        } else if event.clickCount == 1 {
            owner.onClick()
        }
    }
}

/// The small round icon itself.
private struct PasteKnobGlyph: View {
    var body: some View {
        Image(systemName: "list.clipboard")
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(.primary)
            .frame(width: 20, height: 20)
            .background(.regularMaterial, in: Circle())
            .overlay(Circle().strokeBorder(Color.primary.opacity(0.18), lineWidth: 0.5))
            .frame(width: PasteKnobPlacement.size, height: PasteKnobPlacement.size)
            .accessibilityHidden(true)
    }
}
