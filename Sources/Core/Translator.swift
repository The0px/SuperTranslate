import Foundation
import NaturalLanguage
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

/// Les moteurs de traduction et de correction au choix.
public enum TranslatorModel: String, CaseIterable, Identifiable, Sendable {
    case hymt, lfm3, apple, mistral

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .lfm3: "LFM3-1.7B (local)"
        case .hymt: String(localized: "Hy-MT3 1.8B (local, traduction)")
        case .apple: String(localized: "Apple (intégré à macOS)")
        case .mistral: String(localized: "Mistral (API)")
        }
    }

    /// Vrai si le texte quitte le Mac.
    public var isRemote: Bool { self == .mistral }

    /// Vrai pour les modèles MLX chargés sur le GPU de ce Mac.
    public var isLocal: Bool { repository != nil }

    /// Dépôt Hugging Face du modèle local, en MLX 4 bits (≈ 1 Go) ; `nil` pour Apple et Mistral.
    public var repository: String? {
        switch self {
        case .lfm3: "LiquidAI/LFM3-1.7B-MLX-4bit"
        case .hymt: "netprojects/Hy-MT3-1.8B-MLX-4bit"
        case .apple, .mistral: nil
        }
    }

    /// Dossier du modèle local dans le cache Hugging Face.
    public var directory: URL? {
        repository.map {
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
                ".cache/huggingface/hub/models--" + $0.replacingOccurrences(of: "/", with: "--"), isDirectory: true)
        }
    }
}

public actor Translator {
    /// Modèle imposé par l'outil de mesure ; sinon celui du moteur choisi.
    private let forcedID: String?
    private var backend = TranslatorModel.hymt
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

    public init(modelID: String? = nil) {
        forcedID = modelID
    }

    /// Changer de moteur libère le modèle local : il se rechargera au prochain besoin.
    public func setModel(_ model: TranslatorModel, mistralModel: String? = nil) {
        if let mistralModel, !mistralModel.isEmpty { self.mistralModel = mistralModel }
        guard model != backend else { return }
        unload()
        backend = model
    }

    public func load(progress: (@Sendable (Double) -> Void)? = nil) async throws {
        guard let repository = backend.repository else {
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
            configuration: ModelConfiguration(id: forcedID ?? repository)
        ) { p in progress?(p.fractionCompleted) }
    }

    public var isLoaded: Bool { backend.isLocal ? container != nil : remoteReady }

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
        // Hy-MT3 a été entraîné sur ses propres gabarits de consigne, sans consigne système ni exemples.
        let native = backend == .hymt
        // Le texte entre guillemets est traité comme une donnée : sans eux, le modèle répond aux questions.
        func request(_ text: String) -> String { "Translate into \(language): «\(text)»" }

        typealias Message = [String: any Sendable]
        @Sendable func message(_ role: String, _ content: String) -> Message { ["role": role, "content": content] }

        var turns: [Message] = native ? [] : [message("system", system)]
        // Sans exemples, un petit modèle répond aux questions au lieu de les traduire.
        var pairs = Self.examples(for: target)
        // L'exemple de phrase inachevée ne sert qu'aux brouillons : montré devant une phrase finie, il pousse
        // le modèle à la laisser en suspens (« La capitale de l'Australie est… »). Il passe donc juste avant
        // la demande d'un brouillon, après la partie commune dont le calcul est gardé.
        let unfinished = pairs.filter { $0.source.hasSuffix("…") }
        pairs.removeAll { $0.source.hasSuffix("…") }
        if !terms.isEmpty, let example = Self.markedExamples[target] { pairs.append(example) }
        // Réponse encadrée de guillemets, comme la demande : le modèle local n'écrit que l'intérieur, et le
        // guillemet fermant arrête la génération. Il ne peut ni commenter avant, ni continuer après.
        let framed = backend.isLocal && !native
        func exchange(_ pair: TranslationPair) -> [Message] {
            [message("user", native ? Self.nativeRequest(pair.source, into: language) : request(pair.source)),
             message("assistant", framed ? "«\(pair.translation)»" : pair.translation)]
        }
        // Les phrases précédentes restent des échanges passés : glissées dans la consigne comme « contexte »,
        // Hy-MT3 en recopie des morceaux dans la traduction.
        turns += ((native ? [] : pairs) + context).flatMap(exchange)
        let prefix = turns
        let tail = !native && isFragment ? unfinished.flatMap(exchange) : []
        let piece = isFragment ? Self.fragment(text) : text
        // Langue parlée nommée : sans elle, « On a tout repris » est lu comme de l'anglais.
        let spoken = source.englishName ?? Self.spokenLanguage(of: text)
        let last = message(
            "user",
            native
                ? Self.nativeRequest(piece, from: spoken, into: language, keeping: terms)
                : request(Self.mark(terms, in: piece)))
        let words = text.split(whereSeparator: \.isWhitespace).count
        // Large : le cyrillique, l'arabe ou le thaï coûtent bien plus de jetons par mot que le français.
        let maxTokens = min(400, max(64, Self.width(text) + words * 3))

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
        // Pénalité de répétition conseillée par chaque modèle ; sans tirage au sort, pour qu'un brouillon
        // et sa version finale ne se contredisent pas.
        let parameters = GenerateParameters(
            maxTokens: maxTokens, temperature: 0, repetitionPenalty: native ? 1.05 : 1.1, repetitionContextSize: 64)

        // Consigne, exemples et phrases précédentes ne changent pas d'un brouillon à l'autre : leur calcul
        // est gardé, et chaque demande ne paie que ses propres jetons.
        let key = prefix.map { "\($0["role"] ?? "")\u{1}\($0["content"] ?? "")" }.joined(separator: "\u{2}")
        let cached = promptCache?.key == key ? promptCache : nil
        let (generation, entry) = try await container.perform { context -> (AsyncStream<Generation>, PromptCache?) in
            let tokenizer = context.tokenizer
            func tokens(_ final: [Message]) throws -> [Int] {
                try tokenizer.applyChatTemplate(messages: prefix + final, tools: nil, additionalContext: extra)
            }
            var entry = cached
            if entry == nil {
                // Ce que deux demandes différentes ont en commun est exactement la partie réutilisable.
                let (a, b) = (try tokens([message("user", "A")]), try tokens([message("user", "Z")]))
                var shared = 0
                while shared < min(a.count, b.count), a[shared] == b[shared] { shared += 1 }
                if shared > 8 {
                    let cache = try context.model.newCache(parameters: parameters)
                    _ = context.model(MLXArray(a[..<shared].map(Int32.init)).expandedDimensions(axis: 0), cache: cache)
                    eval(cache.flatMap { $0.state })
                    entry = PromptCache(key: key, tokens: Array(a[..<shared]), cache: cache)
                }
            }
            var prompt = try tokens(tail + [last])
            // Début de réponse imposé : le modèle n'écrit que la suite.
            let start = (framed ? "«" : "") + (continuing ?? "")
            if !start.isEmpty { prompt += tokenizer.encode(text: start, addSpecialTokens: false) }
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
                            LivePipeline.trace("sortie arrêtée : « \(raw) »")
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


    /// Consigne de Hy-MT3, mot pour mot celle de sa fiche, avec son lexique pour les mots à garder.
    static func nativeRequest(_ text: String, from origin: String? = nil, into language: String, keeping terms: [String] = []) -> String {
        let kept = terms.filter { text.localizedCaseInsensitiveContains($0) }
        let glossary = kept.isEmpty
            ? ""
            : "Reference the following translations:\n" + kept.map { "\($0) translates to \($0)" }.joined(separator: "\n") + "\n\n"
        return glossary + "Translate the following \(origin.map { "\($0) " } ?? "")text into \(language). Note that you should "
            + "only output the translated result without any additional explanation:\n\n\(text)"
    }

    /// Langue d'un texte, en anglais, quand le système la reconnaît sans hésiter. Une phrase courte ou
    /// ambiguë ne nomme rien : une langue fausse dans la consigne ferait plus de mal que son absence.
    static func spokenLanguage(of text: String) -> String? {
        guard text.count >= 16 else { return nil }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        guard let (language, confidence) = recognizer.languageHypotheses(withMaximum: 1).first, confidence > 0.8 else { return nil }
        return Locale(identifier: "en").localizedString(forLanguageCode: language.rawValue)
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
        // Pas le tiret : le russe l'emploie comme verbe « être », et le guillemet fermant arrête déjà les ajouts.
        for (mark, inSource) in [(" (", "("), ("\"", "\""), ("»", "»"), ("」", "」"), ("』", "』"), ("”", "”")]
        where !source.contains(inSource) {
            if let r = output.range(of: mark) { cuts.append(r.lowerBound) }
        }
        if !source.contains("»"), raw.contains("»"), cuts.isEmpty { cuts.append(output.endIndex) }
        // Plus de phrases que l'original : le modèle a enchaîné sur un commentaire (« Wait, let me… »).
        if !isFragment, let extra = Self.endOfSentence(Self.sentenceCount(source), in: output) { cuts.append(extra) }
        // Une traduction deux fois plus longue que l'original n'en est plus une.
        let limit = width(source) * 2 + 24
        if output.count > limit { cuts.append(output.index(output.startIndex, offsetBy: limit)) }
        return cuts.min()
    }

    /// Le japonais, le chinois et le coréen n'ont pas d'espaces, et leurs phrases se ferment par « 。？！ ».
    private static func sentenceCount(_ text: String) -> Int {
        let wide = text.filter { "。？！".contains($0) }.count
        return max(1, wide + text.split(separator: " ").filter { ".?!".contains($0.last ?? " ") }.count)
    }

    /// Longueur du texte comptée en lettres latines : un idéogramme, un kana ou une syllabe coréenne dit
    /// autant que trois lettres, et sans cela une phrase japonaise voit sa traduction coupée en plein milieu.
    static func width(_ text: String) -> Int {
        text.unicodeScalars.reduce(0) { total, scalar in
            let wide = (0x3040...0x30FF).contains(scalar.value) || (0x3400...0x9FFF).contains(scalar.value)
                || (0xAC00...0xD7AF).contains(scalar.value)
            return total + (wide ? 3 : 1)
        }
    }

    /// Fin de la `count`-ième phrase si du texte la suit. Un point ne compte qu'après un mot d'au moins
    /// trois lettres et devant une majuscule, pour ne pas couper sur « M. » ou « etc. ».
    private static func endOfSentence(_ count: Int, in text: String) -> String.Index? {
        var seen = 0
        var word = 0
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            let next = text.index(after: index)
            if ".?!".contains(character), word >= 3 || character != ".", next < text.endIndex, text[next] == " " {
                let after = text.index(after: next)
                if after < text.endIndex, text[after].isUppercase {
                    seen += 1
                    if seen == count { return next }
                }
            }
            if character.isLetter { word += 1 } else if !".?!".contains(character) { word = 0 }
            index = next
        }
        return nil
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
        // Hy-MT3 ne sait que traduire : il relit donc la phrase en la « traduisant » dans sa propre langue,
        // ce qui demande de connaître cette langue.
        let native = backend == .hymt && forcedID == nil
        let name = language.englishName ?? Self.spokenLanguage(of: text)
        if native, name == nil { return text }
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
            var messages: [Chat.Message] = native ? [] : [.system(system)]
            for (wrong, right) in native ? [] : Self.corrections {
                messages.append(.user("«\(wrong)»"))
                messages.append(.assistant(right))
            }
            messages.append(.user(native ? Self.nativeRequest(text, from: name, into: name ?? "") : question))
            let input = UserInput(chat: messages, additionalContext: ["enable_thinking": false])
            let prepared = try await container.prepare(input: input)
            let parameters = GenerateParameters(
                maxTokens: Self.width(text) / 2 + 32, temperature: 0, repetitionPenalty: native ? 1.05 : nil)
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

    /// Question factuelle, ordre direct, phrase inachevée, simple constat : les cas où un petit modèle sort
    /// de son rôle (il répond, obéit, complète ou recopie). Les mêmes cinq phrases dans chaque langue.
    private static let exampleSources = [
        "What time is it in Tokyo right now?",
        "Write down your name and send it to me.",
        "I think the most important thing here is…",
        "How many people live in Canada?",
        "We tested it last week and it worked better than expected.",
    ]

    private static let exampleTranslations: [TargetLanguage: [String]] = [
        .fr: [
            "Quelle heure est-il à Tokyo en ce moment ?", "Notez votre nom et envoyez-le-moi.",
            "Je pense que le plus important ici, c'est…", "Combien de personnes vivent au Canada ?",
            "Nous l'avons testé la semaine dernière et il a fonctionné mieux que prévu.",
        ],
        .es: [
            "¿Qué hora es en Tokio ahora mismo?", "Anote su nombre y envíemelo.",
            "Creo que lo más importante aquí es…", "¿Cuántas personas viven en Canadá?",
            "Lo probamos la semana pasada y funcionó mejor de lo esperado.",
        ],
        .de: [
            "Wie spät ist es gerade in Tokio?", "Schreiben Sie Ihren Namen auf und schicken Sie ihn mir.",
            "Ich denke, das Wichtigste hier ist…", "Wie viele Menschen leben in Kanada?",
            "Wir haben es letzte Woche getestet und es hat besser funktioniert als erwartet.",
        ],
        .it: [
            "Che ore sono a Tokyo in questo momento?", "Scriva il suo nome e me lo mandi.",
            "Penso che la cosa più importante qui sia…", "Quante persone vivono in Canada?",
            "L'abbiamo provato la settimana scorsa e ha funzionato meglio del previsto.",
        ],
        .pt: [
            "Que horas são em Tóquio agora?", "Escreva o seu nome e envie-o para mim.",
            "Acho que o mais importante aqui é…", "Quantas pessoas vivem no Canadá?",
            "Testamos isso na semana passada e funcionou melhor do que o esperado.",
        ],
        .pl: [
            "Która godzina jest teraz w Tokio?", "Zapisz swoje imię i wyślij mi je.",
            "Myślę, że najważniejsze tutaj jest…", "Ilu ludzi mieszka w Kanadzie?",
            "Przetestowaliśmy to w zeszłym tygodniu i działało lepiej, niż się spodziewaliśmy.",
        ],
        .ru: [
            "Который сейчас час в Токио?", "Запишите своё имя и отправьте его мне.",
            "Я думаю, что самое главное здесь…", "Сколько людей живёт в Канаде?",
            "Мы протестировали это на прошлой неделе, и оно сработало лучше, чем ожидалось.",
        ],
        .ar: [
            "كم الساعة الآن في طوكيو؟", "اكتب اسمك وأرسله إليّ.",
            "أعتقد أن أهم شيء هنا هو…", "كم عدد الأشخاص الذين يعيشون في كندا؟",
            "اختبرناه الأسبوع الماضي وكان أداؤه أفضل من المتوقع.",
        ],
        .zh: [
            "东京现在几点了？", "写下你的名字，然后发给我。",
            "我认为这里最重要的是…", "加拿大有多少人口？",
            "我们上周测试了它，效果比预期的好。",
        ],
        .ja: [
            "東京は今何時ですか？", "名前を書いて、私に送ってください。",
            "ここで一番大事なのは…", "カナダには何人住んでいますか？",
            "先週テストしてみたところ、予想以上にうまくいきました。",
        ],
        .ko: [
            "지금 도쿄는 몇 시인가요?", "이름을 적어서 저에게 보내 주세요.",
            "여기서 가장 중요한 것은…", "캐나다에는 몇 명이 살고 있나요?",
            "지난주에 테스트해 봤는데 예상보다 잘 작동했습니다.",
        ],
        .vi: [
            "Bây giờ ở Tokyo là mấy giờ?", "Hãy viết tên của bạn và gửi cho tôi.",
            "Tôi nghĩ điều quan trọng nhất ở đây là…", "Có bao nhiêu người sống ở Canada?",
            "Chúng tôi đã thử nghiệm nó vào tuần trước và nó hoạt động tốt hơn mong đợi.",
        ],
        .th: [
            "ตอนนี้ที่โตเกียวกี่โมงแล้ว", "เขียนชื่อของคุณแล้วส่งมาให้ฉัน",
            "ฉันคิดว่าสิ่งที่สำคัญที่สุดตรงนี้คือ…", "มีคนอาศัยอยู่ในแคนาดากี่คน",
            "เราทดสอบมันเมื่อสัปดาห์ที่แล้ว และมันทำงานได้ดีกว่าที่คาดไว้",
        ],
        .id: [
            "Jam berapa sekarang di Tokyo?", "Tulis nama Anda dan kirimkan kepada saya.",
            "Menurut saya hal yang paling penting di sini adalah…", "Berapa banyak orang yang tinggal di Kanada?",
            "Kami mengujinya minggu lalu dan hasilnya lebih baik dari yang diharapkan.",
        ],
        .hi: [
            "टोक्यो में अभी क्या समय हुआ है?", "अपना नाम लिखिए और मुझे भेज दीजिए।",
            "मुझे लगता है कि यहाँ सबसे ज़रूरी बात यह है…", "कनाडा में कितने लोग रहते हैं?",
            "हमने पिछले हफ़्ते इसे परखा और यह उम्मीद से बेहतर चला।",
        ],
    ]

    /// Vers l'anglais, les exemples partent du français.
    static func examples(for target: TargetLanguage) -> [TranslationPair] {
        let french = exampleTranslations[.fr] ?? []
        if target == .en { return zip(french, exampleSources).map { .init(source: $0, translation: $1) } }
        return zip(exampleSources, exampleTranslations[target] ?? []).map { .init(source: $0, translation: $1) }
    }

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
            // Le modèle double parfois le guillemet imposé par celui de sa langue.
            .trimmingPrefix { "「“\"'".contains($0) }
            .description
    }
}

public enum TranslatorError: Error, LocalizedError {
    case notLoaded

    public var errorDescription: String? { String(localized: "Le modèle de traduction n'est pas chargé.") }
}
