import Foundation

/// TinyASR écoute en continu : il reçoit le son au fil de l'eau et relit lui-même la phrase en cours.
/// La découpe en sous-titres suit les mêmes règles que pour Cohere, mais une vidéo accélérée n'est pas ralentie :
/// mesuré, le modèle s'y trompe davantage.
public actor TinySegmenter: Segmenting {
    private let models: TinyModels
    private var language: SourceLanguage
    private var session: TinySession?
    /// Langue de la session en cours, reconnue à l'oreille si `language` est `auto`.
    private var spoken: SourceLanguage?
    /// Change à chaque remise à zéro : un chargement commencé avant ne concerne plus l'écoute en cours.
    private var epoch = 0

    private var pending: [Float] = []
    /// Dernières secondes entendues, pour reconnaître la langue et rattraper une voix qui reprend.
    private var recent: [Float] = []
    private var open: [TinyWord] = []
    private var previous: [String] = []
    private var lastPartial = ""
    /// Instant du dernier changement de texte, à l'horloge de la session.
    private var changedAt = 0.0
    /// Fin du dernier mot déjà rendu : la suite du texte se repère au temps, car les mots peuvent encore changer.
    private var delivered = 0.0
    private var lastWord = ""
    /// Japonais : phrases déjà rendues que le moteur n'a pas encore validées.
    private var ahead = 0
    private var level: Float = 0
    private var terms: [String] = []

    private var sinceDetection = 0
    /// Autre langue entendue à la dernière vérification ; il en faut deux de suite pour changer.
    private var suspected: SourceLanguage?

    private let silenceRMS: Float = 0.004
    /// Recul avant de valider une phrase. Le moteur se relit si souvent que deux lectures d'accord ne prouvent
    /// rien ; le texte, lui, est déjà à l'écran.
    private static let patience = 1.0
    private static let rate = StreamingSegmenter.sampleRate
    private static let recentLimit = 8 * rate

    public init(models: TinyModels, language: SourceLanguage) {
        self.models = models
        self.language = language
    }

    public func setLanguage(_ language: SourceLanguage) {
        guard language != self.language else { return }
        self.language = language
        reset()
    }

    public func setKeptTerms(_ terms: [String]) {
        self.terms = terms
        session?.setTerms(terms)
    }

    /// Un pas ne coûte presque rien : plus il revient souvent, plus tôt le mot s'affiche.
    public nonisolated var period: Double { 0.05 }

    public func reset() {
        restart(with: [])
        recent = []
        spoken = nil
        suspected = nil
        sinceDetection = 0
    }

    public func keepTail(_ seconds: Double) {
        restart(with: Array(recent.suffix(Int(seconds * Double(Self.rate)))))
    }

    private func restart(with samples: [Float]) {
        epoch += 1
        session = nil
        pending = samples
        (open, previous, lastPartial, delivered, lastWord, ahead, changedAt) = ([], [], "", 0, "", 0, 0)
    }

    public func append(_ samples: [Float]) {
        level = max(StreamingSegmenter.rms(samples[...]), level * 0.9)
        pending.append(contentsOf: samples)
        recent.append(contentsOf: samples)
        sinceDetection += samples.count
        if recent.count > Self.recentLimit { recent.removeFirst(recent.count - Self.recentLimit) }
        // Modèle pas encore prêt : au-delà, le texte arriverait trop tard pour servir.
        let cap = 30 * Self.rate
        if pending.count > cap { pending.removeFirst(pending.count - cap) }
    }

    public func step() async throws -> SegmenterOutput {
        var out = SegmenterOutput()
        guard !pending.isEmpty else { return out }
        if language == .auto { try await followLanguage() }
        guard let session = try await currentSession() else {
            out.isSilent = level < silenceRMS
            return out
        }
        let samples = pending
        pending = []
        let heard = try session.push(samples)
        if spoken ?? language == .ja { return japanese(heard) }

        let settled = heard.committed.filter(isNew)
        out.committed = Self.sentences(settled)
        if let last = settled.last { (delivered, lastWord) = (last.end, last.text) }
        if let words = heard.open { open = words }
        open = open.filter(isNew)

        // Pendant une pause, le moteur ajoute « ... » au dernier mot pour dire que la phrase continue.
        let tokens = open.enumerated().map { i, word in
            let paused = i == open.count - 1 && word.text.hasSuffix("...")
            return StreamingSegmenter.Token(
                text: paused ? String(word.text.dropLast(3)) : word.text, start: word.start, end: word.end)
        }
        var agreed = 0
        while agreed < tokens.count, agreed < previous.count,
            StreamingSegmenter.normalize(tokens[agreed].text) == previous[agreed]
        { agreed += 1 }

        var first = 0
        if let begin = open.first?.start {
            let length = session.duration - begin
            if length >= 1 { out.wordRate = Double(tokens.count) / length }
            if heard.open != nil,
                let cut = StreamingSegmenter.commitIndex(
                    tokens: tokens, agreed: agreed, duration: session.duration - Self.patience, spoken: length, tempo: 1)
            {
                out.committed.append(Self.text(tokens[...cut], of: open))
                (delivered, lastWord) = (open[cut].end, tokens[cut].text)
                first = cut + 1
            }
        }
        if heard.open != nil || !out.committed.isEmpty {
            let partial = Self.text(tokens[first...], of: open)
            out.stable = Self.text(tokens[first..<max(first, agreed)], of: open)
            if partial != lastPartial || !out.committed.isEmpty { out.partial = partial }
            lastPartial = partial
            previous = tokens[first...].map { StreamingSegmenter.normalize($0.text) }
            open.removeFirst(first)
            changedAt = session.duration
        } else if !lastPartial.isEmpty, changedAt < session.duration - 0.25 {
            // Le moteur se tait quand sa relecture ne change rien : c'est une confirmation.
            changedAt = .infinity
            out.partial = lastPartial
            out.stable = lastPartial
        }
        judgeSound(&out)
        return out
    }

    /// Le moteur rend le japonais d'un bloc, sans temps par mot : on le découpe aux points, et les phrases
    /// déjà rendues se repèrent à leur rang.
    private func japanese(_ heard: (committed: [TinyWord], open: [TinyWord]?)) -> SegmenterOutput {
        var out = SegmenterOutput()
        let settled = Self.sentences(heard.committed)
        out.committed = Array(settled.dropFirst(ahead))
        ahead = max(0, ahead - settled.count)
        if let words = heard.open {
            open = words
            var rest = Self.sentences(words).dropFirst(ahead).map { $0.replacingOccurrences(of: "...", with: "") }
            // Une phrase relue à l'identique et déjà suivie d'une autre ne changera plus.
            if rest.count > 1, StreamingSegmenter.normalize(rest[0]) == previous.first {
                out.committed.append(rest.removeFirst())
                ahead += 1
            }
            previous = rest.map(StreamingSegmenter.normalize)
            lastPartial = rest.joined()
            out.partial = lastPartial
        }
        judgeSound(&out)
        return out
    }

    private func judgeSound(_ out: inout SegmenterOutput) {
        let empty = open.isEmpty && out.committed.isEmpty
        out.isSilent = level < silenceRMS && empty
        out.isWordless = level >= silenceRMS && empty
    }

    // MARK: - Langue

    private func currentSession() async throws -> TinySession? {
        if let session { return session }
        guard let wanted = language == .auto ? spoken : language else { return nil }
        let started = epoch
        let recognizer = try await models.recognizer(for: wanted)
        guard started == epoch else { return nil }
        let new = try TinySession(recognizer, language: wanted, terms: terms)
        session = new
        return new
    }

    /// Reconnaît la langue sur les premières secondes de parole, puis vérifie de temps en temps qu'elle n'a pas changé.
    private func followLanguage() async throws {
        guard sinceDetection >= (spoken == nil ? Self.rate / 2 : 3 * Self.rate) else { return }
        sinceDetection = 0
        let started = epoch
        guard let found = try await models.detect(Array(recent.suffix(spoken == nil ? Self.recentLimit : 5 * Self.rate))),
            started == epoch else { return }
        guard let current = spoken else {
            // Une langue peu sûre attend un peu plus de parole, mais pas indéfiniment : rien ne s'affiche d'ici là.
            if found.speech >= 1.5 && found.probability > 0.85 || found.speech >= 2.5 { spoken = found.language }
            return
        }
        guard found.language != current, found.speech >= 2.5, found.probability > 0.85 else {
            suspected = nil
            return
        }
        guard suspected == found.language else {
            suspected = found.language
            return
        }
        spoken = found.language
        suspected = nil
        keepTail(2)
    }

    // MARK: - Texte

    private func isNew(_ word: TinyWord) -> Bool {
        guard (word.start + word.end) / 2 > delivered else { return false }
        // Le dernier mot rendu, dont le temps vient d'être un peu repoussé.
        return word.start >= delivered + 0.1
            || StreamingSegmenter.normalize(word.text) != StreamingSegmenter.normalize(lastWord)
    }

    private static func text(_ tokens: ArraySlice<StreamingSegmenter.Token>, of words: [TinyWord]) -> String {
        tokens.indices.reduce(into: "") { result, i in
            if !result.isEmpty, words[i].join != true { result += " " }
            result += tokens[i].text
        }
    }

    private static func sentences(_ words: [TinyWord]) -> [String] {
        var result: [String] = []
        var current = ""
        func close() {
            if !current.isEmpty { result.append(current) }
            current = ""
        }
        for word in words {
            if !current.isEmpty, word.join != true { current += " " }
            // En japonais, un seul « mot » contient plusieurs phrases, et le moteur ajoute parfois un point
            // occidental après le « 。 ».
            for character in word.text {
                if character == ".", current.isEmpty, let last = result.last?.last, "。？！".contains(last) { continue }
                current.append(character)
                if "。？！".contains(character) { close() }
            }
            if StreamingSegmenter.endsSentence(word.text) { close() }
        }
        close()
        return result
    }
}
