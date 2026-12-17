import SwiftUI

@main
struct SuperTranslateApp: App {
    @StateObject private var model = AppModel()
    @StateObject private var updater = AppUpdater()

    var body: some Scene {
        Window("SuperTranslate", id: MainWindow.id) {
            MainView(model: model)
        }
        .defaultSize(width: 760, height: 520)
        .commands {
            CommandGroup(after: .appInfo) { UpdateButton(updater: updater) }
            CommandMenu("Sous-titres") { SubtitleCommands(model: model) }
        }

        Settings {
            SettingsView(model: model)
        }

        MenuBarExtra {
            StatusMenu(model: model, updater: updater)
        } label: {
            Image(systemName: model.isRunning ? "captions.bubble.fill" : "captions.bubble")
        }
        .menuBarExtraStyle(.menu)
    }
}

enum MainWindow {
    static let id = "main"
}
