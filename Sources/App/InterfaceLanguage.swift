import SwiftUI

/// Langue des menus et des fenêtres. macOS la lit au lancement de l'app : un changement demande de relancer.
enum InterfaceLanguage: String, CaseIterable, Identifiable {
    case system, fr, en

    private static let key = "AppleLanguages"

    var id: String { rawValue }

    /// Chaque langue s'écrit dans la sienne, pour la retrouver même dans une interface qu'on ne lit pas.
    var label: String {
        switch self {
        case .system: String(localized: "Celle du Mac")
        case .fr: "Français"
        case .en: "English"
        }
    }

    /// Le choix propre à l'app ; `UserDefaults` seul rendrait aussi le réglage général du Mac.
    static var chosen: InterfaceLanguage {
        get {
            let own = Bundle.main.bundleIdentifier.flatMap(UserDefaults.standard.persistentDomain(forName:))
            guard let code = (own?[key] as? [String])?.first else { return .system }
            return allCases.first { $0 != .system && code.hasPrefix($0.rawValue) } ?? .system
        }
        set {
            if newValue == .system {
                UserDefaults.standard.removeObject(forKey: key)
            } else {
                UserDefaults.standard.set([newValue.rawValue], forKey: key)
            }
        }
    }

    @MainActor static func relaunch() {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { _, error in
            // Sans nouvelle instance, fermer celle-ci laisserait l'utilisateur sans app.
            if error == nil { Task { @MainActor in NSApp.terminate(nil) } }
        }
    }
}

struct InterfaceLanguageSection: View {
    @State private var chosen = InterfaceLanguage.chosen
    /// Langue en service depuis le lancement.
    private static let launched = InterfaceLanguage.chosen

    var body: some View {
        Section("Interface") {
            Picker("Langue de l'interface", selection: $chosen) {
                ForEach(InterfaceLanguage.allCases) { Text($0.label).tag($0) }
            }
            .onChange(of: chosen) { InterfaceLanguage.chosen = chosen }
            if chosen != Self.launched {
                LabeledContent("Le changement s'applique au prochain lancement.") {
                    Button("Relancer maintenant", action: InterfaceLanguage.relaunch)
                }
            }
        }
    }
}
