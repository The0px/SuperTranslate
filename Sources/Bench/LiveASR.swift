import Foundation

/// Mots prononcés et leur position dans le son, pour mesurer le temps réel.
private struct Spoken { let text: String; let end: Double }

/// Joue des extraits à la suite, à la vitesse réelle et à travers toute la chaîne de l'app, puis mesure le délai
/// entre la fin de chaque mot prononcé et son apparition à l'écran.
/// Les temps des mots viennent de Cohere sur chaque extrait entier (`--align`), gardés dans `<liste>.words`.
func liveASR(list: URL, transcriber: Transcriber, language: SourceLanguage, speed: Double) async throws {
    let clips = try readClips(list)
    let times = list.appendingPathExtension("words")
    if CommandLine.arguments.contains("--align") {
        var lines: [String] = []
        for clip in clips {
            let words = try await transcriber.transcribe(clip.samples, language: language).words
            lines.append(words.map { "\($0.text)\u{1F}\($0.end)" }.joined(separator: "\t"))
        }
        return try lines.joined(separator: "\n").write(to: times, atomically: true, encoding: .utf8)
    }

    var spoken: [Spoken] = []
    var audio: [Float] = []
    let aligned = try String(contentsOf: times, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false)
    for (clip, line) in zip(clips, aligned) {
        let start = Double(audio.count) / 16_000
        for entry in line.split(separator: "\t") {
            let parts = entry.split(separator: "\u{1F}")
            guard parts.count == 2, let end = Double(parts[1]) else { continue }
            for word in spokenWords(String(parts[0])) { spoken.append(Spoken(text: word, end: (start + end) / speed)) }
        }
        audio += clip.samples + [Float](repeating: 0, count: 9_600)
    }
    // Lecture accélérée comme dans un navigateur : plus courte, à la même hauteur de voix.
    if speed != 1 { audio = TimeStretch.change(audio, rate: speed) }
    audio += [Float](repeating: 0, count: 48_000)

    let pipeline = LivePipeline(
        segmenter: await transcriber.makeSegmenter(language: language), translator: Translator(), source: language, target: .fr)
    await pipeline.setMode(.transcript)
    if let terms = option("--terms") { await pipeline.setKeptTerms(terms.split(separator: ",").map(String.init)) }
    let start = Date()
    var seen: [(time: Double, words: [String])] = []
    var rewrites = 0
    let reader = Task { () -> (seen: [(time: Double, words: [String])], rewrites: Int) in
        var lines: [Int: String] = [:]
        var before: [String] = []
        for await snapshot in pipeline.snapshots {
            for line in snapshot.lines { lines[line.id] = line.source }
            var all = lines
            if let draft = snapshot.draft { all[(lines.keys.max() ?? -1) + 1] = draft.source }
            // Mots déjà lus qui changent sous les yeux, sans compter une phrase simplement coupée en deux lignes.
            let now = all.sorted { $0.key < $1.key }.flatMap { spokenWords($0.value) }
            let settled = max(0, before.count - 60)
            let (old, new) = (Array(before[settled...]), Array(now.dropFirst(settled)))
            rewrites += wordDistance(old, new) - max(0, new.count - old.count)
            before = now
            seen.append((-start.timeIntervalSinceNow, now))
        }
        return (seen, rewrites)
    }
    let cpu = cpuSeconds()
    var offset = 0
    while offset < audio.count {
        let end = min(max(offset, Int(-start.timeIntervalSinceNow * 16_000)), audio.count)
        if end > offset { await pipeline.append(Array(audio[offset..<end])) }
        offset = end
        let began = Date()
        try await pipeline.tick()
        let rest = await pipeline.period + began.timeIntervalSinceNow
        if rest > 0 { try await Task.sleep(for: .seconds(rest)) }
    }
    let spent = cpuSeconds() - cpu
    try await Task.sleep(for: .milliseconds(300))
    reader.cancel()
    (seen, rewrites) = await reader.value

    var shown = [Double?](repeating: nil, count: spoken.count)
    var last: [String] = []
    for snapshot in seen where snapshot.words != last {
        last = snapshot.words
        for i in matches(spoken.map(\.text), last) where shown[i] == nil && snapshot.time > spoken[i].end - 0.6 {
            shown[i] = snapshot.time
        }
    }
    let delays = zip(shown, spoken).compactMap { time, word in time.map { $0 - word.end } }.sorted()
    let reference = clips.flatMap { spokenWords($0.text) }
    if ProcessInfo.processInfo.environment["ST_TEXT"] != nil { print(last.joined(separator: " ")) }
    guard !delays.isEmpty else { return print("rien d'affiché") }
    print(String(format: "délai mot→écran : médiane %.2f s, 9/10 sous %.2f s | erreurs %.1f %% | mots réécrits %.1f %% | processeur %.0f %% | %.0f Mo",
        delays[delays.count / 2], delays[delays.count * 9 / 10],
        Double(wordDistance(reference, last)) / Double(reference.count) * 100,
        Double(rewrites) / Double(max(1, last.count)) * 100, spent / (Double(audio.count) / 16_000) * 100, footprintMB()))
}

/// Indices de `a` présents dans la plus longue suite commune avec `b`.
private func matches(_ a: [String], _ b: [String]) -> [Int] {
    var table = [[Int32]](repeating: [Int32](repeating: 0, count: b.count + 1), count: a.count + 1)
    for i in a.indices.reversed() {
        for j in b.indices.reversed() {
            table[i][j] = a[i] == b[j] ? table[i + 1][j + 1] + 1 : max(table[i + 1][j], table[i][j + 1])
        }
    }
    var (i, j) = (0, 0)
    var found: [Int] = []
    while i < a.count, j < b.count {
        if a[i] == b[j] { found.append(i); i += 1; j += 1 }
        else if table[i + 1][j] >= table[i][j + 1] { i += 1 } else { j += 1 }
    }
    return found
}
