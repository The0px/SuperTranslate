import Foundation

public struct SubtitleLine: Identifiable, Sendable, Equatable {
    public let id: Int
    public var source: String
    public var translation: String
    /// Faux tant que la traduction affichée est un brouillon ou en cours de génération.
    public var isSettled: Bool
}

public struct SubtitleSnapshot: Sendable, Equatable {
    /// Dernières phrases validées, de la plus ancienne à la plus récente.
    public var lines: [SubtitleLine] = []
    /// Phrase en cours, encore susceptible de changer.
    public var draft: SubtitleLine?
    /// Nombre de mots transcrits dont la traduction est à l'écran, depuis le début (mesure du retard).
    /// De la musique sans paroles est en cours : rien à sous-titrer, mais l'app écoute toujours.
    public var isMusic = false
    public var coveredWords = 0
    /// Nombre de mots transcrits depuis le début, traduits ou non.
    public var heardWords = 0

    public init() {}
}

/// Audio → phrases → traductions. Une seule génération LFM3 à la fois : les phrases validées passent
/// avant le brouillon de la phrase en cours.
public actor LivePipeline {
    private let segmenter: any Segmenting
    private var failure: Error?
    private let translator: Translator
    private var source: SourceLanguage
    private var target: TargetLanguage
    private var keptTerms: [String] = []
    private var correctsTranscript = false
    private var mode = SubtitleMode.translation

    private var enhancer: VoiceEnhancer?
    private var autoGain = AutoGain()
    private var classifier: AudioClassifier?
    /// Deux dernières secondes d'audio, pour juger s'il s'agit de parole ou de musique.
    private var recent: [Float] = []
    private var unjudged = 0
    private var musicStreak = 0
    private var showsMusic = false
    private var wordlessSince: Date?
    /// Débit, en mots par seconde, à partir duquel on entend de la parole et non du chant.
    private let spokenRate = 2.2
    private var spokenUntil = Date.distantPast
    /// Écart « musique » moins « parole » au-delà duquel l'extrait est de la musique sans paroles.
    private let musicMargin: Float = 0.055

    private var lines: [SubtitleLine] = []
    private var nextID = 0
    private var queue: [Int] = []
    private var history: [TranslationPair] = []

    private var draftSource = ""
    private var draftTranslation = ""
    private var draftTranslatedSource = ""
    /// Change à chaque phrase validée : un brouillon généré avant ne concerne plus la phrase en cours.
    private var draftEpoch = 0
    private var lastDraftGrowth = Date()
    private var committedWords = 0
    private var worker: Task<Void, Never>?
    private var justDrafted = false

    private let continuation: AsyncStream<SubtitleSnapshot>.Continuation
    public nonisolated let snapshots: AsyncStream<SubtitleSnapshot>

    private let keptLines = 6
    private let contextPairs = 3

    public init(segmenter: any Segmenting, translator: Translator, source: SourceLanguage, target: TargetLanguage) {
        self.segmenter = segmenter
        self.translator = translator
        self.source = source
        self.target = target
        (snapshots, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    public func setLanguages(source: SourceLanguage, target: TargetLanguage) async {
        self.source = source
        self.target = target
        await segmenter.setLanguage(source)
        await reset()
    }

    public func setKeptTerms(_ terms: [String]) async {
        keptTerms = terms
        await segmenter.setKeptTerms(terms)
    }

    public func setMode(_ mode: SubtitleMode) {
        self.mode = mode
    }

    public func setCorrectsTranscript(_ enabled: Bool) {
        correctsTranscript = enabled
    }

    /// Temps entre deux appels de `tick`, en secondes, pour suivre la parole au plus près.
    public nonisolated var period: Double { segmenter.period }

    public func setFollowsSpeed(_ enabled: Bool) async { await segmenter.setFollowsSpeed(enabled) }

    /// Isole la voix avant la transcription. Sans effet sur ce que l'utilisateur entend.
    public func setIsolatesVoice(_ enabled: Bool) {
        // Si l'effet d'Apple est indisponible, on transcrit le son brut plutôt que d'échouer.
        // À moitié seulement : à fond, les artefacts de l'effet gênent plus la transcription que la musique.
        enhancer = enabled ? (enhancer ?? (try? VoiceEnhancer(strength: 0.5))) : nil
    }

    /// `nil` désactive le filtre : tout l'audio est transcrit.
    public func setClassifier(_ classifier: AudioClassifier?) {
        self.classifier = classifier
        musicStreak = 0
    }

    /// Vrai quand les deux derniers extraits étaient de la musique : un seul pourrait être un faux positif.
    private func isMusicPlaying() async -> Bool {
        let window = 2 * StreamingSegmenter.sampleRate
        guard let classifier else { return false }
        guard unjudged >= window * 3 / 4, recent.count >= window else { return musicStreak >= 2 }
        unjudged = 0
        guard let verdict = try? await classifier.classify(recent) else { return false }
        let margin = (verdict.scores[.music] ?? 0) - (verdict.scores[.speech] ?? 0)
        musicStreak = margin > musicMargin ? musicStreak + 1 : 0
        Self.trace(String(format: "musique − parole %.3f", margin))
        return musicStreak >= 2
    }

    public func reset() async {
        await segmenter.reset()
        lines = []
        queue = []
        history = []
        draftSource = ""
        draftTranslation = ""
        draftTranslatedSource = ""
        publish()
    }

    /// Mise au point : avec ST_DUMP, le son reçu est aussi écrit tel quel dans ce fichier (flottants 32 bits, 16 kHz).
    private static let dump: FileHandle? = ProcessInfo.processInfo.environment["ST_DUMP"].flatMap { path in
        FileManager.default.createFile(atPath: path, contents: nil)
        return FileHandle(forWritingAtPath: path)
    }

    public func append(_ samples: [Float]) async {
        Self.dump?.write(samples.withUnsafeBufferPointer { Data(buffer: $0) })
        let samples = autoGain.process(enhancer?.process(samples) ?? samples)
        if classifier != nil {
            recent.append(contentsOf: samples)
            unjudged += samples.count
            let window = 2 * StreamingSegmenter.sampleRate
            if recent.count > window { recent.removeFirst(recent.count - window) }
        }
        await segmenter.append(samples)
    }

    /// À appeler régulièrement (≈ toutes les 0,5 s) : transcrit l'audio en attente et lance les traductions.
    public func tick() async throws {
        if let failure { throw failure }
        let sung = await isMusicPlaying()
        let began = Date()
        let out = try await segmenter.step()
        // Une voix parlée sur une musique forte ressemble à de la musique pour le classifieur. Le débit
        // tranche : au-dessus de deux mots par seconde quelqu'un parle, et on le croit quelques secondes
        // de plus pour qu'une respiration ne fasse pas tout effacer.
        if let rate = out.wordRate, rate >= spokenRate { spokenUntil = Date().addingTimeInterval(6) }
        if sung, spokenUntil < Date() {
            // Rien à sous-titrer. On garde la fin de l'audio : sans elle les premiers mots d'une voix
            // qui reprend seraient perdus.
            await segmenter.keepTail(2)
            if !draftSource.isEmpty || !showsMusic {
                draftSource = ""
                draftTranslation = ""
                draftEpoch += 1
                showsMusic = true
                publish()
            }
            return
        }
        // Du son sans un seul mot depuis deux secondes : on affiche des notes plutôt qu'un écran vide.
        // Marche sans EmbeddingGemma ; lui sert en plus quand la transcription invente des paroles.
        let heard = (out.committed + [out.partial ?? ""]).reduce(0) { $0 + Self.wordCount($1) }
        if out.isSilent {
            wordlessSince = nil
        } else if out.isWordless {
            wordlessSince = wordlessSince ?? Date()
        } else if heard >= 3 {
            wordlessSince = nil
        }
        let music = wordlessSince.map { -$0.timeIntervalSinceNow > 2 } ?? false
        if music != showsMusic {
            showsMusic = music
            publish()
        }
        Self.trace("silence \(out.isSilent), sans paroles \(out.isWordless), barres \(showsMusic), validé \(out.committed), partiel « \(out.partial ?? "-") »")
        // Un ou deux mots isolés au milieu d'un son sans paroles : la transcription les invente sur de
        // la musique (« Oh », « Thank you »). On attend une vraie suite de mots pour y croire.
        if wordlessSince != nil, !out.isWordless { return }
        Self.trace("pas \(Int(-began.timeIntervalSinceNow * 1000)) ms, validé \(out.committed.count), partiel \(out.partial?.split(separator: " ").count ?? -1) mots")
        guard !out.committed.isEmpty || out.partial != nil else { return }

        for text in out.committed {
            var line = SubtitleLine(id: nextID, source: text, translation: "", isSettled: false)
            nextID += 1
            committedWords += Self.wordCount(text)
            // On garde le brouillon à l'écran jusqu'à la traduction définitive, pour éviter un trou.
            line.translation = draftTranslation
            if Self.isVocalise(text) {
                // « La la la » : rien à lire ni à traduire, on montre que ça chante.
                line.translation = Self.notes
                line.isSettled = true
            } else if mode != .translation {
                // Sous-titres dans la langue parlée : le texte s'affiche tout de suite, la relecture suit.
                line.translation = text
                line.isSettled = mode == .transcript
                if mode == .corrected { queue.append(line.id) }
            } else {
                queue.append(line.id)
            }
            lines.append(line)
            draftTranslation = ""
            draftTranslatedSource = ""
            draftSource = ""
            lastDraftGrowth = Date()
            draftEpoch += 1
        }
        if lines.count > keptLines { lines.removeFirst(lines.count - keptLines) }
        if let partial = out.partial {
            // On ne garde que les mots confirmés par deux transcriptions de suite, et seulement s'ils
            // prolongent ce qui est déjà affiché : un mot montré puis réécrit rend les sous-titres illisibles.
            if partial.isEmpty {
                draftSource = ""
                draftTranslation = ""
            } else {
                extendDraft(stable: out.stable, partial: partial)
            }
            if Self.isVocalise(draftSource) {
                draftTranslation = Self.notes
                draftTranslatedSource = draftSource
            } else if mode != .translation {
                draftTranslation = draftSource
                draftTranslatedSource = draftSource
            } else if draftTranslation == Self.notes {
                draftTranslation = ""
                draftTranslatedSource = ""
            }
        }
        publish()
        pump()
    }

    // MARK: - Traduction

    private func pump() {
        guard worker == nil else { return }
        worker = Task { await self.drain() }
    }

    private func drain() async {
        defer { worker = nil }
        while !Task.isCancelled {
            // La phrase en cours passe d'abord : une phrase validée garde son brouillon à l'écran, elle peut
            // attendre sa version définitive. Une sur deux au plus, pour qu'elle finisse quand même par arriver.
            if draftNeedsTranslation, queue.isEmpty || !justDrafted {
                justDrafted = true
                await translateDraft()
            } else if let id = queue.first {
                justDrafted = false
                queue.removeFirst()
                await translateLine(id)
            } else {
                return
            }
        }
    }

    private var draftNeedsTranslation: Bool {
        guard mode == .translation, draftSource != draftTranslatedSource else { return false }
        let words = draftSource.split(whereSeparator: \.isWhitespace).count
        guard words >= 2 else { return false }
        // Une génération dure 200 à 400 ms : on peut suivre la parole mot par mot.
        return true
    }

    /// Attend la fin des traductions en cours (tests et mesures).
    public func waitUntilIdle() async {
        while let worker { await worker.value }
    }

    /// Un refus du service en ligne (clé, modèle, quota) se répète à chaque phrase : il arrête l'écoute
    /// et s'affiche, au lieu de laisser des sous-titres vides sans explication.
    private func note(_ error: Error) {
        Self.trace("erreur : \(error.localizedDescription)")
        if error is MistralError { failure = error }
    }

    private func translateLine(_ id: Int) async {
        guard var text = lines.first(where: { $0.id == id })?.source else { return }
        let began = Date()
        var result = ""
        defer { Self.trace("phrase \(Int(-began.timeIntervalSinceNow * 1000)) ms, \(text.split(separator: " ").count) mots → « \(result) »") }
        if mode == .corrected {
            var fixed = text
            do {
                fixed = try await translator.correct(text, in: source, context: history.suffix(2).map(\.source))
            } catch {
                note(error)
            }
            update(id) {
                $0.translation = fixed
                $0.isSettled = true
            }
            history.append(TranslationPair(source: fixed, translation: fixed))
            if history.count > contextPairs { history.removeFirst(history.count - contextPairs) }
            return
        }
        do {
            // Seulement sur les phrases validées, et jamais quand d'autres attendent : le direct passe avant.
            if correctsTranscript, queue.isEmpty {
                text = try await translator.correct(text, in: source, context: history.suffix(2).map(\.source))
                update(id) { $0.source = text }
            }
            // Le brouillon ne fait que s'allonger, mot après mot ; la phrase validée est retraduite en entier
            // et remplace le brouillon d'un seul coup. Une seule correction par phrase reste lisible, et la
            // traduction finale n'hérite pas des maladresses d'un texte écrit à l'aveugle.
            let hadDraft = !(lines.first { $0.id == id }?.translation.isEmpty ?? true)
            let stream = try await translator.translate(
                text, from: source, to: target, context: history, keeping: keptTerms)
            for await partial in stream {
                result = partial
                if !hadDraft { update(id) { $0.translation = partial } }
            }
        } catch {
            note(error)
            result = ""
        }
        update(id) {
            if !result.isEmpty { $0.translation = result }
            $0.isSettled = true
        }
        if let line = lines.first(where: { $0.id == id }) { remember(line) }
    }

    private func translateDraft() async {
        let text = draftSource
        let epoch = draftEpoch
        var continued = false
        var result = ""
        let began = Date()
        defer { Self.trace("brouillon \(Int(-began.timeIntervalSinceNow * 1000)) ms, \(text.split(separator: " ").count) mots, époque \(epoch == draftEpoch ? "ok" : "périmée"), suite \(continued) → « \(result) »") }
        do {
            // La phrase s'est allongée : on garde le début déjà traduit et on ne génère que la suite,
            // quelques jetons au lieu de la phrase entière.
            let kept = Self.continuation(of: draftTranslation)
            continued = kept != nil
            let stream = try await translator.translate(
                text, from: source, to: target, context: history, isFragment: true, keeping: keptTerms,
                continuing: kept)
            // Premier brouillon ou suite d'un brouillon : affichage mot à mot. Une retraduction complète
            // remplace d'un bloc, sinon le texte déjà à l'écran se viderait.
            let streams = draftTranslation.isEmpty || kept != nil
            for await partial in stream {
                result = partial
                // Une suite repart du texte affiché moins son dernier mot : on attend qu'elle l'ait dépassé,
                // sinon ce mot disparaîtrait puis reviendrait à chaque passe.
                if streams, epoch == draftEpoch, partial.count > Self.bare(draftTranslation).count {
                    draftTranslation = partial
                    publish()
                }
            }
        } catch {
            note(error)
            return
        }
        // Une phrase validée entre-temps a remis le brouillon à zéro : ce résultat ne la concerne plus.
        guard epoch == draftEpoch else { return }
        draftTranslatedSource = text
        guard !result.isEmpty else { return }
        draftTranslation = result
        publish()
    }

    private static let traces = ProcessInfo.processInfo.environment["ST_TRACE"] != nil
    private static let origin = Date()
    /// Journal de mise au point, actif avec la variable d'environnement ST_TRACE.
    static func trace(_ message: @autoclosure () -> String) {
        guard traces else { return }
        print(String(format: "      · %.1f s %@", -origin.timeIntervalSinceNow, message()))
        fflush(stdout)
    }

    /// Allonge la phrase en cours sans jamais toucher aux mots déjà retenus.
    private func extendDraft(stable: String, partial: String) {
        var kept = draftSource.split(whereSeparator: \.isWhitespace)
        var candidate = stable.split(whereSeparator: \.isWhitespace)
        // Les trois derniers mots affichés se corrigent sur place : un mot faux resterait sinon jusqu'à la fin de
        // la phrase. Plus loin on a déjà lu, le changement gênerait plus que l'erreur.
        if candidate.count >= kept.count {
            for i in max(0, kept.count - 3)..<kept.count where !Self.sameWords(String(kept[i]), String(candidate[i])) {
                kept = Array(kept[..<i])
                break
            }
        }
        // Quand la transcription hésite, deux passes de suite ne s'accordent jamais et rien n'avancerait :
        // passé une demi-seconde, on prend ses mots sauf le dernier, le seul encore vraiment incertain.
        if candidate.count <= kept.count, -lastDraftGrowth.timeIntervalSinceNow > 0.5 {
            candidate = partial.split(whereSeparator: \.isWhitespace).dropLast(1)
        }
        guard candidate.count > kept.count else { return }
        let added = candidate[kept.count...]
        draftSource = (kept + added).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: ".,;:…!? "))
        lastDraftGrowth = Date()
    }

    /// Ce qui est déjà affiché et sera prolongé. Seul le dernier mot reste libre : c'est lui que
    /// l'ordre des mots de l'autre langue oblige parfois à déplacer.
    private static func continuation(of shown: String) -> String? {
        let words = shown.trimmingCharacters(in: CharacterSet(charactersIn: "…., "))
            .split(separator: " ").dropLast()
        return words.isEmpty ? nil : words.joined(separator: " ")
    }

    public static let notes = "♪  ♫  ♪"

    /// Vrai pour un texte fait uniquement de syllabes chantées (« la la la », « na na », « ooh »).
    static func isVocalise(_ text: String) -> Bool {
        let words = words(text).filter { !$0.isEmpty }
        guard !words.isEmpty else { return false }
        // Le même bout de phrase trois fois de suite : sur de la musique, la transcription invente
        // des paroles en boucle (« Push, push, push… »).
        let clauses = text.split(whereSeparator: { ",.;!?…".contains($0) })
            .map { StreamingSegmenter.normalize(String($0)) }.filter { !$0.isEmpty }
        if clauses.count >= 3, Set(clauses).count == 1 { return true }
        let syllables = words.allSatisfy { $0.wholeMatch(of: /(la|na|da|ta|ba|pa|sha|doo|dum|du|oh|ooh|oo|ah|ha|uh|hey|yeah|woo|wo|mm|hm|m)+/) != nil }
        // Un « oh » ou un « yeah » isolé peut être une vraie réplique : il en faut au moins deux syllabes.
        return syllables && words.joined().count >= 4
    }

    /// Texte sans les points de suspension ni la ponctuation finale d'un brouillon.
    private static func bare(_ text: String) -> String {
        text.trimmingCharacters(in: CharacterSet(charactersIn: "…., "))
    }

    private static func words(_ text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).map { StreamingSegmenter.normalize(String($0)) }
    }

    private static func wordCount(_ text: String) -> Int {
        // Japonais et chinois s'écrivent sans espaces : une phrase entière compterait pour un seul mot, et
        // passerait pour un mot isolé inventé sur de la musique. Deux signes y font à peu près un mot.
        text.split(whereSeparator: \.isWhitespace).reduce(0) { count, piece in
            count + max(1, piece.unicodeScalars.filter { (0x3040...0x9FFF).contains($0.value) }.count / 2)
        }
    }

    private static func sameWords(_ a: String, _ b: String) -> Bool {
        StreamingSegmenter.normalize(a) == StreamingSegmenter.normalize(b)
    }

    /// Remplace les points de suspension du brouillon par la ponctuation finale de la phrase transcrite.
    private static func settled(_ draft: String, source: String) -> String {
        let text = draft.trimmingCharacters(in: CharacterSet(charactersIn: "…. "))
        guard let mark = source.last, ".,;:".contains(mark) else { return text }
        return text + String(mark)
    }

    private func remember(_ line: SubtitleLine) {
        guard !line.translation.isEmpty else { return }
        history.append(TranslationPair(source: line.source, translation: line.translation))
        if history.count > contextPairs { history.removeFirst(history.count - contextPairs) }
    }

    private func update(_ id: Int, _ change: (inout SubtitleLine) -> Void) {
        guard let index = lines.firstIndex(where: { $0.id == id }) else { return }
        change(&lines[index])
        publish()
    }

    private func publish() {
        var snapshot = SubtitleSnapshot()
        snapshot.lines = lines
        if !draftSource.isEmpty {
            snapshot.draft = SubtitleLine(
                id: nextID, source: draftSource, translation: draftTranslation, isSettled: false)
        }
        let waiting = lines.filter { $0.translation.isEmpty }.reduce(0) { $0 + Self.wordCount($1.source) }
        snapshot.coveredWords = committedWords - waiting
            + (draftTranslation.isEmpty ? 0 : Self.wordCount(draftTranslatedSource))
        snapshot.isMusic = showsMusic
        snapshot.heardWords = committedWords + Self.wordCount(draftSource)
        continuation.yield(snapshot)
    }
}
