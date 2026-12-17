import FluidAudio
import Foundation

enum LanguageName {
    /// Nom d'une langue dans celle de l'interface, fourni par le système : rien à traduire à la main.
    static func of(_ code: String) -> String {
        let locale = Locale(identifier: Bundle.main.preferredLocalizations.first ?? "fr")
        let name = locale.localizedString(forLanguageCode: code) ?? code
        return name.prefix(1).uppercased() + name.dropFirst()
    }
}

/// Langue parlée dans l'audio. `auto` laisse Cohere Transcribe la détecter.
public enum SourceLanguage: String, CaseIterable, Identifiable, Sendable {
    case auto, en, fr, de, es, it, pt, nl, pl, el, ar, ja, zh, vi, ko

    public var id: String { rawValue }

    public var label: String {
        self == .auto ? String(localized: "Détection automatique") : LanguageName.of(rawValue)
    }

    /// Région par défaut de chaque langue, pour les moteurs Apple.
    var localeIdentifier: String {
        switch self {
        case .auto, .en: "en-US"
        case .fr: "fr-FR"
        case .de: "de-DE"
        case .es: "es-ES"
        case .it: "it-IT"
        case .pt: "pt-BR"
        case .nl: "nl-NL"
        case .pl: "pl-PL"
        case .el: "el-GR"
        case .ar: "ar-SA"
        case .ja: "ja-JP"
        case .zh: "zh-CN"
        case .vi: "vi-VN"
        case .ko: "ko-KR"
        }
    }

    var cohere: CohereAsrConfig.Language? {
        self == .auto ? nil : CohereAsrConfig.Language(rawValue: rawValue)
    }

    /// Nom anglais, utilisé dans le prompt du traducteur.
    var englishName: String? {
        switch self {
        case .auto: return nil
        case .en: return "English"
        case .fr: return "French"
        case .de: return "German"
        case .es: return "Spanish"
        case .it: return "Italian"
        case .pt: return "Portuguese"
        case .nl: return "Dutch"
        case .pl: return "Polish"
        case .el: return "Greek"
        case .ar: return "Arabic"
        case .ja: return "Japanese"
        case .zh: return "Chinese"
        case .vi: return "Vietnamese"
        case .ko: return "Korean"
        }
    }
}

/// Langue des sous-titres.
public enum TargetLanguage: String, CaseIterable, Identifiable, Sendable {
    case fr, en, es, de, it, pt, pl, ru, ar, zh, ja, ko, vi, th, id, hi

    public var id: String { rawValue }

    public var label: String { LanguageName.of(rawValue) }

    var englishName: String {
        switch self {
        case .fr: return "French"
        case .en: return "English"
        case .es: return "Spanish"
        case .de: return "German"
        case .it: return "Italian"
        case .pt: return "Portuguese"
        case .pl: return "Polish"
        case .ru: return "Russian"
        case .ar: return "Arabic"
        case .zh: return "Simplified Chinese"
        case .ja: return "Japanese"
        case .ko: return "Korean"
        case .vi: return "Vietnamese"
        case .th: return "Thai"
        case .id: return "Indonesian"
        case .hi: return "Hindi"
        }
    }
}

/// Ce que montrent les sous-titres.
public enum SubtitleMode: String, CaseIterable, Identifiable, Sendable {
    /// Le texte entendu, tel que transcrit : le plus rapide, aucun modèle de langage.
    case transcript
    /// Le texte entendu, relu par LFM3 pour corriger les mots mal compris.
    case corrected
    /// La traduction, qui corrige aussi les mots mal compris.
    case translation

    public var id: String { rawValue }
    public var usesTranslator: Bool { self != .transcript }
}
