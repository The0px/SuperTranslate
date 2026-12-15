import AppKit
import SwiftUI

/// Fenêtre flottante des sous-titres : au-dessus de toutes les apps, y compris en plein écran,
/// sans jamais prendre le focus.
@MainActor
final class OverlayController {
    private unowned let model: AppModel
    private var panel: NSPanel?
    private static let autosaveName = "SuperTranslateOverlay"

    init(model: AppModel) { self.model = model }

    func show() {
        let panel = panel ?? makePanel()
        self.panel = panel
        panel.orderFrontRegardless()
    }

    func hide() { panel?.orderOut(nil) }

    func resetPosition() {
        show()
        panel?.setFrame(defaultFrame(), display: true, animate: true)
    }

    /// Applique la taille des réglages en gardant le bas et le centre du cadre à leur place :
    /// les sous-titres, ancrés en bas, ne sautent pas pendant le réglage.
    func applySize() {
        guard let panel else { return }
        let old = panel.frame
        let size = NSSize(width: model.overlayWidth, height: model.overlayHeight)
        guard old.size != size else { return }
        panel.setFrame(
            NSRect(x: old.midX - size.width / 2, y: old.minY, width: size.width, height: size.height),
            display: true)
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: defaultFrame(),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        let hosting = NSHostingView(rootView: SubtitleOverlay(model: model))
        // Sinon la vue impose sa taille naturelle à la fenêtre et annule celle des réglages.
        hosting.sizingOptions = []
        hosting.autoresizingMask = [.width, .height]
        let container = OverlayContainerView(frame: NSRect(origin: .zero, size: panel.frame.size))
        container.model = model
        container.onFrameChange = { [weak self] frame in
            self?.model.resizeOverlay(width: frame.width, height: frame.height)
            self?.savePosition()
        }
        hosting.frame = container.bounds
        container.addSubview(hosting)
        panel.contentView = container
        // La position est mémorisée par AppKit, la taille par les réglages : on recentre sur le cadre retrouvé.
        panel.setFrameAutosaveName(Self.autosaveName)
        let saved = panel.frame
        panel.setFrame(
            NSRect(x: saved.midX - model.overlayWidth / 2, y: saved.minY,
                   width: model.overlayWidth, height: model.overlayHeight),
            display: false)
        return panel
    }

    func savePosition() { panel?.saveFrame(usingName: Self.autosaveName) }

    private func defaultFrame() -> NSRect {
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let width = min(model.overlayWidth, screen.width)
        return NSRect(x: screen.midX - width / 2, y: screen.minY + 48, width: width, height: model.overlayHeight)
    }
}
