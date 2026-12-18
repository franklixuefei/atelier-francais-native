import AtelierSpeech
import Foundation
import os

struct ReadableStudyExport: Sendable {
    final class ProfileFence: Sendable {
        private let invalidated = OSAllocatedUnfairLock(initialState: false)

        func invalidate() { invalidated.withLock { $0 = true } }

        func check() throws {
            if invalidated.withLock({ $0 }) { throw CancellationError() }
        }
    }

    struct Prepared: Sendable {
        fileprivate let data: Data
        fileprivate let fence: ProfileFence

        func contents() throws -> Data {
            try fence.check()
            return data
        }
    }

    let replica: Replica
    let legacyPaths: [LearningPath]
    let officialPaths: [LearningPath]
    let verbs: [Verb]
    let officialPathKey: String
    let usesAppleCourseRecord: Bool
    let exportedAt: Date
    let fence: ProfileFence

    func prepare() throws -> Prepared {
        try checkCurrent()
        let report = try makeReport()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(report)
        try checkCurrent()
        return Prepared(data: data, fence: fence)
    }

    private func checkCurrent() throws {
        try Task.checkCancellation()
        try fence.check()
    }

    // The exported types contain learner-facing values only, never persisted entities or entry metadata.
    private struct Report: Encodable {
        let format = "atelier-readable-study"
        let formatVersion = 1
        let exportedAt: Date
        let preferences: Preferences
        let savedWords: [WordSummary]
        let assignments: [Assignment]
        let vocabularyMistakes: [WordCheck]
    }

    private struct Preferences: Encodable {
        let interfaceLanguage: String
        let appearance: String
        let studyPath: Translation?
        let dailyVocabularyGoal: Int
        let dailyConjugationGoal: Int
        let playbackSpeed: Double
    }

    private struct WordSummary: Encodable {
        let french: String
        let meaning: Translation

        init(_ word: Word) {
            french = word.prompt
            meaning = word.meaning
        }
    }

    private struct WordCheck: Encodable {
        let word: WordSummary
        let enteredAnswer: String?
        let chosenMeaning: Translation?
        let expectedFrench: String
        let correct: Bool

        init(_ answer: DrillAnswer) throws {
            guard let word = answer.word else { throw ContentError.invalid }
            self.word = WordSummary(word)
            enteredAnswer = answer.chosenMeaning == nil ? answer.given : nil
            chosenMeaning = answer.chosenMeaning
            expectedFrench = answer.expected
            correct = answer.correct
        }
    }

    private struct VerbCheck: Encodable {
        let verb: String
        let subject: String
        let enteredAnswer: String?
        let expectedFrench: String
        let enteredAnswerCorrect: Bool?
        let recordedOutcomes: [String]
    }

    private enum DrillKind: String, CaseIterable {
        case recall, dictation, sprint, wordSprint = "sprint-choice"

        var title: String {
            switch self {
            case .recall: "Text recall"
            case .dictation: "Dictation"
            case .sprint: "Earlier typed sprint"
            case .wordSprint: "Word sprint"
            }
        }
    }

    private struct Drill: Encodable {
        let activity: String
        let questionCount: Int
        let checkedCount: Int
        let correctCount: Int
        let checkedAnswers: [WordCheck]
    }

    private struct Assignment: Encodable {
        let date: String
        let path: Translation?
        let lesson: String
        let level: String
        let vocabularyGoal: Int
        let conjugationGoal: Int
        let assignedWordCount: Int
        let reviewedWords: [WordSummary]
        let assignedVerbFormCount: Int
        let checkedVerbForms: [VerbCheck]
        let lessonTextOutcomes: [String]
        let dailyReadingMarkedRead: Bool?
        let vocabularyDrills: [Drill]
    }

    private func makeReport() throws -> Report {
        let epoch = try StudyResetPolicy.epoch(in: replica)
        guard epoch == "initial" || UUID(uuidString: epoch)?.uuidString == epoch else { throw ContentError.invalid }
        let study = "study/\(epoch)"
        let active = replica.entries.values.filter { $0.key.hasPrefix(study + "/") && $0.value != nil }
        let pathEntries = replica.entries.values.filter { $0.key.hasPrefix("course/path/") && $0.value != nil }
        let imported: [LearningPath] = try pathEntries.map { try value($0.key) }
        var paths = Dictionary((officialPaths + legacyPaths + imported).map { ($0.id, $0.label) },
                               uniquingKeysWith: { first, _ in first })
        paths["companion"] = Translation(en: "你好法语 companion", zh: "你好法语伴学")
        let builtinPathIDs = Set((officialPaths + legacyPaths).map(\.id))
        let preferred: String? = try replica.get(officialPathKey)
        let local: String = try replica.get("pref/path") ?? "original/a1"
        let shared: String? = try replica.get(CloudProjection.applePathPreference)
        let pathID = if let preferred, officialPaths.contains(where: { $0.id == preferred }) { preferred }
            else if usesAppleCourseRecord, builtinPathIDs.contains(local), let shared { shared }
            else { local }
        let language: String = try replica.get("pref/language") ?? "system"
        let appearance: String = try replica.get("pref/theme") ?? "system"
        let speed: Double = try replica.get("pref/rate") ?? 1.0
        guard ["system", "en", "zh"].contains(language), ["system", "light", "dark"].contains(appearance),
              PronunciationSpeed(rawValue: speed) != nil else { throw ContentError.invalid }
        let preferences = Preferences(interfaceLanguage: language, appearance: appearance, studyPath: paths[pathID],
            dailyVocabularyGoal: try goal(.vocabulary), dailyConjugationGoal: try goal(.conjugation), playbackSpeed: speed)

        let saved: [Word] = try replica.entries.values.filter { $0.key.hasPrefix("saved/") && $0.value != nil }
            .map { try value($0.key) }
        let plans: [DayPlan] = try active.filter { $0.key.hasPrefix(study + "/plan/") }.compactMap { entry in
            let plan: DayPlan = try value(entry.key)
            guard entry.key == "\(study)/plan/\(plan.id)", !plan.id.isEmpty, !plan.id.contains("/"),
                  plan.date.range(of: #"^[0-9]{4}-[0-9]{2}-[0-9]{2}$"#, options: .regularExpression) != nil,
                  DailyGoal.isValid(plan.vocabGoal), DailyGoal.isValid(plan.verbGoal) else { throw ContentError.invalid }
            if try replica.get(PlanMarker.retired.key(study, plan.id), as: Bool.self) == true { return nil }
            return try PlanMarker.hasExtraWords(in: replica, study: study, planID: plan.id) ? plan.extendingVocabulary() : plan
        }
        let drills = byPlan(active, prefix: study + "/drill/")
        let activities = byPlan(active, prefix: study + "/apple-activity/")
        let assignments = try plans.sorted { ($0.date, $0.lesson.title, $0.id) < ($1.date, $1.lesson.title, $1.id) }.map {
            try checkCurrent()
            return try assignment($0, study: study, path: paths[$0.pathID], drillEntries: drills[$0.id] ?? [],
                                  activityEntries: activities[$0.id] ?? [])
        }
        let mistakes = try active.filter { $0.key.hasPrefix(study + "/mistake/") }.sorted {
            $0.stamp == $1.stamp ? $0.key < $1.key : $0.stamp < $1.stamp
        }.map { try WordCheck(value($0.key)) }
        return Report(exportedAt: exportedAt, preferences: preferences,
            savedWords: saved.sorted { ($0.prompt, $0.id) < ($1.prompt, $1.id) }.map(WordSummary.init),
            assignments: assignments, vocabularyMistakes: mistakes)
    }

    private func assignment(_ plan: DayPlan, study: String, path: Translation?, drillEntries: [Entry],
                            activityEntries: [Entry]) throws -> Assignment {
        let work = "\(study)/work/\(plan.id)/"
        let reviewed = try plan.words.filter { try replica.get(work + "vocab/" + $0.id, as: Bool.self) == true }
        let activityReplica = Replica(entries: Dictionary(uniqueKeysWithValues: activityEntries.map { ($0.key, $0) }))
        let heads = try CloudProjection.AppleActivityRecord.heads(
            CloudProjection.appleActivities(for: plan.id, study: study, in: activityReplica))
        let outcomes = Dictionary(grouping: heads, by: \.activity.item).mapValues { Set($0.map(\.activity.positive)) }
        func recorded(_ item: CloudProjection.AppleActivity.Item, fallback: Bool?, positive: String, negative: String) -> [String] {
            let values = outcomes[item] ?? Set([fallback].compactMap { $0 })
            return [true, false].filter(values.contains).map { $0 ? positive : negative }
        }
        let forms: [VerbCheck] = try plan.prompts.compactMap { prompt in
            let answer: DrillAnswer? = try replica.get(work + "verbs/" + prompt.id)
            let results = recorded(.verb(prompt.id), fallback: answer?.correct, positive: "correct", negative: "incorrect")
            guard !results.isEmpty else { return nil }
            guard let person = Verb.Person(rawValue: prompt.person),
                  let verb = verbs.first(where: { $0.id == prompt.verbID }),
                  verb.present.indices.contains(prompt.person) else { throw ContentError.invalid }
            let entered = answer.flatMap { $0.given.isEmpty ? nil : $0.given }
            return VerbCheck(verb: verb.infinitive, subject: person.frenchSubject, enteredAnswer: entered,
                expectedFrench: answer?.expected ?? verb.spoken(prompt.person),
                enteredAnswerCorrect: entered == nil ? nil : answer?.correct, recordedOutcomes: results)
        }
        let textRead: Bool? = try replica.get(work + "text/")
        let readingRead: Bool? = try replica.get(work + "reading/")
        let drills: [Drill] = try DrillKind.allCases.compactMap { kind in
            let key = "\(study)/drill/\(plan.id)/\(kind.rawValue)"
            let prefix = key + "/answer/"
            let entries = drillEntries.filter { $0.key.hasPrefix(prefix) }
            guard !entries.isEmpty else { return nil }
            let deck: [Word] = try replica.get(key + "/deck") ?? plan.words
            let checked = try entries.map { entry in
                let suffix = entry.key.dropFirst(prefix.count)
                guard let index = Int(suffix), String(index) == suffix, deck.indices.contains(index) else { throw ContentError.invalid }
                let answer: DrillAnswer = try value(entry.key)
                guard answer.word?.id == deck[index].id else { throw ContentError.invalid }
                return (index, try WordCheck(answer))
            }.sorted { $0.0 < $1.0 }.map(\.1)
            return Drill(activity: kind.title, questionCount: deck.count, checkedCount: checked.count,
                         correctCount: checked.filter(\.correct).count, checkedAnswers: checked)
        }
        return Assignment(date: plan.date, path: path, lesson: plan.lesson.title, level: plan.lesson.level,
            vocabularyGoal: plan.vocabGoal, conjugationGoal: plan.verbGoal, assignedWordCount: plan.words.count,
            reviewedWords: reviewed.map(WordSummary.init), assignedVerbFormCount: plan.prompts.count,
            checkedVerbForms: forms, lessonTextOutcomes: recorded(.lessonText, fallback: textRead,
                positive: "markedRead", negative: "markUndone"), dailyReadingMarkedRead: readingRead, vocabularyDrills: drills)
    }

    private func byPlan(_ entries: [Entry], prefix: String) -> [String: [Entry]] {
        Dictionary(grouping: entries.filter { $0.key.hasPrefix(prefix) }) {
            String($0.key.dropFirst(prefix.count).prefix { $0 != "/" })
        }
    }

    private func value<T: Decodable>(_ key: String) throws -> T {
        guard let value: T = try replica.get(key) else { throw ContentError.invalid }
        return value
    }

    private func goal(_ goal: DailyGoal) throws -> Int {
        let target: Int = try replica.get(goal.rawValue) ?? goal.defaultValue
        guard DailyGoal.isValid(target) else { throw ContentError.invalid }
        return target
    }
}
