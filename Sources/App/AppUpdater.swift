import Combine
import Sparkle

/// Mises à jour par Sparkle : vérification automatique une fois par jour, et à la demande depuis le menu.
/// Chaque mise à jour est signée ; l'app refuse celles dont la signature ne correspond pas à sa clé.
@MainActor
final class AppUpdater: ObservableObject {
    private let controller = SPUStandardUpdaterController(
        startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
    /// Faux pendant qu'une vérification est déjà en cours.
    @Published private(set) var canCheck = false

    init() {
        controller.updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheck)
    }

    func check() {
        controller.checkForUpdates(nil)
    }
}
