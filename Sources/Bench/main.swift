import AVFoundation
import Foundation

// Rejoue un fichier audio dans le pipeline comme s'il arrivait en direct, et mesure les latences.
// Usage : stbench <fichier audio> [--source en] [--target fr] [--fast]
// Transcription seule, notée sur des extraits de référence (« fichier<tabulation>texte » par ligne) :
//         stbench --compare <liste.tsv> --asr nano|full|tiny [--source en]
// Temps réel, délai entre un mot prononcé et son affichage (une première fois avec --align --asr full) :
//         stbench --live <liste.tsv> --asr nano|full|tiny [--source en] [--speed 1.5]

func loadSamples(_ url: URL) throws -> [Float] {
    let file = try AVAudioFile(forReading: url)
    let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
    try file.read(into: input)
    let converter = AVAudioConverter(from: file.processingFormat, to: target)!
    let capacity = AVAudioFrameCount(Double(input.frameLength) * 16_000 / file.processingFormat.sampleRate) + 1024
    let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity)!
    var fed = false
    var error: NSError?
    converter.convert(to: output, error: &error) { _, status in
        if fed { status.pointee = .endOfStream; return nil }
        fed = true
        status.pointee = .haveData
        return input
    }
    if let error { throw error }
    return Array(UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength)))
}

func footprintMB() -> Double { Double(ModelStorage.memoryFootprint()) / 1_048_576 }

let args = CommandLine.arguments
guard args.count >= 2 else {
    print("usage: stbench <audio> [--source en] [--target fr] [--fast]")
    exit(2)
}
func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}
let source = SourceLanguage(rawValue: option("--source") ?? "en") ?? .en
let target = TargetLanguage(rawValue: option("--target") ?? "fr") ?? .fr
let fast = args.contains("--fast")

let samples = ["--compare", "--live"].contains(args[1]) ? [] : try loadSamples(URL(fileURLWithPath: args[1]))
if !samples.isEmpty { print(String(format: "audio : %.1f s", Double(samples.count) / 16_000)) }

if let out = option("--enhance") {
    // Isolation de la voix seule : durée de traitement et fichier résultat, pour écoute et comparaison.
    let enhancer = try VoiceEnhancer()
    let t = Date()
    var result: [Float] = []
    var i = 0
    while i < samples.count {
        let end = min(i + 1_600, samples.count)
        result += enhancer.process(Array(samples[i..<end]))
        i = end
    }
    print(String(format: "isolation : %.2f s de calcul pour %.1f s d'audio", -t.timeIntervalSinceNow, Double(samples.count) / 16_000))
    let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(result.count))!
    buffer.frameLength = buffer.frameCapacity
    result.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: result.count) }
    try AVAudioFile(forWriting: URL(fileURLWithPath: out), settings: format.settings).write(from: buffer)
    exit(0)
}

if args.contains("--classify") {
    // Parole, musique ou bruit, par fenêtres : scores, durée et mémoire.
    let classifier = AudioClassifier()
    let t = Date()
    try await classifier.load()
    print(String(format: "classifieur chargé en %.1f s — %.0f Mo", -t.timeIntervalSinceNow, footprintMB()))
    let window = Int((Double(option("--window") ?? "2") ?? 2) * 16_000)
    var start = 0
    while start + window <= samples.count {
        let c = Date()
        let verdict = try await classifier.classify(Array(samples[start ..< start + window]))
        let scores = verdict.scores.sorted { $0.key.rawValue < $1.key.rawValue }
            .map { String(format: "%@ %.3f", $0.key.rawValue, $0.value) }.joined(separator: "  ")
        print(String(format: "[%5.1f s] %-6@ %4.0f ms  %@", Double(start) / 16_000, verdict.kind.rawValue,
            -c.timeIntervalSinceNow * 1000, scores))
        start += window
    }
    print(String(format: "mémoire finale : %.0f Mo", footprintMB()))
    exit(0)
}

let transcriber = Transcriber(model: TranscriberModel(rawValue: option("--asr") ?? "nano") ?? .nano)
let translator = option("--model").map { Translator(modelID: $0) } ?? Translator()
if let llm = option("--llm").flatMap(TranslatorModel.init(rawValue:)) {
    await translator.setModel(llm, mistralModel: option("--mistral-model"))
}
var t0 = Date()
// La traduction seule n'écoute rien : inutile d'attendre le modèle de transcription.
if !args.contains("--mt") {
    try await transcriber.load(language: source)
    print(String(format: "ASR chargé en %.1f s — %.0f Mo", -t0.timeIntervalSinceNow, footprintMB()))
}
if let list = option("--live") {
    try await liveASR(
        list: URL(fileURLWithPath: list), transcriber: transcriber, language: source, speed: Double(option("--speed") ?? "1") ?? 1)
    fflush(stdout)
    _exit(0)
}
if let list = option("--compare") {
    try await compareASR(list: URL(fileURLWithPath: list), transcriber: transcriber, language: source)
    fflush(stdout)
    _exit(0)
}
t0 = Date()
try await translator.load()
print(String(format: "LLM chargé en %.1f s — %.0f Mo", -t0.timeIntervalSinceNow, footprintMB()))

if args.contains("--mt") {
    let kept = Int(option("--context") ?? "0") ?? 0
    var history: [TranslationPair] = []
    // Traduction seule : une ligne par entrée standard, « … » final = phrase inachevée.
    while let line = readLine(), !line.isEmpty {
        let t = Date()
        var line = line
        if args.contains("--correct") {
            let c = Date()
            let fixed = try await translator.correct(line)
            print(String(format: "correction %4.0f ms  %@\n         ⇒ %@", -c.timeIntervalSinceNow * 1000, line, fixed))
            line = fixed
        }
        var last = ""
        var first: Double?
        for await partial in try await translator.translate(
            line, from: source, to: target, context: history, isFragment: line.hasSuffix("…"),
            keeping: (option("--keep") ?? "").split(separator: ",").map(String.init))
        {
            if first == nil { first = -t.timeIntervalSinceNow * 1000 }
            last = partial
        }
        print(String(format: "1er mot %4.0f ms, total %4.0f ms  %@\n         → %@",
            first ?? 0, -t.timeIntervalSinceNow * 1000, line, last))
        // Comme la chaîne en direct : les dernières phrases et leur traduction accompagnent la suivante.
        if kept > 0, !line.hasSuffix("…") {
            history = Array((history + [TranslationPair(source: line, translation: last)]).suffix(kept))
        }
    }
    // Sortie immédiate : une génération coupée en cours tourne encore, et la fin normale du programme
    // détruirait MLX sous ses pieds.
    fflush(stdout)
    _exit(0)
}

let pipeline = LivePipeline(
    segmenter: await transcriber.makeSegmenter(language: source), translator: translator, source: source, target: target)
if let mode = option("--mode").flatMap(SubtitleMode.init(rawValue:)) { await pipeline.setMode(mode) }
if args.contains("--boost") { await pipeline.setIsolatesVoice(true) }
if let terms = option("--terms") { await pipeline.setKeptTerms(terms.split(separator: ",").map(String.init)) }
if args.contains("--fixed-speed") { await pipeline.setFollowsSpeed(false) }
if args.contains("--skip-music") {
    let classifier = AudioClassifier()
    try await classifier.load()
    await pipeline.setClassifier(classifier)
}
let start = Date()
nonisolated(unsafe) var stalls: [Double] = []
nonisolated(unsafe) var rewrites = 0
nonisolated(unsafe) var shown: [Int: String] = [:]
nonisolated(unsafe) var coverage: [(time: Double, words: Int, heard: Int)] = []
let printer = Task {
    var seen: [Int: String] = [:]
    var lastDraft = ""
    var wasMusic = false
    var lastScreen = ""
    var lastChange = Date()
    for await snapshot in pipeline.snapshots {
        coverage.append((-start.timeIntervalSinceNow, snapshot.coveredWords, snapshot.heardWords))
        // Réécriture : un texte déjà affiché change au lieu de simplement s'allonger.
        var visible = snapshot.lines.map { ($0.id, $0.translation) }
        if let draft = snapshot.draft { visible.append((draft.id, draft.translation)) }
        for (id, text) in visible {
            let now = text.trimmingCharacters(in: CharacterSet(charactersIn: "…. ,"))
            if let before = shown[id], !before.isEmpty, !now.hasPrefix(before) { rewrites += 1 }
            shown[id] = now
        }
        // Écran figé : rien de neuf en traduction alors que la parole continue.
        let screen = snapshot.lines.map(\.translation).joined() + (snapshot.draft?.translation ?? "")
        if screen != lastScreen {
            let gap = -lastChange.timeIntervalSinceNow
            if gap > 1.5 { print(String(format: "      ⚠︎ écran figé %.1f s", gap)) }
            stalls.append(gap)
            lastScreen = screen
            lastChange = Date()
        }
        let clock = String(format: "[%5.1f s]", -start.timeIntervalSinceNow)
        if snapshot.isMusic != wasMusic {
            wasMusic = snapshot.isMusic
            print("\(clock) \(wasMusic ? "♪ notes affichées" : "♪ notes retirées")")
        }
        for line in snapshot.lines where line.isSettled && seen[line.id] != line.translation {
            seen[line.id] = line.translation
            print("\(clock) ✔︎ \(line.source)\n           → \(line.translation)")
        }
        if let draft = snapshot.draft, !draft.translation.isEmpty, draft.translation != lastDraft {
            lastDraft = draft.translation
            print("\(clock) … \(draft.source)\n           ~ \(draft.translation)")
        }
    }
}

var offset = 0
var tickTimes: [Double] = []
// Une seconde de silence à la fin pour valider la dernière phrase.
let padded = samples + [Float](repeating: 0, count: 24_000)
while offset < padded.count {
    // L'audio arrive au rythme de l'horloge, même si un pas de transcription a pris du retard.
    let due = fast ? offset + 4_000 : Int(-start.timeIntervalSinceNow * 16_000)
    let end = min(max(due, offset), padded.count)
    if end > offset { await pipeline.append(Array(padded[offset..<end])) }
    offset = end
    let t = Date()
    try await pipeline.tick()
    let spent = -t.timeIntervalSinceNow
    tickTimes.append(spent)
    if fast {
        await pipeline.waitUntilIdle()
    } else {
        let wait = 0.15 - spent
        if wait > 0 { try await Task.sleep(for: .seconds(wait)) }
    }
}
await pipeline.waitUntilIdle()
try await Task.sleep(for: .milliseconds(200))
printer.cancel()
let sorted = tickTimes.sorted()
let gaps = stalls.sorted()
print(String(format: "écran : %d mises à jour, plus long gel %.1f s, gels > 1,5 s : %d — fin à %.1f s pour %.1f s d'audio",
    gaps.count, gaps.last ?? 0, gaps.filter { $0 > 1.5 }.count, -start.timeIntervalSinceNow - 0.2,
    Double(samples.count) / 16_000))
print("réécritures de texte déjà affiché : \(rewrites)")
// Retard en mots : mots prononcés (débit supposé régulier) moins mots traduits à l'écran, chaque 100 ms.
let total = Double(coverage.last?.words ?? 0)
let length = Double(samples.count) / 16_000
var lags: [Double] = []
var moment = 2.0
while moment < length {
    let shown = coverage.last { $0.time <= moment }?.words ?? 0
    lags.append(total * moment / length - Double(shown))
    moment += 0.1
}
var hearing: [Double] = []
moment = 2.0
while moment < length {
    hearing.append(total * moment / length - Double(coverage.last { $0.time <= moment }?.heard ?? 0))
    moment += 0.1
}
hearing.sort()
if !hearing.isEmpty {
    print(String(format: "dont transcription : médiane %.1f mots, 9 fois sur 10 sous %.1f", hearing[hearing.count / 2], hearing[hearing.count * 9 / 10]))
}
lags.sort()
if !lags.isEmpty {
    print(String(format: "retard en mots : médiane %.1f, 9 fois sur 10 sous %.1f, pire %.1f (débit %.0f mots/min)",
        lags[lags.count / 2], lags[lags.count * 9 / 10], lags.last!, total / length * 60))
}
print(String(format: "pas de transcription : médiane %.0f ms, max %.0f ms — mémoire %.0f Mo",
    sorted[sorted.count / 2] * 1000, sorted.last! * 1000, footprintMB()))
