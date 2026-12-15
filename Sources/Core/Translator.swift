import Foundation
import HuggingFace
import MLX
import MLXHuggingFace
import MLXLLM
import MLXLMCommon
import Tokenizers

public struct TranslationPair: Sendable {
    public let source: String
    public let translation: String
}

/// LFM3-1.7B en MLX 4 bits (≈ 1 Go), sur le GPU.
/// Les moteurs de traduction et de correction au choix.
public enum TranslatorModel: String, CaseIterable, Identifiable, Sendable {
    case lfm3, apple, mistral

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .lfm3: "LFM3-1.7B (local)"
        case .apple: "Apple (intégré à macOS)"
        case .mistral: "Mistral (API)"
        }
    }

    /// Vrai si le texte quitte le Mac.
    public var isRemote: Bool { self == .mistral }

    /// Dossier du modèle local ; `nil` pour Apple (modèles du système) et Mistral (en ligne).
    public var directory: URL? {
        self == .lfm3
            ? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".cache/huggingface/hub/models--LiquidAI--LFM3-1.7B-MLX-4bit", isDirectory: true)
            : nil
    }
}

public actor Translator {
    private let modelID: String
    private var backend = TranslatorModel.lfm3
    /// Identifiant du modèle Mistral appelé par l'API.
    private var mistralModel = "mistral-small-latest"
    private var remoteReady = false
    private let apple = AppleLanguage()
    private var container: ModelContainer?
    private var promptCache: PromptCache?
    private var lastUse = Date()

    /// Secondes écoulées depuis la dernière traduction ou le chargement.
    public var idleTime: TimeInterval { -lastUse.timeIntervalSinceNow }

    /// Calcul gardé du début du prompt. Les tableaux MLX ne sont lus que par une génération à la fois.
    private final class PromptCache: @unchecked Sendable {
        let key: String
        let tokens: [Int]
        let cache: [KVCache]

        init(key: String, tokens: [Int], cache: [KVCache]) {
            self.key = key
            self.tokens = tokens
            self.cache = cache
        }
    }

    public init(modelID: String = "LiquidAI/LFM3-1.7B-MLX-4bit") {
        self.modelID = modelID
    }

    /// Changer de moteur libère le modèle local : il se rechargera au prochain besoin.
    public func setModel(_ model: TranslatorModel, mistralModel: String? = nil) {
        if let mistralModel, !mistralModel.isEmpty { self.mistralModel = mistralModel }
        guard model != backend else { return }
        unload()
        backend = model
    }

    public func load(progress: (@Sendable (Double) -> Void)? = nil) async throws {
        if backend != .lfm3 {
            if backend == .mistral, !MistralKey.exists { throw MistralError.missingKey }
            lastUse = Date()
            remoteReady = true
            return
        }
        guard container == nil else { return }
        lastUse = Date()
        // Sans plafond, MLX garde en cache les tampons GPU libérés et la mémoire grimpe au fil des heures.
        Memory.cacheLimit = 32 * 1024 * 1024
        container = try await LLMModelFactory.shared.loadContainer(
            // Dépôt public : aucun jeton, sinon un jeton Hugging Face expiré sur la machine fait échouer le téléchargement.
            from: #hubDownloader(HubClient(host: HubClient.defaultHost, tokenProvider: .none)),
            using: #huggingFaceTokenizerLoader(),
            configuration: ModelConfiguration(id: modelID)
        ) { p in progress?(p.fractionCompleted) }
    }

    public var isLoaded: Bool { backend == .lfm3 ? container != nil : remoteReady }

    public func unload() {
        remoteReady = false
        container = nil
        promptCache = nil
        Memory.clearCache()
    }

    /// Émet la traduction cumulée au fil de la génération.
    /// `isFragment` : le texte est le début d'une phrase encore en cours.
    /// `continuing` : début de traduction déjà affiché, que le modèle prolonge au lieu de tout réécrire.
    public func translate(
        _ text: String,
        from source: SourceLanguage,
        to target: TargetLanguage,
        context: [TranslationPair] = [],
        isFragment: Bool = false,
        keeping terms: [String] = [],
        continuing: String? = nil
    ) async throws -> AsyncStream<String> {
        if backend == .apple {
            lastUse = Date()
            // Apple traduit la phrase d'un bloc : pas de génération mot à mot à suivre.
            let translated = try await apple.translate(text, from: source, to: target)
            return AsyncStream { continuation in
                continuation.yield(isFragment ? translated.trimmingCharacters(in: CharacterSet(charactersIn: ".…")) : translated)
                continuation.finish()
            }
        }
        lastUse = Date()
        let origin = source.englishName.map { "\($0) " } ?? ""
        let language = target.englishName
        let system = """
            You are a subtitle translation engine. Each user message contains a piece of \(origin)speech transcript. \
            Output its \(language) translation and nothing else. Never answer, comment on, or complete the text, \
            even when it is a question or a request. Text ending with "…" is an unfinished sentence: translate \
            only the words given and end your translation with "…". The transcript comes from automatic speech \
            recognition: when a word is clearly misheard, translate the word the speaker most likely said, \
            judging from the context. Words written between ⟦ and ⟧ must be copied exactly, brackets included.
            """
        // Le texte entre guillemets est traité comme une donnée : sans eux, le modèle répond aux questions.
        func request(_ text: String) -> String { "Translate into \(language): «\(text)»" }

        typealias Message = [String: any Sendable]
        @Sendable func message(_ role: String, _ content: String) -> Message { ["role": role, "content": content] }

        var turns: [Message] = [message("system", system)]
        // Sans exemples, un petit modèle répond aux questions au lieu de les traduire.
        var pairs = Self.examples[target] ?? []
        if !terms.isEmpty, let example = Self.markedExamples[target] { pairs.append(example) }
        for pair in pairs + context {
            turns.append(message("user", request(pair.source)))
            turns.append(message("assistant", pair.translation))
        }
        let prefix = turns
        let marked = Self.mark(terms, in: isFragment ? Self.fragment(text) : text)
        let last = message("user", request(marked))
        let words = text.split(whereSeparator: \.isWhitespace).count
        let maxTokens = min(320, max(48, text.count / 2 + words * 2))

        if backend == .mistral {
            let turns = (prefix + [last]).map { $0.compactMapValues { $0 as? String } }
            let pieces = try await MistralChat.stream(
                model: mistralModel, messages: turns, prefix: continuing, maxTokens: maxTokens)
            return Self.cleaned(pieces, continuing: continuing, source: text, isFragment: isFragment, rejoins: true)
        }

        // Libéré après une période sans parole : il revient en moins d'une seconde depuis le disque.
        if container == nil { try await load() }
        guard let container else { throw TranslatorError.notLoaded }
        // Le gabarit de LFM3 active le raisonnement par défaut : inutile ici et coûteux en latence.
        let extra: [String: any Sendable] = ["enable_thinking": false]
        let parameters = GenerateParameters(
            maxTokens: maxTokens,
            temperature: 0,
            repetitionPenalty: 1.05)

        // Consigne, exemples et phrases précédentes ne changent pas d'un brouillon à l'autre : leur calcul
        // est gardé, et chaque demande ne paie que ses propres jetons.
        let key = prefix.map { "\($0["role"] ?? "")\u{1}\($0["content"] ?? "")" }.joined(separator: "\u{2}")
        let cached = promptCache?.key == key ? promptCache : nil
        let (generation, entry) = try await container.perform { context -> (AsyncStream<Generation>, PromptCache?) in
            let tokenizer = context.tokenizer
            func tokens(_ final: Message) throws -> [Int] {
                try tokenizer.applyChatTemplate(messages: prefix + [final], tools: nil, additionalContext: extra)
            }
            var entry = cached
            if entry == nil {
                // Ce que deux demandes différentes ont en commun est exactement la partie réutilisable.
                let (a, b) = (try tokens(message("user", "A")), try tokens(message("user", "Z")))
                var shared = 0
                while shared < min(a.count, b.count), a[shared] == b[shared] { shared += 1 }
                if shared > 8 {
                    let cache = try context.model.newCache(parameters: parameters)
                    _ = context.model(MLXArray(a[..<shared].map(Int32.init)).expandedDimensions(axis: 0), cache: cache)
                    eval(cache.flatMap { $0.state })
                    entry = PromptCache(key: key, tokens: Array(a[..<shared]), cache: cache)
                }
            }
            var prompt = try tokens(last)
            // Début de réponse imposé : le modèle n'écrit que la suite.
            if let continuing { prompt += tokenizer.encode(text: continuing, addSpecialTokens: false) }
            if let entry, prompt.count > entry.tokens.count, prompt.starts(with: entry.tokens) {
                let rest = Array(prompt[entry.tokens.count...])
                let stream = try MLXLMCommon.generate(
                    input: LMInput(tokens: MLXArray(rest)), cache: entry.cache.map { $0.copy() },
                    parameters: parameters, context: context)
                return (stream, entry)
            }
            return (try MLXLMCommon.generate(
                input: LMInput(tokens: MLXArray(prompt)), parameters: parameters, context: context), nil)
        }
        if let entry { promptCache = entry }

        let chunks = AsyncThrowingStream<String, Error> { continuation in
            let task = Task {
                for await event in generation {
                    if case .chunk(let chunk) = event { continuation.yield(chunk) }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return Self.cleaned(chunks, continuing: continuing, source: text, isFragment: isFragment)
    }

    /// Nettoie le texte au fil de la génération et s'arrête dès que la traduction est complète : après
    /// elle, un modèle se met parfois à la commenter jusqu'à la limite de jetons, ce qui fige les sous-titres.
    private static func cleaned(
        _ pieces: AsyncThrowingStream<String, Error>, continuing: String?, source: String, isFragment: Bool,
        rejoins: Bool = false
    ) -> AsyncStream<String> {
        AsyncStream { continuation in
            let task = Task {
                var raw = continuing ?? ""
                var answer = ""
                do {
                    for try await piece in pieces {
                        if rejoins, let continuing, !continuing.isEmpty {
                            answer += piece
                            raw = Self.joined(continuing, answer)
                        } else {
                            raw += piece
                        }
                        let output = clean(raw)
                        if let end = endOfTranslation(output, raw: raw, source: source, isFragment: isFragment) {
                            continuation.yield(String(output[..<end]).trimmingCharacters(in: CharacterSet(charactersIn: " \u{00A0}\u{202F}«»")))
                            break
                        }
                        continuation.yield(output)
                    }
                } catch {}
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }


    /// Recolle un début imposé et la suite renvoyée par l'API. Selon le modèle, la réponse continue le
    /// début (souvent sans l'espace qui la sépare du dernier mot) ou l'ignore et reprend toute la phrase.
    static func joined(_ start: String, _ answer: String) -> String {
        let fresh = answer.drop { $0 == " " }
        // Tant que la réponse répète le début, on garde le début : rien ne clignote à l'écran.
        if start.hasPrefix(fresh) { return start }
        // Même premier mot que le début : le modèle a recommencé la phrase, sa réponse la remplace.
        if let opening = start.split(separator: " ").first, fresh.hasPrefix(opening + " ") { return String(fresh) }
        guard let first = answer.first, let last = start.last else { return start + answer }
        let needsSpace = !first.isWhitespace && !last.isWhitespace && !".,;)…".contains(first) && !"'’(".contains(last)
        return start + (needsSpace ? " " : "") + answer
    }

    /// Position où couper quand le modèle a dépassé la traduction, `nil` tant qu'il traduit encore.
    static func endOfTranslation(_ output: String, raw: String, source: String, isFragment: Bool) -> String.Index? {
        var cuts: [String.Index] = []
        // Un brouillon se termine par ses points de suspension : rien de valable ne les suit.
        if isFragment {
            for dots in ["…", "..."] {
                if let r = output.range(of: dots), r.lowerBound > output.startIndex, r.upperBound < output.endIndex {
                    cuts.append(r.upperBound)
                }
            }
        }
        // Marques d'un commentaire : note entre parenthèses, tiret d'incise, guillemet refermé.
        for (mark, inSource) in [(" (", "("), (" — ", "—"), (" – ", "–"), ("\"", "\""), ("» ", "»")]
        where !source.contains(inSource) {
            if let r = output.range(of: mark) { cuts.append(r.lowerBound) }
        }
        if !source.contains("»"), raw.contains("»"), cuts.isEmpty { cuts.append(output.endIndex) }
        // Une traduction deux fois plus longue que l'original n'en est plus une.
        let limit = source.count * 2 + 24
        if output.count > limit { cuts.append(output.index(output.startIndex, offsetBy: limit)) }
        return cuts.min()
    }

    /// Montre au modèle qu'un mot entre crochets se recopie, crochets compris.
    private static let markedExamples: [TargetLanguage: TranslationPair] = [
        .fr: .init(source: "The ⟦update⟧ fixes the ⟦lobby⟧ again, so join the ⟦stream⟧.",
                   translation: "L'⟦update⟧ corrige encore le ⟦lobby⟧, alors rejoignez le ⟦stream⟧."),
        .en: .init(source: "Le ⟦patch⟧ corrige encore le ⟦lobby⟧.", translation: "The ⟦patch⟧ fixes the ⟦lobby⟧ again."),
        .es: .init(source: "The ⟦update⟧ fixes the ⟦lobby⟧ again.", translation: "El ⟦update⟧ vuelve a arreglar el ⟦lobby⟧."),
        .de: .init(source: "The ⟦update⟧ fixes the ⟦lobby⟧ again.", translation: "Das ⟦update⟧ repariert die ⟦lobby⟧ erneut."),
    ]

    /// Entoure de ⟦ ⟧ les mots à ne pas traduire : le modèle recopie ce qui est entre crochets,
    /// alors qu'une simple consigne « ne traduis pas X » est oubliée une fois sur deux.
    static func mark(_ terms: [String], in text: String) -> String {
        var result = text
        // Les plus longs d'abord, pour que « battle pass » passe avant « pass ».
        for term in terms.sorted(by: { $0.count > $1.count }) where !term.isEmpty {
            let pattern = "(?<![\\p{L}⟦])" + NSRegularExpression.escapedPattern(for: term) + "(?![\\p{L}⟧])"
            result = result.replacingOccurrences(
                of: pattern, with: "⟦$0⟧", options: [.regularExpression, .caseInsensitive])
        }
        return result
    }

    /// Corrige les mots visiblement mal entendus par la transcription, sans rien reformuler.
    public func correct(_ text: String, in language: SourceLanguage = .auto, context: [String] = []) async throws -> String {
        lastUse = Date()
        if backend == .apple { return try await apple.correct(text, in: language) }
        let spoken = language.englishName.map { " in \($0)" } ?? ""
        let system = """
            You fix speech recognition errors. The user sends one sentence\(spoken) transcribed automatically from \
            audio. Replace only the words that were clearly misheard (a wrong word that sounds like the right one) \
            and copy everything else exactly, word for word. Never translate anything: keep the sentence in its \
            language, and keep foreign words, slang, gaming or tech jargon and brand names exactly as they are, \
            they are intentional. Output the sentence only.
            """
        let before = context.isEmpty ? "" : "Previous sentences: \(context.joined(separator: " "))\n"
        let question = "\(before)«\(text)»"
        var raw = ""
        if backend == .mistral {
            var turns: [MistralChat.Message] = [["role": "system", "content": system]]
            for (wrong, right) in Self.corrections {
                turns.append(["role": "user", "content": "«\(wrong)»"])
                turns.append(["role": "assistant", "content": right])
            }
            turns.append(["role": "user", "content": question])
            raw = try await MistralChat.complete(model: mistralModel, messages: turns, maxTokens: text.count / 2 + 32)
        } else {
            // Libéré après une période sans parole : il revient en moins d'une seconde depuis le disque.
            if container == nil { try await load() }
            guard let container else { throw TranslatorError.notLoaded }
            var messages: [Chat.Message] = [.system(system)]
            for (wrong, right) in Self.corrections {
                messages.append(.user("«\(wrong)»"))
                messages.append(.assistant(right))
            }
            messages.append(.user(question))
            let input = UserInput(chat: messages, additionalContext: ["enable_thinking": false])
            let prepared = try await container.prepare(input: input)
            let parameters = GenerateParameters(maxTokens: text.count / 2 + 32, temperature: 0)
            for await event in try await container.generate(input: prepared, parameters: parameters) {
                if case .chunk(let chunk) = event { raw += chunk }
            }
        }
        var fixed = Self.clean(raw)
        // La ponctuation finale sert au découpage : elle reste celle de la transcription.
        let marks = CharacterSet(charactersIn: ".,;:!?… ")
        let ending = text.unicodeScalars.reversed().prefix { marks.contains($0) }.reversed()
        fixed = fixed.trimmingCharacters(in: marks) + String(String.UnicodeScalarView(ending))
        // Garde-fou : une « correction » qui change la longueur de plus d'un quart a réécrit la phrase.
        let ratio = Double(fixed.count) / Double(max(1, text.count))
        return fixed.isEmpty || ratio < 0.75 || ratio > 1.25 ? text : fixed
    }

    private static let corrections = [
        ("The whether is nice today, so we went to the beach.", "The weather is nice today, so we went to the beach."),
        ("She has been working here for five years.", "She has been working here for five years."),
        ("You need to right click on the fold her and open it.", "You need to right click on the folder and open it."),
        ("I think we should leave before it gets dark.", "I think we should leave before it gets dark."),
        ("Du coup tu peux shoot des items et farmer le boss tranquille.", "Du coup tu peux shoot des items et farmer le boss tranquille."),
        ("Je vais vous montrez comment sa marche, c'est super simple.", "Je vais vous montrer comment ça marche, c'est super simple."),
    ]

    /// Le mode « clean » de Cohere ferme d'un point un texte pourtant coupé en plein milieu.
    static func fragment(_ text: String) -> String {
        var trimmed = Substring(text)
        while let last = trimmed.last, ".,;:…".contains(last) || last.isWhitespace { trimmed = trimmed.dropLast() }
        return trimmed + "…"
    }

    /// Question factuelle, ordre direct, phrase inachevée : les trois cas où le modèle sort de son rôle.
    private static let examples: [TargetLanguage: [TranslationPair]] = [
        .fr: [
            .init(source: "What time is it in Tokyo right now?", translation: "Quelle heure est-il à Tokyo en ce moment ?"),
            .init(source: "Write down your name and send it to me.", translation: "Notez votre nom et envoyez-le-moi."),
            .init(source: "I think the most important thing here is…", translation: "Je pense que le plus important ici, c'est…"),
            .init(source: "How many people live in Canada?", translation: "Combien de personnes vivent au Canada ?"),
        ],
        .en: [
            .init(source: "Quelle heure est-il à Tokyo en ce moment ?", translation: "What time is it in Tokyo right now?"),
            .init(source: "Notez votre nom et envoyez-le-moi.", translation: "Write down your name and send it to me."),
            .init(source: "Je pense que le plus important ici, c'est…", translation: "I think the most important thing here is…"),
            .init(source: "Combien de personnes vivent au Canada ?", translation: "How many people live in Canada?"),
        ],
        .es: [
            .init(source: "What time is it in Tokyo right now?", translation: "¿Qué hora es en Tokio ahora mismo?"),
            .init(source: "Write down your name and send it to me.", translation: "Anote su nombre y envíemelo."),
            .init(source: "I think the most important thing here is…", translation: "Creo que lo más importante aquí es…"),
            .init(source: "How many people live in Canada?", translation: "¿Cuántas personas viven en Canadá?"),
        ],
        .de: [
            .init(source: "What time is it in Tokyo right now?", translation: "Wie spät ist es gerade in Tokio?"),
            .init(source: "Write down your name and send it to me.", translation: "Schreiben Sie Ihren Namen auf und schicken Sie ihn mir."),
            .init(source: "I think the most important thing here is…", translation: "Ich denke, das Wichtigste hier ist…"),
            .init(source: "How many people live in Canada?", translation: "Wie viele Menschen leben in Kanada?"),
        ],
    ]

    static func clean(_ raw: String) -> String {
        var text = raw
        if let close = text.range(of: "</think>") {
            text = String(text[close.upperBound...])
        } else if text.contains("<think>") {
            return ""
        }
        // Une seule ligne : tout ce qui suit un saut de ligne est du bavardage.
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "\n", maxSplits: 1).first ?? ""
        return line.replacingOccurrences(of: "⟦", with: "").replacingOccurrences(of: "⟧", with: "")
            // Espaces insécables compris : le français en met à l'intérieur des guillemets.
            .trimmingCharacters(in: CharacterSet(charactersIn: " \u{00A0}\u{202F}«»"))
    }
}

public enum TranslatorError: Error, LocalizedError {
    case notLoaded

    public var errorDescription: String? { "Le modèle de traduction n'est pas chargé." }
}
