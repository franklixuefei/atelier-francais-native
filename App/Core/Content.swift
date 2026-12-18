import Foundation
import OSLog

struct Translation: Codable, Hashable, Sendable {
    var en: String
    var zh: String
    func text(_ language: String) -> String {
        (language == "zh" ? zh : en).replacingOccurrences(of: "{", with: "").replacingOccurrences(of: "}", with: "")
    }
}
struct Example: Codable, Hashable, Sendable {
    var fr: String
    var en: String
    var zh: String
    func translation(_ language: String) -> String { language == "zh" ? zh : en }
    var plain: String {
        ReadingText(sentences: [fr]).plain
    }
}
struct Word: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var fr: String
    var pos: String
    var article: String?
    var gender: String?
    var feminine: String?
    var verb: String?
    var meaning: Translation
    var example: Example
    var tags: [String]?
    var prompt: String {
        guard let article else { return fr }
        return article + (article.hasSuffix("'") ? "" : " ") + fr
    }
}
struct LessonText: Codable, Hashable, Sendable {
    var title: String
    var paragraphs: [[Example]]
    var plain: String { paragraphs.map { $0.map(\.plain).joined(separator: " ") }.joined(separator: "\n\n") }
}
struct SelfCheck: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var prompt: Translation
    var model: Example
}
struct Lesson: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var packId: String
    var revision: Int
    var level: String
    var number: Int
    var title: String
    var topic: Translation
    var practises: Translation?
    var words: [Word]
    var text: LessonText
    var verbs: [String]
    var grammar: [String]
    var selfCheck: [SelfCheck]?
}
struct LearningPath: Codable, Identifiable, Sendable {
    var id: String
    var label: Translation
    var summary: Translation?
    var focus: Translation?
    var lessons: [String]
}
struct PackCredit: Codable, Identifiable, Sendable {
    var id: String
    var title: Translation
    var author: String
    var summary: Translation
}
struct Verb: Codable, Identifiable, Sendable {
    var id: String
    var infinitive: String
    var group: Int
    var present: [String]
    var meaning: Translation
    var note: Translation?
    var presentTranslations: [Translation]? = nil

    func presentTranslation(_ person: Int) -> Translation? {
        guard let presentTranslations, presentTranslations.indices.contains(person) else { return nil }
        return presentTranslations[person]
    }

    func subject(_ person: Int) -> String {
        if person == 0, let first = present[person].lowercased().first,
           "aeiouyhàâäéèêëîïôöûùüœæ".contains(first) { return "j’" }
        return ["je", "tu", "il", "nous", "vous", "ils"][person]
    }
    func spoken(_ person: Int) -> String {
        let prefix = subject(person)
        return prefix + (prefix == "j’" ? "" : " ") + present[person]
    }
    func accepts(_ answer: String, person: Int) -> Bool {
        let normalized = French.normalize(answer)
        let options: [String]
        switch person {
        case 0: options = [subject(person)]
        case 2: options = ["il", "elle", "on"]
        case 5: options = ["ils", "elles"]
        default: options = [subject(person)]
        }
        if normalized == French.normalize(present[person]) { return true }
        return options.contains { subject in
            French.normalize(subject + (subject == "j’" ? "" : " ") + present[person]) == normalized
        }
    }
}
struct GrammarNote: Codable, Identifiable, Sendable {
    var id: String
    var group: String
    var level: String
    var title: Translation
    var summary: Translation
    var body: [Translation]
    var examples: [Example]
    var related: [String]
    var lessons: [String]
}
struct GrammarGroup: Codable, Identifiable, Sendable {
    var id: String
    var title: Translation
}
struct SceneSlot: Codable, Sendable {
    var id: String
    var pos: String
    var tags: [String]
    var fallback: String
    var agree: String?
    var person: Int?

    func accepts(_ word: Word) -> Bool {
        word.pos == pos && tags.allSatisfy { word.tags?.contains($0) == true }
    }
}
struct Scene: Codable, Identifiable, Sendable {
    var id: String
    var level: String
    var title: String
    var slots: [SceneSlot]
    var sentences: [String]
}
struct Curriculum: Codable, Sendable {
    var lessons: [Lesson]
    var paths: [LearningPath]
    var packs: [PackCredit]
    var verbs: [Verb]
    var grammar: [GrammarNote]
    var grammarGroups: [GrammarGroup]
    var scenes: [Scene]
    private var pronunciations: [String: VocabularyPronunciation] = [:]
    private(set) var dailyReadingTranslations: DailyReadingTranslations?

    private enum CodingKeys: String, CodingKey {
        case lessons, paths, packs, verbs, grammar, grammarGroups, scenes
    }

    static func load() throws -> Curriculum {
        #if SWIFT_PACKAGE
        let bundle = Bundle.module
        #else
        let bundle = Bundle.main
        #endif
        guard let url = bundle.url(forResource: "course", withExtension: "json") else {
            throw CocoaError(.fileNoSuchFile)
        }
        var result = try JSONDecoder().decode(Curriculum.self, from: Data(contentsOf: url))
        try result.validate(requirePresentTranslations: true)
        let logger = Logger(subsystem: "com.franklixuefei.AtelierFrancais", category: "course")
        if let translationsURL = bundle.url(forResource: "daily-reading-translations", withExtension: "json") {
            do {
                result.dailyReadingTranslations = try DailyReadingTranslations(data: Data(contentsOf: translationsURL), curriculum: result)
            } catch let error as DecodingError {
                logger.error("Bundled daily reading translations could not be decoded: \(error.localizedDescription, privacy: .public)")
            } catch let error as CocoaError {
                logger.error("Bundled daily reading translations could not be loaded: \(error.localizedDescription, privacy: .public)")
            } catch DailyReadingTranslations.ValidationError.unalignedCatalog {
                logger.error("Bundled daily reading translations do not cover the authored scenes.")
            } catch DailyReadingTranslations.ValidationError.invalidScene(let id) {
                logger.error("Bundled daily reading translations do not match scene \(id, privacy: .public).")
            }
        } else {
            logger.error("Bundled daily reading translations are missing.")
        }
        if let pronunciationURL = bundle.url(forResource: "vocabulary-ipa", withExtension: "json") {
            do {
                let entries = try JSONDecoder().decode([VocabularyPronunciation].self, from: Data(contentsOf: pronunciationURL))
                result.pronunciations = VocabularyPronunciation.index(entries, words: result.words)
                if result.pronunciations.count != entries.count {
                    logger.error("Bundled IPA guide contains invalid, duplicate, or stale entries.")
                }
            } catch {
                logger.error("Bundled IPA guide could not be loaded: \(error.localizedDescription, privacy: .public)")
            }
        }
        return result
    }
    func ipa(for word: Word) -> String? {
        guard let pronunciation = pronunciations[word.id], pronunciation.matches(word) else { return nil }
        return pronunciation.ipa
    }
    func validate(requirePresentTranslations: Bool = false) throws {
        let ids = Set(lessons.map(\.id))
        guard ids.count == lessons.count, Set(paths.map(\.id)).count == paths.count,
              paths.allSatisfy({ !$0.lessons.isEmpty && $0.lessons.allSatisfy(ids.contains) }),
              lessons.allSatisfy({ !$0.words.isEmpty && !$0.text.paragraphs.isEmpty }),
              verbs.allSatisfy({ verb in
                  guard verb.present.count == 6 else { return false }
                  guard let translations = verb.presentTranslations else { return !requirePresentTranslations }
                  return translations.count == verb.present.count && translations.allSatisfy {
                      !$0.text("en").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                      !$0.text("zh").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                  }
              }) else {
            throw ContentError.invalid
        }
    }
    var words: [Word] { lessons.flatMap(\.words) }
}

struct VocabularyPronunciation: Decodable, Sendable {
    let id: String
    let prompt: String
    let ipa: String

    func matches(_ word: Word) -> Bool {
        id == word.id && prompt.utf8.elementsEqual(word.prompt.utf8)
    }

    static func index(_ entries: [Self], words: [Word]) -> [String: Self] {
        let wordsByID = Dictionary(grouping: words, by: \.id)
        let entriesByID = Dictionary(grouping: entries, by: \.id)
        var result: [String: Self] = [:]
        for (id, rows) in entriesByID {
            guard rows.count == 1, let matches = wordsByID[id], matches.count == 1 else { continue }
            let entry = rows[0]
            guard entry.matches(matches[0]), entry.ipa.rangeOfCharacter(from: .controlCharacters) == nil,
                  entry.ipa.components(separatedBy: " · ").allSatisfy({ form in
                      let body = form.dropFirst().dropLast()
                      return form.hasPrefix("/") && form.hasSuffix("/") && !body.contains("/") &&
                          body.contains(where: \.isLetter)
                  }) else { continue }
            result[id] = entry
        }
        return result
    }
}

enum ContentError: LocalizedError {
    case invalid
    var errorDescription: String? { "The course data is invalid or incomplete. Restore the bundled course and try again." }
}
enum InterfaceLanguage {
    static func resolve(preference: String, preferredLanguages: [String]) -> String {
        if preference == "en" || preference == "zh" { return preference }
        let matched = Bundle.preferredLocalizations(from: ["en", "zh-Hans"], forPreferences: preferredLanguages).first ?? "en"
        return matched.hasPrefix("zh") ? "zh" : "en"
    }
}
enum French {
    static func normalize(_ value: String) -> String {
        value.precomposedStringWithCanonicalMapping
            .replacingOccurrences(of: "[‘’ʼ`´]", with: "'", options: .regularExpression)
            .replacingOccurrences(of: "[‐‑–—−]", with: "-", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"[.!?。！？,;:，；：]+$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: " ?' ?", with: "'", options: .regularExpression)
            .lowercased(with: Locale(identifier: "fr"))
    }
    static func fold(_ value: String) -> String {
        normalize(value).folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "fr"))
            .replacingOccurrences(of: "œ", with: "oe").replacingOccurrences(of: "æ", with: "ae")
    }
    static func feedback(expected: String, given: String, language: String) -> String {
        if normalize(expected) == normalize(given) { return language == "zh" ? "正确。" : "Correct." }
        if fold(expected) == fold(given) {
            return language == "zh" ? "请注意重音符号。" : "Check the accents."
        }
        return language == "zh" ? "请比较拼写、冠词和省音。" : "Compare the spelling, required article and apostrophes."
    }
}
