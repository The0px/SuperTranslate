import Foundation

/// Note un moteur sur des extraits dont le texte est connu, découpés comme en direct : taux d'erreur par mot,
/// retard d'affichage et coût de calcul.
func compareASR(list: URL, transcriber: Transcriber, language: SourceLanguage) async throws {
    let block = 2_400  // 150 ms, le rythme de l'app
    let clips = try readClips(list)
    var (errors, expected, audio, compute) = (0, 0, 0.0, 0.0)
    var steps: [Double] = []
    var lags: [Double] = []
    let cpu = cpuSeconds()
    for clip in clips {
        let samples = clip.samples
        // Silence final : de quoi valider la dernière phrase, quel que soit le moteur.
        let padded = samples + [Float](repeating: 0, count: 64_000)
        let segmenter = await transcriber.makeSegmenter(language: language)
        var gain = AutoGain()
        var (committed, partial) = ("", "")
        var shown: [(time: Double, words: Int)] = []
        for start in stride(from: 0, to: padded.count, by: block) {
            let end = min(start + block, padded.count)
            await segmenter.append(gain.process(Array(padded[start..<end])))
            let began = Date()
            let out = try await segmenter.step()
            let spent = -began.timeIntervalSinceNow
            if start < samples.count {
                steps.append(spent)
                compute += spent
            }
            for text in out.committed { committed += " " + text }
            if let text = out.partial { partial = text }
            shown.append((Double(end) / 16_000 + spent, spokenWords(committed + " " + partial).count))
        }
        let (reference, heard) = (spokenWords(clip.text), spokenWords(committed + " " + partial))
        let wrong = wordDistance(reference, heard)
        errors += wrong
        expected += reference.count
        let length = Double(samples.count) / 16_000
        audio += length
        // Débit supposé régulier : mots prononcés à cet instant, moins mots à l'écran, ramenés en secondes.
        let rate = Double(heard.count) / length
        for moment in stride(from: 2, to: length, by: 0.1) where rate > 0 {
            lags.append(moment - Double(shown.last { $0.time <= moment }?.words ?? 0) / rate)
        }
        if ProcessInfo.processInfo.environment["ST_TRACE"] != nil {
            print("\(wrong)/\(reference.count)\n  réf. \(reference.joined(separator: " "))\n  lu   \(committed) | \(partial)")
        }
    }
    steps.sort()
    lags.sort()
    guard expected > 0, !lags.isEmpty else { return print("aucun extrait lisible") }
    print(String(format: "%d extraits, %.0f s d'audio, %d mots", clips.count, audio, expected))
    print(String(format: "erreurs : %.1f %% des mots", Double(errors) / Double(expected) * 100))
    print(String(format: "retard d'affichage : médiane %.2f s, 9 fois sur 10 sous %.2f s", lags[lags.count / 2], lags[lags.count * 9 / 10]))
    print(String(format: "pas : médiane %.0f ms, 9 fois sur 10 sous %.0f ms, max %.0f ms", steps[steps.count / 2] * 1000,
        steps[steps.count * 9 / 10] * 1000, steps.last! * 1000))
    print(String(format: "calcul : %.1f %% du temps réel, processeur %.1f s pour %.0f s d'audio — mémoire %.0f Mo",
        compute / audio * 100, cpuSeconds() - cpu, audio, footprintMB()))
}

/// Liste « fichier<tabulation>texte », une ligne par extrait.
func readClips(_ list: URL) throws -> [(samples: [Float], text: String)] {
    try String(contentsOf: list, encoding: .utf8).split(separator: "\n").compactMap { line in
        let parts = line.split(separator: "\t")
        guard parts.count == 2 else { return nil }
        return (normalized(try loadSamples(URL(fileURLWithPath: String(parts[0])))), String(parts[1]))
    }
}

/// Des corpus contiennent des voix à peine audibles, que l'app prendrait pour du souffle : tous les extraits
/// sont ramenés au volume d'une vidéo ordinaire.
private func normalized(_ samples: [Float]) -> [Float] {
    let rms = StreamingSegmenter.rms(samples[...])
    return rms > 0 ? samples.map { max(-1, min(1, $0 * 0.08 / rms)) } : samples
}

func spokenWords(_ text: String) -> [String] {
    text.lowercased().replacingOccurrences(of: "’", with: "'")
        .split { !($0.isLetter || $0.isNumber || $0 == "'") }.map(String.init)
}

func wordDistance(_ a: [String], _ b: [String]) -> Int {
    var row = Array(0...b.count)
    for i in a.indices {
        var diagonal = row[0]
        row[0] = i + 1
        for j in b.indices {
            let substitution = diagonal + (a[i] == b[j] ? 0 : 1)
            diagonal = row[j + 1]
            row[j + 1] = min(substitution, row[j] + 1, diagonal + 1)
        }
    }
    return row[b.count]
}

func cpuSeconds() -> Double {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
}
