import AppKit

/// Reçoit toute la souris de la superposition : on la déplace en la glissant, on la redimensionne
/// par ses bords et ses coins, comme une fenêtre ordinaire. SwiftUI, placé dessous, ne fait que dessiner.
final class OverlayContainerView: NSView {
    weak var model: AppModel?
    var onFrameChange: ((NSRect) -> Void)?

    private struct Edges: OptionSet {
        let rawValue: Int
        static let left = Edges(rawValue: 1)
        static let right = Edges(rawValue: 2)
        static let top = Edges(rawValue: 4)
        static let bottom = Edges(rawValue: 8)
    }

    private var drag: (edges: Edges, mouse: NSPoint, frame: NSRect)?
    private var isInside = false
    private var snapped = false
    private var atLimit = false
    private var lastStep = NSSize.zero

    /// Épaisseur de la bande de redimensionnement : large, pour ne pas avoir à viser.
    private let grip: CGFloat = 16
    private let snapDistance: CGFloat = 12
    /// Un cran de vibration tous les 25 px, comme une molette crantée.
    private let hapticStep: CGFloat = 25

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        frame.contains(point) ? self : nil
    }

    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(
            NSTrackingArea(
                rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                owner: self))
    }

    override func mouseEntered(with event: NSEvent) {
        isInside = true
        setHovered(true)
    }

    override func mouseExited(with event: NSEvent) {
        isInside = false
        // Pendant un glissement rapide le pointeur sort du cadre : on garde le cadre affiché.
        if drag == nil {
            setHovered(false)
            NSCursor.arrow.set()
        }
    }

    override func mouseMoved(with event: NSEvent) {
        cursor(for: edges(at: convert(event.locationInWindow, from: nil))).set()
    }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        let edges = edges(at: convert(event.locationInWindow, from: nil))
        drag = (edges, Self.screenPoint(event), window.frame)
        lastStep = NSSize(
            width: (window.frame.width / hapticStep).rounded(.down),
            height: (window.frame.height / hapticStep).rounded(.down))
        snapped = false
        atLimit = false
        if edges.isEmpty { NSCursor.closedHand.set() }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let drag, let window else { return }
        let mouse = Self.screenPoint(event)
        let dx = mouse.x - drag.mouse.x
        let dy = mouse.y - drag.mouse.y
        let frame = drag.edges.isEmpty ? moved(drag.frame, dx, dy) : resized(drag.frame, drag.edges, dx, dy)
        window.setFrame(frame, display: true)
        onFrameChange?(frame)
    }

    override func mouseUp(with event: NSEvent) {
        drag = nil
        if !isInside { setHovered(false) }
        cursor(for: edges(at: convert(event.locationInWindow, from: nil))).set()
    }

    /// Position de l'événement à l'écran, axe vertical vers le haut. Prise sur l'événement lui-même et non
    /// sur la fenêtre, qui bouge pendant le glissement : la lire en coordonnées fenêtre ferait trembler le cadre.
    private static func screenPoint(_ event: NSEvent) -> NSPoint {
        guard let location = event.cgEvent?.location else { return NSEvent.mouseLocation }
        return NSPoint(x: location.x, y: -location.y)
    }

    // MARK: - Géométrie

    private func moved(_ start: NSRect, _ dx: CGFloat, _ dy: CGFloat) -> NSRect {
        var frame = start.offsetBy(dx: dx, dy: dy)
        // Aimantation au centre de l'écran, signalée par une vibration.
        if let screen = (window?.screen ?? NSScreen.main)?.frame, abs(frame.midX - screen.midX) < snapDistance {
            frame.origin.x = screen.midX - frame.width / 2
            if !snapped { haptic(strong: true) }
            snapped = true
        } else {
            snapped = false
        }
        return frame
    }

    private func resized(_ start: NSRect, _ edges: Edges, _ dx: CGFloat, _ dy: CGFloat) -> NSRect {
        var minX = start.minX, maxX = start.maxX, minY = start.minY, maxY = start.maxY
        let widths = AppModel.widthRange, heights = AppModel.heightRange
        var limited = false

        func clamp(_ value: CGFloat, _ range: ClosedRange<Double>) -> CGFloat {
            let clamped = min(max(value, range.lowerBound), range.upperBound)
            if clamped != value { limited = true }
            return clamped
        }
        // Le bord opposé à celui qu'on tire ne bouge pas.
        if edges.contains(.left) { minX = maxX - clamp(maxX - (start.minX + dx), widths) }
        if edges.contains(.right) { maxX = minX + clamp(start.maxX + dx - minX, widths) }
        if edges.contains(.bottom) { minY = maxY - clamp(maxY - (start.minY + dy), heights) }
        if edges.contains(.top) { maxY = minY + clamp(start.maxY + dy - minY, heights) }

        let frame = NSRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        let step = NSSize(
            width: (frame.width / hapticStep).rounded(.down), height: (frame.height / hapticStep).rounded(.down))
        if limited {
            if !atLimit { haptic(strong: true) }
        } else if step != lastStep {
            haptic(strong: false)
        }
        atLimit = limited
        lastStep = step
        return frame
    }

    private func edges(at point: NSPoint) -> Edges {
        var edges: Edges = []
        if point.x < grip { edges.insert(.left) }
        if point.x > bounds.width - grip { edges.insert(.right) }
        if point.y < grip { edges.insert(.bottom) }
        if point.y > bounds.height - grip { edges.insert(.top) }
        return edges
    }

    private func cursor(for edges: Edges) -> NSCursor {
        switch edges {
        case []: return .openHand
        case .left: return .frameResize(position: .left, directions: .all)
        case .right: return .frameResize(position: .right, directions: .all)
        case .top: return .frameResize(position: .top, directions: .all)
        case .bottom: return .frameResize(position: .bottom, directions: .all)
        case [.left, .top]: return .frameResize(position: .topLeft, directions: .all)
        case [.right, .top]: return .frameResize(position: .topRight, directions: .all)
        case [.left, .bottom]: return .frameResize(position: .bottomLeft, directions: .all)
        default: return .frameResize(position: .bottomRight, directions: .all)
        }
    }

    /// `levelChange` est le motif le plus marqué de l'API publique, qui n'a pas de réglage d'intensité.
    /// Pour une butée ou une aimantation, deux coups rapprochés se sentent nettement plus qu'un seul.
    private func haptic(strong: Bool) {
        let performer = NSHapticFeedbackManager.defaultPerformer
        performer.perform(.levelChange, performanceTime: .now)
        guard strong else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.07) {
            performer.perform(.levelChange, performanceTime: .now)
        }
    }

    private func setHovered(_ hovered: Bool) {
        MainActor.assumeIsolated { model?.isOverlayHovered = hovered }
    }
}
