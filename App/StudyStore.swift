import Combine
import CryptoKit
import Foundation
import AtelierSpeech

@MainActor
final class StudyStore: ObservableObject {
    @Published private(set) var curriculum: Curriculum?
    @Published private(set) var replica = Replica()
    @Published private(set) var plan: DayPlan?
    @Published private(set) var scope = "guest"
    @Published var error: String?
    @Published var syncMessage = "Local study · not synced"
    @Published var syncing = false
    @Published private(set) var localVoiceID = ""
    private(set) var generation = UUID()
    private var writable = false
    let device: String
    private let directory: URL
    private let defaults: UserDefaults
    private let now: () -> Date

    init(directory customDirectory: URL? = nil, defaults: UserDefaults = .standard, now: @escaping () -> Date = Date.init) {
        self.defaults = defaults
        self.now = now
        device = defaults.string(forKey: "replicaDevice") ?? UUID().uuidString
        defaults.set(device, forKey: "replicaDevice")
        directory = customDirectory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AtelierFrancais", isDirectory: true)
        do {
            curriculum = try Curriculum.load()
            try activate("guest")
        } catch { self.error = error.localizedDescription }
    }
    static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    private var file: URL { directory.appendingPathComponent("\(Self.digest(scope)).json") }
    func activate(_ newScope: String) throws {
        generation = UUID()
        writable = false
        plan = nil
        replica = Replica()
        scope = newScope
        localVoiceID = defaults.string(forKey: "voice-\(Self.digest(newScope))") ?? ""
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: file.path) {
            replica = try JSONDecoder().decode(Replica.self, from: Data(contentsOf: file))
            try validate(replica)
        }
        writable = true
        try ensureDay()
    }
    private func validate(_ replica: Replica) throws {
        guard replica.entries.allSatisfy({ $0.key == $0.value.key && $0.value.stamp.counter >= 0 && $0.value.stamp.millis >= 0 && $0.key.utf8.count < 4096 }) else {
            throw ContentError.invalid
        }
        for (key, entry) in replica.entries {
            guard let data = entry.value else { continue }
            _ = try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)
            if key == "pref/language" {
                let value: String? = try replica.get(key)
                guard ["system", "en", "zh"].contains(value ?? "") else { throw ContentError.invalid }
            } else if key == "pref/theme" {
                let value: String? = try replica.get(key)
                guard ["system", "light", "dark"].contains(value ?? "") else { throw ContentError.invalid }
            } else if key == "pref/rate" {
                guard let value: Double = try replica.get(key), PronunciationSpeed(rawValue: value) != nil else { throw ContentError.invalid }
            } else if DailyGoal(rawValue: key) != nil {
                guard let value: Int = try replica.get(key), DailyGoal.isValid(value) else { throw ContentError.invalid }
            } else if key.hasPrefix("saved/") || key.hasPrefix("lookup/") {
                let _: Word? = try replica.get(key)
            } else if key.hasPrefix("companion/") {
                let _: CompanionRecord? = try replica.get(key)
            } else if key.hasPrefix("course/lesson/") {
                let _: Lesson? = try replica.get(key)
            } else if key.hasPrefix("course/path/") {
                let _: LearningPath? = try replica.get(key)
            } else if key.contains("/plan/") {
                guard let plan: DayPlan = try replica.get(key),
                      DailyGoal.isValid(plan.vocabGoal), DailyGoal.isValid(plan.verbGoal) else { throw ContentError.invalid }
            } else if key.contains("/work/") {
                if key.contains("/verbs/draft/") { let _: String? = try replica.get(key) }
                else if key.contains("/verbs/") { let _: DrillAnswer? = try replica.get(key) }
                else { let _: Bool? = try replica.get(key) }
            }
        }
    }
    func read<T: Decodable>(_ key: String, fallback: T) -> T {
        do { return try replica.get(key) ?? fallback }
        catch { self.error = "Stored data could not be read: \(error.localizedDescription)"; return fallback }
    }
    var languagePreference: String { read("pref/language", fallback: "system") }
    var language: String {
        InterfaceLanguage.resolve(preference: languagePreference, preferredLanguages: Bundle.main.preferredLocalizations)
    }
    var theme: String { read("pref/theme", fallback: "system") }
    func goal(_ goal: DailyGoal) -> Int { read(goal.rawValue, fallback: goal.defaultValue) }

    func nextDayTarget(for goal: DailyGoal, comparedTo plan: DayPlan) -> Int? {
        let frozenGoal = goal == .vocabulary ? plan.vocabGoal : plan.verbGoal
        let savedGoal = self.goal(goal)
        return savedGoal == frozenGoal ? nil : savedGoal
    }

    func saveGoals(vocabulary: Int?, conjugation: Int?) throws {
        let currentVocabulary = goal(.vocabulary), currentConjugation = goal(.conjugation)
        try commit {
            if let vocabulary, vocabulary != currentVocabulary {
                try $0.set(DailyGoal.vocabulary.rawValue, vocabulary, device: device)
            }
            if let conjugation, conjugation != currentConjugation {
                try $0.set(DailyGoal.conjugation.rawValue, conjugation, device: device)
            }
        }
    }
    var rate: Double { read("pref/rate", fallback: 1.0) }
    var requestedSpeed: PronunciationSpeed { PronunciationSpeed(rawValue: rate) ?? .normal }
    static let deviceVoicePreview = "Bonjour ! Je suis prêt à apprendre le français."
    func setVoicePreference(_ identifier: String) {
        localVoiceID = identifier
        defaults.set(identifier, forKey: "voice-\(Self.digest(scope))")
    }
    var pathID: String { read("pref/path", fallback: "original/a1") }
    var epoch: String { read("progress/epoch", fallback: "initial") }
    var prefix: String { "study/\(epoch)" }
    func t(_ en: String, _ zh: String) -> String { language == "zh" ? zh : en }
    func commit(_ mutate: (inout Replica) throws -> Void) throws {
        guard writable else { throw StoreError.unwritable }
        var copy = replica
        try mutate(&copy)
        if let plan {
            let changed = copy.entries.values.filter { replica.entries[$0.key] != $0 && $0.value != nil }
            let worked = changed.contains { entry in
                let key = entry.key
                if key.hasPrefix("\(prefix)/work/\(plan.id)/") { return true }
                if key.hasPrefix("\(prefix)/drill/\(plan.id)/") && key.contains("/draft/") {
                    return (try? JSONDecoder().decode(String.self, from: entry.value ?? Data())).map { !$0.isEmpty } == true
                }
                return false
            }
            if worked, (try copy.get("\(prefix)/touched/\(plan.id)", as: Bool.self)) != true {
                try copy.set("\(prefix)/touched/\(plan.id)", true, device: device)
            }
        }
        try validate(copy)
        guard copy.entries != replica.entries else { return }
        try JSONEncoder().encode(copy).write(to: file, options: .atomic)
        replica = copy
        refreshPlan()
    }
    func set<T: Encodable>(_ key: String, _ value: T) {
        do { try commit { try $0.set(key, value, device: device) } }
        catch { self.error = "Could not save: \(error.localizedDescription)" }
    }
    func delete(_ key: String) {
        do { try commit { $0.delete(key, device: device) } }
        catch { self.error = "Could not remove: \(error.localizedDescription)" }
    }
    func merge(_ remote: Replica, expectedGeneration: UUID) throws {
        guard generation == expectedGeneration else { throw StoreError.accountChanged }
        try validate(remote)
        try commit { $0.merge(remote) }
        try ensureDay()
    }
    func loadSyncBase() throws -> Data? {
        let url = directory.appendingPathComponent("base-\(Self.digest(scope)).json")
        return FileManager.default.fileExists(atPath: url.path) ? try Data(contentsOf: url) : nil
    }
    func saveSyncBase(_ data: Data) throws {
        try data.write(to: directory.appendingPathComponent("base-\(Self.digest(scope)).json"), options: .atomic)
    }
    private var studyDate: String { StudyPlanner.dateKey(now()) }
    func refreshPlan() {
        let date = studyDate
        let selected: String = read("\(prefix)/selected/\(date)", fallback: "")
        plan = read("\(prefix)/plan/\(selected)", fallback: Optional<DayPlan>.none)
    }
    var dayPlans: [DayPlan] {
        replica.entries.keys.filter { $0.hasPrefix("\(prefix)/plan/") }
            .compactMap { read($0, fallback: Optional<DayPlan>.none) }
            .sorted { $0.date < $1.date }
    }
    var todayAlternatives: [DayPlan] { dayPlans.filter { $0.date == studyDate } }
    func selectPlan(_ selected: DayPlan) { set("\(prefix)/selected/\(selected.date)", selected.id) }
    func ensureDay(forceNew: Bool = false) throws {
        refreshPlan()
        guard plan == nil, let curriculum else { return }
        let date = studyDate
        if !forceNew, let existing = dayPlans.first(where: { $0.date == date }) {
            selectPlan(existing)
            return
        }
        guard let path = availablePaths.first(where: { $0.id == pathID }) else { throw ContentError.invalid }
        let position: PathPosition? = try replica.get("\(prefix)/position/\(path.id)")
        guard let lessonID = try StudyPlanner.nextLesson(path: path, position: position, date: date) else { return }
        guard let lesson = availableLessons.first(where: { $0.id == lessonID }) else { throw ContentError.invalid }
        let reading = try ReadingEngine.generate(curriculum: curriculum, level: lesson.level,
                                                candidates: readingCandidates, seed: 0)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let snapshot = try encoder.encode(lesson).base64EncodedString()
        let vocabGoal = goal(.vocabulary), verbGoal = goal(.conjugation)
        let id = Self.digest("\(epoch)|\(date)|\(path.id)|\(snapshot)|\(reading.plain)|\(vocabGoal)|\(verbGoal)")
        let newPlan = DayPlan(id: id, date: date, pathID: path.id, lesson: lesson,
                              words: StudyPlanner.words(lesson, count: vocabGoal),
                              prompts: StudyPlanner.prompts(lesson, count: verbGoal),
                              vocabGoal: vocabGoal, verbGoal: verbGoal, reading: reading)
        try commit {
            try $0.set("\(prefix)/plan/\(id)", newPlan, device: device)
            try $0.set("\(prefix)/selected/\(date)", id, device: device)
            try $0.set("\(prefix)/position/\(path.id)", PathPosition(lessonID: lessonID, date: date), device: device)
        }
    }
    func start(path: LearningPath, at lessonID: String? = nil, today: Bool) {
        do {
            let date = studyDate
            if today, (plan != nil && hasWork || dayPlans.contains(where: { $0.date != date })) {
                throw StoreError.dayStarted
            }
            let first = lessonID ?? path.lessons[0]
            try commit {
                try $0.set("pref/path", path.id, device: device)
                try $0.set("\(prefix)/position/\(path.id)", PathPosition(lessonID: first, date: nil), device: device)
                if today {
                    if let plan, plan.pathID != path.id {
                        try $0.set("\(prefix)/position/\(plan.pathID)", PathPosition(lessonID: plan.lesson.id, date: nil), device: device)
                    }
                    $0.delete("\(prefix)/selected/\(date)", device: device)
                }
            }
            if today { try ensureDay(forceNew: true) }
        } catch { self.error = error.localizedDescription }
    }
    func workKey(_ activity: Activity, item: String = "") -> String {
        "\(prefix)/work/\(plan?.id ?? "none")/\(activity.rawValue)/\(item)"
    }
    func isReviewed(_ word: Word) -> Bool { read(workKey(.vocab, item: word.id), fallback: false) }
    func verbAnswer(_ prompt: VerbPrompt) -> DrillAnswer? { read(workKey(.verbs, item: prompt.id), fallback: Optional<DrillAnswer>.none) }
    func nextWordIndex(in plan: DayPlan) -> Int {
        plan.words.firstIndex { !isReviewed($0) } ?? max(0, plan.words.count - 1)
    }
    func nextVerbIndex(in plan: DayPlan) -> Int {
        plan.prompts.firstIndex { verbAnswer($0) == nil } ?? max(0, plan.prompts.count - 1)
    }
    func completed(_ activity: Activity) -> Bool {
        guard let plan else { return false }
        switch activity {
        case .vocab: return plan.words.allSatisfy(isReviewed)
        case .verbs: return plan.prompts.allSatisfy { verbAnswer($0) != nil }
        case .text, .reading: return read(workKey(activity), fallback: false)
        }
    }
    var hasWork: Bool {
        guard let plan else { return false }
        return read("\(prefix)/touched/\(plan.id)", fallback: false) ||
            plan.words.contains(where: isReviewed) || plan.prompts.contains(where: { verbAnswer($0) != nil }) ||
            completed(.text) || completed(.reading)
    }
    var resume: Activity? {
        guard let plan else { return nil }
        return StudyPlanner.resume(plan: plan, reviewed: Set(plan.words.filter(isReviewed).map(\.id)),
                                   answered: Set(plan.prompts.filter { verbAnswer($0) != nil }.map(\.id)),
                                   textDone: completed(.text), readingDone: completed(.reading),
                                   last: read("\(prefix)/last/\(plan.id)", fallback: Optional<Activity>.none))
    }
    func touch(_ activity: Activity) {
        guard let plan else { return }
        set("\(prefix)/last/\(plan.id)", activity)
    }
    func review(_ word: Word) { set(workKey(.vocab, item: word.id), true) }
    func answer(_ prompt: VerbPrompt, given: String, verb: Verb) {
        guard verbAnswer(prompt) == nil else { return }
        set(workKey(.verbs, item: prompt.id),
            DrillAnswer(given: given, expected: verb.spoken(prompt.person), correct: verb.accepts(given, person: prompt.person), word: nil))
    }
    func checkDrillAnswer(_ word: Word, given: String, sessionKey: String, index: Int) {
        let answerKey = "\(sessionKey)/answer/\(index)"
        guard !given.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        do {
            guard try replica.get(answerKey, as: DrillAnswer.self) == nil else { return }
            let answer = DrillAnswer(given: given, expected: word.prompt,
                                     correct: French.normalize(word.prompt) == French.normalize(given), word: word)
            try commit {
                try $0.set(answerKey, answer, device: device)
                if !answer.correct { try $0.set("\(prefix)/mistake/\(UUID().uuidString)", answer, device: device) }
            }
        } catch { self.error = error.localizedDescription }
    }
    func toggleRead(_ activity: Activity) { set(workKey(activity), !completed(activity)) }
    var savedWords: [Word] {
        replica.entries.keys.filter { $0.hasPrefix("saved/") }.compactMap { read($0, fallback: Optional<Word>.none) }.sorted { $0.fr < $1.fr }
    }
    func isSaved(_ word: Word) -> Bool { replica.entries["saved/\(word.id)"]?.value != nil }
    func save(_ word: Word) { isSaved(word) ? delete("saved/\(word.id)") : set("saved/\(word.id)", word) }
    var readingCandidates: [Word] {
        let studied = dayPlans.flatMap(\.words).filter {
            let id = $0.id
            return replica.entries.keys.contains { $0.hasPrefix("\(prefix)/work/") && $0.hasSuffix("/vocab/\(id)") && replica.entries[$0]?.value != nil }
        }
        let lookup: [Word] = replica.entries.keys.filter { $0.hasPrefix("lookup/") }.compactMap { read($0, fallback: Optional<Word>.none) }
        var seen = Set<String>()
        return (studied + savedWords + lookup).filter { seen.insert($0.id).inserted }
    }
    var reading: Reading? {
        guard let plan else { return nil }
        return read("\(prefix)/reading/\(plan.id)", fallback: plan.reading)
    }
    func switchReading() {
        guard let plan, let curriculum, let current = reading, !completed(.reading) else { return }
        do {
            let seed: Int = read("\(prefix)/readingSeed/\(plan.id)", fallback: 0) + 1
            let next = try ReadingEngine.generate(curriculum: curriculum, level: plan.lesson.level,
                                                 candidates: readingCandidates, seed: seed, excluding: French.normalize(current.plain))
            try commit {
                try $0.set("\(prefix)/reading/\(plan.id)", next, device: device)
                try $0.set("\(prefix)/readingSeed/\(plan.id)", seed, device: device)
            }
        } catch { self.error = error.localizedDescription }
    }
    func resetProgress() {
        set("progress/epoch", UUID().uuidString)
        do { try ensureDay() } catch { self.error = error.localizedDescription }
    }
    var companionRecords: [CompanionRecord] {
        replica.entries.keys.filter { $0.hasPrefix("companion/") }
            .compactMap { read($0, fallback: Optional<CompanionRecord>.none) }.sorted { $0.title < $1.title }
    }
    var availableLessons: [Lesson] {
        let imported: [Lesson] = replica.entries.keys.filter { $0.hasPrefix("course/lesson/") }
            .compactMap { read($0, fallback: Optional<Lesson>.none) }
        let companion = companionRecords.filter { !$0.words.isEmpty }.map { record in
            Lesson(id: "companion/\(record.id)", packId: "companion", revision: 1, level: "A1", number: 1,
                   title: record.title, topic: Translation(en: "Your textbook reference", zh: "你的教材参考"),
                   words: record.words, text: LessonText(title: record.title,
                    paragraphs: [[Example(fr: record.notes, en: "Your notes, not a bundled textbook passage.", zh: "你的笔记，并非应用提供的教材课文。")]]),
                   verbs: ["etre", "avoir"], grammar: [], selfCheck: nil)
        }
        return (curriculum?.lessons ?? []) + imported + companion
    }
    var availablePaths: [LearningPath] {
        let imported: [LearningPath] = replica.entries.keys.filter { $0.hasPrefix("course/path/") }
            .compactMap { read($0, fallback: Optional<LearningPath>.none) }
        let companion = availableLessons.filter { $0.packId == "companion" }.map(\.id)
        return (curriculum?.paths ?? []) + imported + (companion.isEmpty ? [] : [
            LearningPath(id: "companion", label: Translation(en: "你好法语 companion", zh: "你好法语伴学"),
                         summary: Translation(en: "Only the references and words you entered.", zh: "仅包含你添加的参考和词汇。"), lessons: companion)
        ])
    }
}
enum StoreError: LocalizedError {
    case unwritable, accountChanged, dayStarted
    var errorDescription: String? {
        switch self {
        case .unwritable: return "The local study file could not be opened safely. Your existing file has not been overwritten."
        case .accountChanged: return "The account changed during sync. No cross-account data was applied."
        case .dayStarted: return "Today's work has already started. Use this path from the next study day instead."
        }
    }
}
