import Foundation

// Per-field hybrid logical clocks provide deterministic, commutative merges.
// Deleted values retain their stamps; progress resets use a separate epoch.
struct Stamp: Codable, Comparable, Equatable {
    var millis: Int64
    var counter: Int
    var device: String
    static func < (lhs: Stamp, rhs: Stamp) -> Bool {
        if lhs.millis != rhs.millis { return lhs.millis < rhs.millis }
        if lhs.counter != rhs.counter { return lhs.counter < rhs.counter }
        return lhs.device < rhs.device
    }
}
struct Entry: Codable, Equatable {
    var key: String
    var stamp: Stamp
    var value: Data?
}
struct Replica: Codable {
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
struct Reading: Codable, Hashable {
    var sceneID: String
    var title: String
    var level: String
    var sentences: [String]
    var learnerCount: Int
    var plain: String {
        sentences.joined(separator: " ").replacingOccurrences(of: #"\[\[([^|]+)\|[^\]]+\]\]"#, with: "$1", options: .regularExpression)
    }
}
struct DayPlan: Codable, Identifiable, Hashable {
    var id: String
    var date: String
    var pathID: String
    var lesson: Lesson
    var words: [Word]
    var prompts: [VerbPrompt]
    var vocabGoal: Int
    var verbGoal: Int
    var reading: Reading
}
struct DrillAnswer: Codable {
    var given: String
    var expected: String
    var correct: Bool
    var word: Word?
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

    var defaultValue: Int { self == .vocabulary ? 8 : 5 }

    static func isValid(_ value: Int) -> Bool { value > 0 }

    static func parse(_ input: String) -> Int? {
        let digits = input.trimmingCharacters(in: .whitespacesAndNewlines)
        var value = 0
        for scalar in digits.unicodeScalars {
            guard scalar.properties.numericType == .decimal, let digit = scalar.properties.numericValue else { return nil }
            let (place, placeOverflow) = value.multipliedReportingOverflow(by: 10)
            let (next, digitOverflow) = place.addingReportingOverflow(Int(digit))
            guard !placeOverflow && !digitOverflow else { return nil }
            value = next
        }
        return isValid(value) ? value : nil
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
