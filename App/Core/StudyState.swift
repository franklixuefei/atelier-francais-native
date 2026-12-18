import Foundation
import CryptoKit

// Per-field hybrid logical clocks provide deterministic, commutative merges.
// Deleted values retain their stamps; progress resets use a separate epoch.
struct Stamp: Codable, Comparable, Equatable, Sendable {
    var millis: Int64
    var counter: Int
    var device: String
    static func < (lhs: Stamp, rhs: Stamp) -> Bool {
        if lhs.millis != rhs.millis { return lhs.millis < rhs.millis }
        if lhs.counter != rhs.counter { return lhs.counter < rhs.counter }
        return lhs.device < rhs.device
    }
}
struct Entry: Codable, Equatable, Sendable {
    var key: String
    var stamp: Stamp
    var value: Data?
}
struct Replica: Codable, Sendable {
    var entries: [String: Entry] = [:]
    mutating func merge(_ other: Replica) {
        for entry in other.entries.values { merge(entry) }
    }
    mutating func merge(_ entry: Entry) {
        if let current = entries[entry.key], current.stamp >= entry.stamp { return }
        entries[entry.key] = entry
    }
    func get<T: Decodable>(_ key: String, as type: T.Type = T.self) throws -> T? {
        guard let data = entries[key]?.value else { return nil }
        return try JSONDecoder().decode(type, from: data)
    }
    mutating func set<T: Encodable>(_ key: String, _ value: T, device: String, now: Date = Date()) throws {
        try write(key, data: JSONEncoder().encode(value), device: device, now: now)
    }
    mutating func delete(_ key: String, device: String, now: Date = Date()) {
        write(key, data: nil, device: device, now: now)
    }
    private mutating func write(_ key: String, data: Data?, device: String, now: Date) {
        let latest = entries.values.map(\.stamp).max()
        let wall = Int64(now.timeIntervalSince1970 * 1000)
        let millis = max(wall, latest?.millis ?? 0)
        let counter = latest?.millis == millis ? (latest?.counter ?? 0) + 1 : 0
        entries[key] = Entry(key: key, stamp: Stamp(millis: millis, counter: counter, device: device), value: data)
    }
}
enum Activity: String, Codable, CaseIterable, Identifiable {
    case vocab, text, reading, verbs
    var id: String { rawValue }
}
struct VerbPrompt: Codable, Identifiable, Hashable {
    var verbID: String
    var person: Int
    var id: String { "\(verbID):\(person)" }
}
struct PathPosition: Codable {
    var lessonID: String
    var date: String?
}
enum DailyReadingTranslationSnapshot: Codable, Hashable {
    case translated([Translation])
    case unavailable
}

struct Reading: Codable, Hashable {
    var sceneID: String
    var title: String
    var level: String
    var sentences: [String]
    var learnerCount: Int
    var translationSnapshot: DailyReadingTranslationSnapshot? = nil
    var plain: String {
        sentences.joined(separator: " ").replacingOccurrences(of: #"\[\[([^|]+)\|[^\]]+\]\]"#, with: "$1", options: .regularExpression)
    }
}
struct DayPlan: Codable, Identifiable, Hashable {
    static let appleCourseIDPrefix = "apple-course-"

    var id: String
    var date: String
    var pathID: String
    var lesson: Lesson
    var words: [Word]
    var prompts: [VerbPrompt]
    var vocabGoal: Int
    var verbGoal: Int
    var reading: Reading

    static func replacementID(_ previous: String, vocabulary: Int, conjugation: Int) -> String {
        let prefix = previous.hasPrefix(appleCourseIDPrefix) ? appleCourseIDPrefix : ""
        return prefix + SHA256.hash(data: Data("goals|\(previous)|\(vocabulary)|\(conjugation)".utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    var remainingWords: [Word] {
        let assigned = Set(words.map(\.id))
        return StudyPlanner.words(lesson, count: lesson.words.count).filter { !assigned.contains($0.id) }
    }

    func extendingVocabulary() -> DayPlan {
        var extended = self
        extended.words += remainingWords
        return extended
    }
}

enum PlanMarker: String {
    case moreWords
    case retired
    case replaces

    func key(_ study: String, _ planID: String) -> String { "\(study)/\(rawValue)/\(planID)" }

    static func parse(_ key: String) -> (kind: Self, study: String, planKey: String)? {
        let parts = key.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0] == "study", !parts[1].isEmpty, !parts[3].isEmpty,
              let marker = Self(rawValue: String(parts[2])) else { return nil }
        let study = "\(parts[0])/\(parts[1])"
        return (marker, study, "\(study)/plan/\(parts[3])")
    }

    static func validateReplacement(_ old: DayPlan, _ new: DayPlan) throws {
        guard old.id != new.id, old.date == new.date, old.pathID == new.pathID, old.lesson == new.lesson,
              new.id == DayPlan.replacementID(old.id, vocabulary: new.vocabGoal, conjugation: new.verbGoal) else {
            throw ContentError.invalid
        }
    }

    static func lineage(in state: Replica, study: String, planID: String) throws -> [String] {
        var id = planID
        var seen: Set<String> = []
        var lineage: [String] = []
        while seen.insert(id).inserted {
            lineage.append(id)
            guard let previous: String = try state.get(PlanMarker.replaces.key(study, id)) else { return lineage }
            id = previous
        }
        throw ContentError.invalid
    }

    static func hasExtraWords(in state: Replica, study: String, planID: String) throws -> Bool {
        try lineage(in: state, study: study, planID: planID).contains { id in
            try state.get(PlanMarker.moreWords.key(study, id), as: Bool.self) == true
        }
    }
}

struct LaterWordPractice {
    struct Key: Codable, Hashable {
        let epoch: String
        let date: String
        let pathID: String
        let lessonID: String

        init(epoch: String, plan: DayPlan) {
            self.epoch = epoch
            date = plan.date
            pathID = plan.pathID
            lessonID = plan.lesson.id
        }
    }

    struct Card: Equatable {
        let word: Word
        let lessonTitle: String
    }

    enum Entry {
        case start, resume, review
    }

    struct Position {
        let card: Card
        let number: Int
        let reviewed: Bool
        let previous: Card?
        let next: Card?
    }

    let cards: [Card]
    let reviewed: Set<String>

    var next: Card? { cards.first { !reviewed.contains($0.word.id) } }
    var reviewedCount: Int { cards.filter { reviewed.contains($0.word.id) }.count }

    var entry: Entry? {
        guard !cards.isEmpty else { return nil }
        if next == nil { return .review }
        return reviewedCount == 0 ? .start : .resume
    }

    func position(reviewing wordID: String? = nil) -> Position? {
        let unfinished = cards.firstIndex { !reviewed.contains($0.word.id) }
        guard let lastVisible = unfinished ?? cards.indices.last else { return nil }
        // The first unfinished card is the only unseen card that can be opened.
        let visible = cards.prefix(through: lastVisible)
        let index = wordID.flatMap { id in visible.firstIndex { $0.word.id == id } } ?? unfinished ?? cards.startIndex
        let card = cards[index]
        return Position(card: card, number: index + 1, reviewed: reviewed.contains(card.word.id),
                        previous: index > 0 ? cards[index - 1] : nil,
                        next: index < lastVisible ? cards[index + 1] : nil)
    }

    static func cards(after plan: DayPlan, in path: LearningPath, lessons: [Lesson]) -> [Card] {
        guard path.id == plan.pathID, let current = path.lessons.firstIndex(of: plan.lesson.id) else { return [] }
        let byID = Dictionary(lessons.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let earlier = path.lessons[..<current].compactMap { byID[$0] }.flatMap(\.words) + plan.lesson.words
        func spelling(_ word: Word) -> String {
            word.prompt.precomposedStringWithCanonicalMapping.lowercased().replacingOccurrences(of: "’", with: "'")
        }
        var ids = Set(earlier.map(\.id))
        var spellings = Set(earlier.map(spelling))
        return path.lessons.dropFirst(current + 1).compactMap { byID[$0] }.flatMap { lesson in
            lesson.words.compactMap { word in
                let prompt = spelling(word)
                guard !ids.contains(word.id), !spellings.contains(prompt) else { return nil }
                ids.insert(word.id)
                spellings.insert(prompt)
                return Card(word: word, lessonTitle: lesson.title)
            }
        }
    }
}

struct StudyAssignment: Hashable {
    let generation: UUID
    let planID: String
    let studyPrefix: String

    var drillPrefix: String { "\(studyPrefix)/drill/\(planID)/" }
    func workKey(_ activity: Activity, item: String = "") -> String {
        "\(studyPrefix)/work/\(planID)/\(activity.rawValue)/\(item)"
    }
}

struct DrillAnswer: Codable {
    var given: String
    var expected: String
    var correct: Bool
    var word: Word?
    var chosenMeaning: Translation? = nil
}

struct WordSprintRound: Codable, Equatable {
    static let mode = "sprint-choice"

    struct Choice: Codable, Equatable, Identifiable {
        let id: String
        let meaning: Translation

        init(_ word: Word) {
            id = word.id
            meaning = word.meaning
        }

        func terms(_ language: String) -> Set<String> {
            Set(meaning.text(language).components(separatedBy: CharacterSet(charactersIn: ",;/，、；／"))
                .map(French.fold).filter { !$0.isEmpty })
        }
    }

    let pool: [Choice]
    let questions: [String: [Choice]]

    init<R: RandomNumberGenerator>(words: [Word], pool: [Choice], using generator: inout R) {
        var seen = Set<String>()
        let unique = (words.map(Choice.init) + pool).filter { seen.insert($0.id).inserted }
        self.pool = unique
        questions = Dictionary(uniqueKeysWithValues: words.map { word in
            let answer = Choice(word)
            var choices = [answer]
            var english = answer.terms("en"), chinese = answer.terms("zh")
            for other in unique.shuffled(using: &generator) where other.id != word.id {
                let en = other.terms("en"), zh = other.terms("zh")
                guard !en.isEmpty, !zh.isEmpty, english.isDisjoint(with: en), chinese.isDisjoint(with: zh) else { continue }
                choices.append(other)
                english.formUnion(en)
                chinese.formUnion(zh)
                if choices.count == 4 { break }
            }
            if answer.terms("en").isEmpty || answer.terms("zh").isEmpty { choices = [] }
            return (word.id, choices.shuffled(using: &generator))
        })
    }
}

struct CompanionRecord: Codable, Identifiable {
    var id: String = UUID().uuidString
    var volume: Int
    var lesson: String
    var title: String
    var pages: String
    var notes: String
    var audioURL: String
    var words: [Word]
}

enum DailyGoal: String {
    case vocabulary = "pref/vocabGoal"
    case conjugation = "pref/verbGoal"

    enum InputError: Error, Equatable {
        case notPositiveInteger
        case tooLarge
    }

    var defaultValue: Int { self == .vocabulary ? 8 : 5 }

    static func isValid(_ value: Int) -> Bool { value > 0 }

    static func parse(_ input: String) -> Result<Int, InputError> {
        let digits = input.trimmingCharacters(in: .whitespacesAndNewlines)
        var value = 0
        var overflowed = false
        for scalar in digits.unicodeScalars {
            guard scalar.properties.numericType == .decimal, let digit = scalar.properties.numericValue else {
                return .failure(.notPositiveInteger)
            }
            guard !overflowed else { continue }
            let (place, placeOverflow) = value.multipliedReportingOverflow(by: 10)
            let (next, digitOverflow) = place.addingReportingOverflow(Int(digit))
            overflowed = placeOverflow || digitOverflow
            value = next
        }
        if overflowed { return .failure(.tooLarge) }
        return isValid(value) ? .success(value) : .failure(.notPositiveInteger)
    }
}

enum StudyPlanner {
    static func dateKey(_ date: Date = Date(), calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 2000, parts.month ?? 1, parts.day ?? 1)
    }
    static func nextLesson(path: LearningPath, position: PathPosition?, date: String) throws -> String? {
        guard let position else { return path.lessons.first }
        guard let at = path.lessons.firstIndex(of: position.lessonID) else { throw ContentError.invalid }
        let index = at + ((position.date != nil && position.date! < date) ? 1 : 0)
        return index < path.lessons.count ? path.lessons[index] : nil
    }
    static func words(_ lesson: Lesson, count: Int) -> [Word] {
        var assigned: [Word] = []
        var seen: Set<String> = []
        for word in lesson.words {
            guard assigned.count < count else { break }
            if seen.insert(word.id).inserted { assigned.append(word) }
        }
        return assigned
    }
    static func prompts(_ lesson: Lesson, count: Int) -> [VerbPrompt] {
        var seen: Set<String> = []
        let verbs = lesson.verbs.filter { seen.insert($0).inserted }
        var assigned: [VerbPrompt] = []
        for person in 0..<6 {
            for verb in verbs {
                guard assigned.count < count else { return assigned }
                assigned.append(VerbPrompt(verbID: verb, person: person))
            }
        }
        return assigned
    }
    static func resume(plan: DayPlan, reviewed: Set<String>, answered: Set<String>,
                       textDone: Bool, readingDone: Bool, last: Activity?) -> Activity? {
        let done: [Activity: Bool] = [
            .vocab: plan.words.allSatisfy { reviewed.contains($0.id) },
            .text: textDone, .reading: readingDone,
            .verbs: plan.prompts.allSatisfy { answered.contains($0.id) }
        ]
        if let last, done[last] == false { return last }
        return Activity.allCases.first { done[$0] == false }
    }
}
