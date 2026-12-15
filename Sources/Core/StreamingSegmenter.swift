import Foundation

public struct SegmenterOutput: Sendable {
    /// Phrases stabilisées pendant ce pas, dans l'ordre.
    public var committed: [String] = []
    /// Texte encore instable (suite de la phrase en cours), `nil` si inchangé.
    public var partial: String?
    /// Début de `partial` identique à la transcription précédente : des mots qui ne devraient plus changer.
    public var stable = ""
    /// Du son, mais aucun mot reconnu : musique, bruitages, générique.
    public var isWordless = false
    /// Aucun son : ni parole ni musique.
    public var isSilent = false
}

/// Découpe un flux audio continu en phrases stables.
///
/// Cohere Transcribe n'est pas un modèle streaming : on retranscrit à chaque pas l'audio non encore validé,
/// puis on valide le début dès qu'il est confirmé (fin de phrase suivie d'audio, ou silence).
public actor StreamingSegmenter {
    public static let sampleRate = 16_000

    private let transcriber: Transcriber
    private var language: SourceLanguage

    private var buffer: [Float] = []
    private var freshSamples = 0
    private var previous: [String] = []
    private var lastPartial = ""

    private let silenceRMS: Float = 0.004
    private let trailingSilence = 0.7
    private let confirmMargin = 0.5
    /// Au-delà, on coupe à une virgule : un sous-titre court arrive plus tôt et se retranscrit plus vite.
    private let clauseLimit = 3.5
    private let softLimit = 6.0
    private let hardLimit = 10.0
    /// Fenêtre maximale de l'encodeur (35 s), avec de la marge.
    private let maxBuffer = 30.0

    public init(transcriber: Transcriber, language: SourceLanguage) {
        self.transcriber = transcriber
        self.language = language
    }

    public func setLanguage(_ language: SourceLanguage) {
        self.language = language
        reset()
    }

    public func reset() {
        buffer.removeAll(keepingCapacity: true)
        freshSamples = 0
        previous = []
        lastPartial = ""
    }

    /// Oublie l'audio en attente sauf la fin : pendant de la musique, de quoi rattraper une voix qui reprend.
    public func keepTail(_ seconds: Double) {
        let tail = Int(seconds * Double(Self.sampleRate))
        if buffer.count > tail { buffer.removeFirst(buffer.count - tail) }
        previous = []
        lastPartial = ""
    }

    public func append(_ samples: [Float]) {
        buffer.append(contentsOf: samples)
        freshSamples += samples.count
        let cap = Int(maxBuffer) * Self.sampleRate
        if buffer.count > cap { buffer.removeFirst(buffer.count - cap) }
    }

    public func step() async throws -> SegmenterOutput {
        var out = SegmenterOutput()
        let sr = Double(Self.sampleRate)
        guard freshSamples >= Int(0.15 * sr), buffer.count >= Int(0.4 * sr) else { return out }
        freshSamples = 0

        guard Self.containsSpeech(buffer, threshold: silenceRMS) else {
            // Rien à transcrire : on garde un court amorçage pour ne pas couper le prochain mot.
            buffer.removeFirst(max(0, buffer.count - Int(0.3 * sr)))
            previous = []
            out.isSilent = true
            if !lastPartial.isEmpty {
                out.committed.append(lastPartial)
                lastPartial = ""
                out.partial = ""
            }
            return out
        }

        let snapshot = buffer
        let duration = Double(snapshot.count) / sr
        let transcript = try await transcriber.transcribe(snapshot, language: language)
        let tokens = Self.align(transcript)
        // Moins d'un mot toutes les deux secondes sur un son continu : ce n'est pas de la parole. Sur de
        // la musique, le modèle invente volontiers un « Thank you » isolé.
        let sparse = duration >= 3 && Double(tokens.count) < duration * 0.5
        guard !tokens.isEmpty, !sparse else {
            previous = []
            if !lastPartial.isEmpty { lastPartial = ""; out.partial = "" }
            out.isWordless = true
            // Sans mots, rien ne sera jamais validé : on ne garde que la fin, sinon chaque passe
            // retranscrirait trente secondes de musique.
            if duration > 4 { keepTail(2) }
            return out
        }

        // Calculé avant toute mise à jour de `previous`.
        var agreed = 0
        while agreed < tokens.count, agreed < previous.count,
            Self.normalize(tokens[agreed].text) == previous[agreed]
        { agreed += 1 }

        // Un bout de phrase court attend une pause deux fois plus longue : quelqu'un qui parle lentement
        // s'arrête au milieu de ses phrases, et les couper là prive la transcription de son contexte.
        let pause = duration > clauseLimit ? trailingSilence : trailingSilence * 2
        let silentTail = Self.rms(snapshot.suffix(Int(pause * sr))) < silenceRMS
        var cut: (index: Int, time: Double)?

        if silentTail {
            cut = (tokens.count - 1, duration - 0.2)
        } else if let i = commitIndex(tokens: tokens, duration: duration) {
            let next = i + 1 < tokens.count ? tokens[i + 1].start : nil
            let end = tokens[i].end ?? duration
            cut = (i, next.map { ($0 + end) / 2 } ?? end + 0.1)
        }

        if let cut {
            out.committed.append(Self.join(tokens[...cut.index].map(\.text)))
            // `append` a pu allonger le tampon pendant la transcription : on coupe par rapport à son début.
            let drop = min(buffer.count, max(0, Int(cut.time * sr)))
            buffer.removeFirst(drop)
            let rest = Array(tokens[(cut.index + 1)...])
            previous = rest.map { Self.normalize($0.text) }
            lastPartial = Self.join(rest.map(\.text))
            out.stable = Self.join(rest.prefix(max(0, agreed - cut.index - 1)).map(\.text))
        } else {
            previous = tokens.map { Self.normalize($0.text) }
            lastPartial = Self.join(tokens.map(\.text))
            out.stable = Self.join(tokens.prefix(agreed).map(\.text))
        }
        out.partial = lastPartial
        return out
    }

    // MARK: - Décision de validation

    private func commitIndex(tokens: [Token], duration: Double) -> Int? {
        // Seul le préfixe identique à l'hypothèse précédente est considéré comme stable.
        var agreed = 0
        while agreed < tokens.count, agreed < previous.count,
            Self.normalize(tokens[agreed].text) == previous[agreed]
        { agreed += 1 }
        if duration > hardLimit { agreed = tokens.count }

        func last(where predicate: (Token) -> Bool, margin: Double, minWords: Int) -> Int? {
            var i = min(agreed, tokens.count) - 1
            while i >= minWords - 1 {
                let t = tokens[i]
                if let end = t.end, end <= duration - margin, predicate(t) { return i }
                i -= 1
            }
            return nil
        }

        if let i = last(where: { Self.endsSentence($0.text) }, margin: confirmMargin, minWords: 3) { return i }
        guard duration > clauseLimit else { return nil }
        if let i = last(where: { Self.endsClause($0.text) }, margin: 0.6, minWords: 4) { return i }
        guard duration > softLimit else { return nil }
        // Ni point ni virgule : on coupe là où le texte est assez ancien pour être fiable.
        return last(where: { _ in true }, margin: 1.5, minWords: 4)
    }

    // MARK: - Outils

    struct Token {
        let text: String
        var start: Double?
        var end: Double?
    }

    /// Rattache les temps des mots au texte : les mots sans étiquette CTC (ponctuation seule) n'en ont pas.
    static func align(_ transcript: Transcript) -> [Token] {
        let pieces = transcript.text.split(whereSeparator: \.isWhitespace).map(String.init)
        let words = transcript.words
        // Écritures sans espaces (japonais, chinois) : les mots chronométrés sont l'unité.
        if pieces.count <= 1, words.count > 3 {
            return words.map { Token(text: $0.text, start: $0.start, end: $0.end) }
        }
        var tokens: [Token] = []
        var w = 0
        var lastEnd: Double?
        for piece in pieces {
            var token = Token(text: piece, start: lastEnd, end: lastEnd)
            if w < words.count, core(words[w].text) == core(piece) {
                token.start = words[w].start
                token.end = words[w].end
                lastEnd = words[w].end
                w += 1
            }
            tokens.append(token)
        }
        return tokens
    }

    private static func core(_ s: String) -> String {
        String(s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    static func normalize(_ s: String) -> String { core(s) }

    private static func join(_ parts: [String]) -> String {
        let spaced = parts.contains { $0.unicodeScalars.contains { $0.value < 0x2E80 } }
        return parts.joined(separator: spaced ? " " : "")
    }

    private static func endsSentence(_ s: String) -> Bool {
        guard let last = s.last else { return false }
        return ".?!…。？！".contains(last)
    }

    private static func endsClause(_ s: String) -> Bool {
        guard let last = s.last else { return false }
        return ",;:，、；：".contains(last)
    }

    static func rms(_ samples: ArraySlice<Float>) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Float = 0
        for s in samples { sum += s * s }
        return (sum / Float(samples.count)).squareRoot()
    }

    /// Vrai si une tranche de 50 ms au moins dépasse le seuil.
    static func containsSpeech(_ samples: [Float], threshold: Float) -> Bool {
        let frame = sampleRate / 20
        var i = 0
        while i < samples.count {
            let end = min(i + frame, samples.count)
            if rms(samples[i..<end]) >= threshold { return true }
            i = end
        }
        return false
    }
}
