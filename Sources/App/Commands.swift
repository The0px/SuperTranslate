import SwiftUI

/// Les commandes de l'écoute. Une seule définition, pour le menu « Sous-titres » et celui de la barre des menus.
struct SubtitleCommands: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Button(model.toggleTitle, action: model.toggle)
            .keyboardShortcut("r")
        Divider()
        Picker("Type de sous-titres", selection: $model.mode) {
            ForEach(SubtitleMode.allCases) { Text($0.label).tag($0) }
        }
        .pickerStyle(.inline)
        Picker("Langue parlée", selection: $model.source) {
            ForEach(SourceLanguage.allCases) { Text($0.label).tag($0) }
        }
        Picker("Traduire en", selection: $model.target) {
            ForEach(TargetLanguage.allCases) { Text($0.label).tag($0) }
        }
        .disabled(model.mode != .translation)
        Divider()
        Toggle("Afficher le texte d'origine", isOn: $model.showOriginal)
        Toggle("Isoler la voix", isOn: $model.isolatesVoice)
        Toggle("Ignorer la musique", isOn: $model.skipsMusic)
    }
}

struct UpdateButton: View {
    @ObservedObject var updater: AppUpdater

    var body: some View {
        Button("Rechercher les mises à jour…", action: updater.check)
            .disabled(!updater.canCheck)
    }
}

/// Menu de la barre des menus : un vrai menu du système, pour piloter l'écoute sans ouvrir la fenêtre.
struct StatusMenu: View {
    @ObservedObject var model: AppModel
    @ObservedObject var updater: AppUpdater

    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        SubtitleCommands(model: model)
        Divider()
        Button("Ouvrir SuperTranslate") {
            openWindow(id: MainWindow.id)
            NSApp.activate()
        }
        .keyboardShortcut("o")
        Button("Réglages…") {
            openSettings()
            NSApp.activate()
        }
        .keyboardShortcut(",")
        UpdateButton(updater: updater)
        Divider()
        Button("Quitter SuperTranslate") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}

extension SubtitleMode {
    var label: String {
        switch self {
        case .transcript: String(localized: "Transcription")
        case .corrected: String(localized: "Corrigée")
        case .translation: String(localized: "Traduction")
        }
    }

    var note: String {
        switch self {
        case .transcript: String(localized: "Le texte entendu, tel quel. Le plus rapide, sans modèle de langage.")
        case .corrected: String(localized: "Le texte entendu, relu pour corriger les mots mal compris.")
        case .translation: String(localized: "Traduit dans la langue choisie, en corrigeant les mots mal compris.")
        }
    }
}

extension AppModel {
    var toggleTitle: String {
        switch phase {
        case .idle, .failed: mode == .translation ? String(localized: "Démarrer la traduction") : String(localized: "Démarrer les sous-titres")
        case .preparing: String(localized: "Annuler")
        case .running: String(localized: "Arrêter")
        }
    }

    var statusText: String {
        switch phase {
        case .idle:
            String(localized: "Sous-titres en direct pour le son de n'importe quelle app.")
        case .preparing(let label, let fraction):
            // Au premier lancement, les modèles sont téléchargés une fois pour toutes.
            fraction.map { "\(label) \(Int($0 * 100)) %" } ?? label
        case .running:
            heardAudio
                ? String(localized: "À l'écoute")
                : String(localized: "Aucun son reçu. Lancez une vidéo, ou autorisez SuperTranslate dans Réglages Système › Confidentialité et sécurité › Enregistrement de l'écran et de l'audio système.")
        case .failed(let message):
            message
        }
    }
}
