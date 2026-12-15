import SwiftUI

@main
struct SuperTranslateApp: App {
    @StateObject private var model = AppModel()
    @StateObject private var updater = AppUpdater()

    var body: some Scene {
        MenuBarExtra {
            MenuPanel(model: model, updater: updater)
        } label: {
            Image(systemName: model.isRunning ? "captions.bubble.fill" : "captions.bubble")
        }
        .menuBarExtraStyle(.window)

        Window("Réglages de SuperTranslate", id: SettingsWindow.id) {
            SettingsView(model: model)
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)
        // Sans cela SwiftUI ouvre la fenêtre à chaque lancement ; `--settings` l'ouvre d'emblée.
        .defaultLaunchBehavior(CommandLine.arguments.contains("--settings") ? .presented : .suppressed)
    }
}

enum SettingsWindow {
    static let id = "settings"
}
