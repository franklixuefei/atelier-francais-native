import Foundation

enum ReadingEngine {
    static func generate(curriculum: Curriculum, level: String, candidates: [Word], seed: Int,
                         excluding: String? = nil) throws -> Reading {
        let sceneLevel = level == "B1" ? "A2" : level
        let scenes = curriculum.scenes.filter { $0.level == sceneLevel }
        var choices: [(reading: Reading, scene: Scene, fills: [String: Word])] = []
        let glossary = Dictionary(uniqueKeysWithValues: curriculum.words.map { ($0.id, $0) })
        let tokens = try sourceTokens()
        for scene in scenes {
            var fills: [String: Word] = [:]
            var used = Set<String>()
            var count = 0
            for slot in scene.slots {
                let eligible = candidates.filter { word in
                    slot.accepts(word) && !used.contains(word.id)
                }
                let rotated = eligible.isEmpty ? nil : eligible[abs(seed) % eligible.count]
                if let rotated { fills[slot.id] = rotated; used.insert(rotated.id); count += 1 }
                else if let fallback = glossary["original/\(slot.fallback)"] { fills[slot.id] = fallback; used.insert(fallback.id) }
                else { throw ContentError.invalid }
            }
            let sentences = renderFrench(scene: scene, fills: fills, verbs: curriculum.verbs, using: tokens)
            let reading = Reading(sceneID: scene.id, title: scene.title, level: scene.level,
                                  sentences: sentences, learnerCount: count)
            if French.normalize(reading.plain) != excluding { choices.append((reading, scene, fills)) }
        }
        guard !choices.isEmpty else { throw ReadingError.noAlternative }
        let maxCount = choices.map { $0.reading.learnerCount }.max() ?? 0
        let ranked = choices.filter { $0.reading.learnerCount == maxCount }
        let winner = ranked[abs(seed) % ranked.count]
        var reading = winner.reading
        if winner.fills.values.allSatisfy({ glossary[$0.id] == $0 }),
           let translations = curriculum.dailyReadingTranslations?.render(scene: winner.scene, fills: winner.fills) {
            reading.translationSnapshot = .translated(translations)
        } else {
            reading.translationSnapshot = .unavailable
        }
        return reading
    }

    static func translations(for reading: Reading, curriculum: Curriculum) -> [Translation]? {
        if let snapshot = reading.translationSnapshot {
            guard case .translated(let translations) = snapshot else { return nil }
            return DailyReadingTranslations.isComplete(translations, sentenceCount: reading.sentences.count) ? translations : nil
        }
        guard let catalog = curriculum.dailyReadingTranslations,
              let scene = curriculum.scenes.first(where: { $0.id == reading.sceneID }),
              scene.title.utf8.elementsEqual(reading.title.utf8), scene.level == reading.level,
              scene.sentences.count == reading.sentences.count,
              let tokens = try? sourceTokens() else { return nil }
        let glossary = Dictionary(uniqueKeysWithValues: curriculum.words.map { ($0.id, $0) })
        var fills: [String: Word] = [:]
        for (template, saved) in zip(scene.sentences, reading.sentences) {
            let slots = slotIDs(in: template, using: tokens)
            let links = ReadingText(sentences: [saved]).links
            guard slots.count == links.count else { return nil }
            for (id, link) in zip(slots, links) {
                guard let slot = scene.slots.first(where: { $0.id == id }), let word = glossary[link.wordID],
                      slot.accepts(word) || word.id == "original/\(slot.fallback)" else { return nil }
                if let existing = fills[id], existing.id != word.id { return nil }
                fills[id] = word
            }
        }
        guard fills.count == scene.slots.count else { return nil }
        // Use the recovered IDs only if the authored renderer reproduces the saved marked-up French byte for byte.
        let expected = renderFrench(scene: scene, fills: fills, verbs: curriculum.verbs, using: tokens)
        guard zip(expected, reading.sentences).allSatisfy({ $0.0.utf8.elementsEqual($0.1.utf8) }) else { return nil }
        return catalog.render(scene: scene, fills: fills)
    }

    static func sourceTokens() throws -> NSRegularExpression {
        try NSRegularExpression(pattern: #"\{(\^?)([A-Z0-9]+)(?:\.(def|indef|part|poss3|bare)|\?([^|}]+)\|([^}]+))?\}"#)
    }

    static func slotIDs(in sentence: String, using tokens: NSRegularExpression) -> [String] {
        tokens.matches(in: sentence, range: NSRange(sentence.startIndex..., in: sentence)).compactMap { match in
            Range(match.range(at: 2), in: sentence).map { String(sentence[$0]) }
        }
    }

    private static func renderFrench(scene: Scene, fills: [String: Word], verbs: [Verb], using tokens: NSRegularExpression) -> [String] {
        scene.sentences.map { sentence in
            var result = sentence
            for match in tokens.matches(in: sentence, range: NSRange(sentence.startIndex..., in: sentence)).reversed() {
                func group(_ index: Int) -> String {
                    guard let range = Range(match.range(at: index), in: sentence) else { return "" }
                    return String(sentence[range])
                }
                let id = group(2)
                guard let word = fills[id], let slot = scene.slots.first(where: { $0.id == id }),
                      let range = Range(match.range, in: result) else { continue }
                var text: String
                if !group(4).isEmpty { text = word.gender == "f" ? group(5) : group(4) }
                else if slot.pos == "noun" { text = noun(word, form: group(3)) }
                else if slot.pos == "adj" {
                    let gender = fills[slot.agree ?? ""]?.gender ?? slot.agree ?? "m"
                    text = gender == "f" ? (word.feminine ?? word.fr) : word.fr
                } else {
                    text = verbs.first { $0.id == word.verb }?.present[slot.person ?? 2] ?? word.fr
                }
                if group(1) == "^", let first = text.first { text = String(first).uppercased() + text.dropFirst() }
                result.replaceSubrange(range, with: "[[\(text)|\(word.id)]]")
            }
            return result
        }
    }

    static func noun(_ word: Word, form: String) -> String {
        let elides = word.article == "l'"
        let feminine = word.gender == "f"
        switch form {
        case "def": return elides ? "l’\(word.fr)" : "\(feminine ? "la" : "le") \(word.fr)"
        case "indef": return "\(feminine ? "une" : "un") \(word.fr)"
        case "part": return elides ? "de l’\(word.fr)" : "\(feminine ? "de la" : "du") \(word.fr)"
        case "poss3": return "\(feminine && !elides ? "sa" : "son") \(word.fr)"
        default: return word.fr
        }
    }
}
enum ReadingError: LocalizedError {
    case noAlternative
    var errorDescription: String? { "No genuinely different reading is available at this level." }
}
