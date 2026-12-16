import Foundation

struct DailyReadingTranslations: Sendable {
    enum ValidationError: Error {
        case unalignedCatalog
        case invalidScene(String)
    }

    private struct Entry: Decodable, Sendable {
        let sentences: [Example]
        let phrases: [String: [String: Translation]]

        func matches(_ scene: Scene) -> Bool {
            scene.sentences.count == sentences.count &&
                zip(scene.sentences, sentences).allSatisfy { $0.utf8.elementsEqual($1.fr.utf8) }
        }
    }

    private static let token = #/\{([A-Z0-9]+)(?:\.[a-z]+)?\}/#
    private let entries: [String: Entry]

    init(data: Data, curriculum: Curriculum) throws {
        entries = try JSONDecoder().decode([String: Entry].self, from: data)
        let sceneIDs = Set(curriculum.scenes.map(\.id))
        guard sceneIDs.count == curriculum.scenes.count, Set(entries.keys) == sceneIDs else {
            throw ValidationError.unalignedCatalog
        }
        let frenchTokens = try ReadingEngine.sourceTokens()
        for scene in curriculum.scenes {
            guard let entry = entries[scene.id], entry.matches(scene),
                  Self.validate(entry, scene: scene, words: curriculum.words, frenchTokens: frenchTokens) else {
                throw ValidationError.invalidScene(scene.id)
            }
        }
    }

    private static func validate(_ entry: Entry, scene: Scene, words: [Word], frenchTokens: NSRegularExpression) -> Bool {
        var usedKeys: Set<String> = []
        for sentence in entry.sentences {
            let frenchSlots = Set(ReadingEngine.slotIDs(in: sentence.fr, using: frenchTokens))
            for text in [sentence.en, sentence.zh] {
                let matches = text.matches(of: token)
                guard Set(matches.map { String($0.output.1) }) == frenchSlots,
                      isFinalText(text.replacing(token, with: "_")) else { return false }
                usedKeys.formUnion(matches.map { String($0.output.0.dropFirst().dropLast()) })
            }
        }
        guard Set(entry.phrases.keys) == usedKeys else { return false }
        for (key, phrases) in entry.phrases {
            guard let slot = scene.slots.first(where: { key == $0.id || key.hasPrefix("\($0.id).") }) else { return false }
            let fallback = "original/\(slot.fallback)"
            let supported = Set(words.filter { slot.accepts($0) || $0.id == fallback }.map(\.id))
            guard supported.contains(fallback), Set(phrases.keys) == supported, phrases.values.allSatisfy({
                isFinalText($0.en) && isFinalText($0.zh)
            }) else { return false }
        }
        return true
    }

    private static func isFinalText(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            !text.contains("{") && !text.contains("}") && !text.contains("[[") && !text.contains("]]")
    }

    static func isComplete(_ translations: [Translation], sentenceCount: Int) -> Bool {
        sentenceCount > 0 && translations.count == sentenceCount &&
            translations.allSatisfy { isFinalText($0.en) && isFinalText($0.zh) }
    }

    func render(scene: Scene, fills: [String: Word]) -> [Translation]? {
        guard let entry = entries[scene.id], entry.matches(scene) else { return nil }
        func expand(_ template: String, language: String) -> String? {
            var result = template
            for match in template.matches(of: Self.token).reversed() {
                let key = String(match.output.0.dropFirst().dropLast())
                guard let word = fills[String(match.output.1)], let phrase = entry.phrases[key]?[word.id] else { return nil }
                result.replaceSubrange(match.range, with: language == "zh" ? phrase.zh : phrase.en)
            }
            return Self.isFinalText(result) ? result : nil
        }
        var translations: [Translation] = []
        for sentence in entry.sentences {
            guard let en = expand(sentence.en, language: "en"), let zh = expand(sentence.zh, language: "zh") else { return nil }
            translations.append(Translation(en: en, zh: zh))
        }
        return translations
    }
}
