import Foundation
import FoundationModels
import NaturalLanguage
import Translation

/// Traduction et correction par les modèles intégrés à macOS : le framework Traduction pour traduire,
/// le modèle d'Apple Intelligence pour corriger.
actor AppleLanguage {
    private var sessions: [String: TranslationSession] = [:]

    func translate(_ text: String, from source: SourceLanguage, to target: TargetLanguage) async throws -> String {
        let from = source == .auto ? Self.detect(text) : source.rawValue
        // Même langue des deux côtés : Apple refuse la paire, et il n'y a rien à traduire.
        guard from != target.rawValue else { return text }
        let key = "\(from)→\(target.rawValue)"
        let session: TranslationSession
        if let known = sessions[key] {
            session = known
        } else {
            session = TranslationSession(
                installedSource: Locale.Language(identifier: from), target: Locale.Language(identifier: target.rawValue))
            sessions[key] = session
        }
        do {
            return try await session.translate(text).targetText
        } catch {
            sessions[key] = nil
            let status = await LanguageAvailability().status(
                from: Locale.Language(identifier: from), to: Locale.Language(identifier: target.rawValue))
            if status != .installed { throw AppleEngineError.missingTranslation(key) }
            throw error
        }
    }

    func correct(_ text: String, in language: SourceLanguage) async throws -> String {
        guard case .available = SystemLanguageModel.default.availability else { throw AppleEngineError.modelUnavailable }
        // Une session neuve par phrase : sinon l'historique grossit et ralentit chaque correction.
        let session = LanguageModelSession(instructions: """
            You fix speech recognition errors in a transcript. Reply with the corrected sentence only, in the \
            same language. Never translate. Keep foreign words, slang, jargon and brand names as they are. \
            If nothing is wrong, repeat the sentence unchanged.
            """)
        let fixed = try await session.respond(to: text).content.trimmingCharacters(in: .whitespacesAndNewlines)
        // Une réponse beaucoup plus longue ou plus courte n'est pas une correction : on garde l'original.
        let ratio = Double(fixed.count) / Double(max(1, text.count))
        return (0.75...1.25).contains(ratio) ? fixed : text
    }

    func reset() { sessions = [:] }

    private static func detect(_ text: String) -> String {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        return recognizer.dominantLanguage.map { String($0.rawValue.prefix(2)) } ?? "en"
    }
}
