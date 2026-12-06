import Foundation

enum ReadingEngine {
    static func generate(curriculum: Curriculum, level: String, candidates: [Word], seed: Int,
                         excluding: String? = nil) throws -> Reading {
        let sceneLevel = level == "B1" ? "A2" : level
        let scenes = curriculum.scenes.filter { $0.level == sceneLevel }
        var choices: [Reading] = []
        let glossary = Dictionary(uniqueKeysWithValues: curriculum.words.map { ($0.id, $0) })
        for scene in scenes {
            var fills: [String: Word] = [:]
            var used = Set<String>()
            var count = 0
            for slot in scene.slots {
                let eligible = candidates.filter { word in
                    word.pos == slot.pos && slot.tags.allSatisfy { word.tags?.contains($0) == true } && !used.contains(word.id)
                }
                let rotated = eligible.isEmpty ? nil : eligible[abs(seed) % eligible.count]
                if let rotated { fills[slot.id] = rotated; used.insert(rotated.id); count += 1 }
                else if let fallback = glossary["original/\(slot.fallback)"] { fills[slot.id] = fallback; used.insert(fallback.id) }
                else { throw ContentError.invalid }
            }
            let regex = try NSRegularExpression(pattern: #"\{(\^?)([A-Z0-9]+)(?:\.(def|indef|part|poss3|bare)|\?([^|}]+)\|([^}]+))?\}"#)
            let sentences = scene.sentences.map { sentence -> String in
                var result = sentence
                for match in regex.matches(in: sentence, range: NSRange(sentence.startIndex..., in: sentence)).reversed() {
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
                        text = curriculum.verbs.first { $0.id == word.verb }?.present[slot.person ?? 2] ?? word.fr
                    }
                    if group(1) == "^", let first = text.first { text = String(first).uppercased() + text.dropFirst() }
                    result.replaceSubrange(range, with: "[[\(text)|\(word.id)]]")
                }
                return result
            }
            let reading = Reading(sceneID: scene.id, title: scene.title, level: scene.level,
                                  sentences: sentences, learnerCount: count)
            if French.normalize(reading.plain) != excluding { choices.append(reading) }
        }
        guard !choices.isEmpty else { throw ReadingError.noAlternative }
        let maxCount = choices.map(\.learnerCount).max() ?? 0
        let ranked = choices.filter { $0.learnerCount == maxCount }
        return ranked[abs(seed) % ranked.count]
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
