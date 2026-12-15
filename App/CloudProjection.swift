import Foundation
import AtelierSpeech

// Adapter between the study replica and the private-cloud wire schema.
// Course text, personal material, answer strings and generated readings never cross it.
struct CloudPlan: Codable {
    var id: String
    var date: String
    var pathID: String
    var lessonID: String
    var revision: Int
    var wordIDs: [String]
    var prompts: [VerbPrompt]
    var vocabGoal: Int
    var verbGoal: Int
}
struct CheckedOutcome: Codable { var correct: Bool }
enum CloudProjection {
    static let schema = 3
    static let readableSchemas = [2, schema]
    private static let epochKey = "progress/epoch"
    static let preferences = Set(["pref/language", "pref/theme", DailyGoal.vocabulary.rawValue, DailyGoal.conjugation.rawValue, "pref/path", "pref/rate", epochKey])
    static func export(_ local: Replica, curriculum: Curriculum) throws -> Replica {
        let activeStudyPrefix = try validatedStudyPrefix(in: local)
        var wire = Replica()
        let builtins = Set(curriculum.lessons.map(\.id))
        let paths = Dictionary(uniqueKeysWithValues: curriculum.paths.map { ($0.id, $0) })
        let words = Dictionary(uniqueKeysWithValues: curriculum.words.map { ($0.id, $0) })
        var approvedPlans = Set<String>()
        var approvedPlanDates: [String: String] = [:]
        for entry in local.entries.values where entry.key.contains("/plan/") {
            guard let plan: DayPlan = try local.get(entry.key), builtins.contains(plan.lesson.id), paths[plan.pathID] != nil else { continue }
            guard DailyGoal.isValid(plan.vocabGoal), DailyGoal.isValid(plan.verbGoal) else { throw ContentError.invalid }
            let descriptor = CloudPlan(id: plan.id, date: plan.date, pathID: plan.pathID, lessonID: plan.lesson.id,
                revision: plan.lesson.revision, wordIDs: plan.words.map(\.id), prompts: plan.prompts,
                vocabGoal: plan.vocabGoal, verbGoal: plan.verbGoal)
            wire.entries[entry.key] = try replacing(entry, with: descriptor)
            approvedPlans.insert(plan.id)
            approvedPlanDates[entry.key] = plan.date
        }
        for entry in local.entries.values {
            let key = entry.key
            if let marker = PlanMarker.parse(key) {
                if wire.entries[marker.planKey] != nil {
                    switch marker.kind {
                    case .moreWords, .retired:
                        guard try local.get(key, as: Bool.self) == true else { throw ContentError.invalid }
                    case .replaces:
                        guard let previous: String = try local.get(key), wire.entries["\(marker.study)/plan/\(previous)"] != nil else {
                            throw ContentError.invalid
                        }
                    }
                    wire.entries[key] = entry
                }
            } else if preferences.contains(key) {
                try validatePreference(key, in: local)
                if key == "pref/path", let path: String = try local.get(key), paths[path] == nil { continue }
                wire.entries[key] = entry
            } else if key.hasPrefix("saved/") {
                let id = String(key.dropFirst(6))
                guard words[id] != nil else { continue }
                wire.entries[key] = entry.value == nil ? entry : try replacing(entry, with: id)
            } else if key.hasPrefix("study/") {
                let components = key.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
                guard components.count >= 4 else { continue }
                let category = components[2]
                let planPrefix = "\(components[0])/\(components[1])/plan/"
                if category == "position" {
                    let pathID = components.dropFirst(3).joined(separator: "/")
                    guard let path = paths[pathID] else { continue }
                    try validatePosition(key, in: local, path: path)
                    wire.entries[key] = entry
                } else if category == "selected" {
                    guard let id: String = try local.get(key), approvedPlans.contains(id) else { continue }
                    try validateSelectionDate(components[3], planDate: approvedPlanDates[planPrefix + id])
                    wire.entries[key] = entry
                } else if ["last", "touched"].contains(category), approvedPlans.contains(components[3]) {
                    try validatePlanMetadata(key, category: category, in: local, planExists: wire.entries[planPrefix + components[3]] != nil)
                    wire.entries[key] = entry
                } else if category == "work", components.count >= 6, approvedPlans.contains(components[3]) {
                    let activity = components[4]
                    guard ["verbs", "vocab", "text", "reading"].contains(activity),
                          activity != "verbs" || !components.dropFirst(5).joined(separator: "/").hasPrefix("draft/") else { continue }
                    guard wire.entries[planPrefix + components[3]] != nil else { throw ContentError.invalid }
                    if activity == "verbs" {
                        if entry.value == nil { wire.entries[key] = entry }
                        else if let answer: DrillAnswer = try local.get(key) {
                            wire.entries[key] = try replacing(entry, with: CheckedOutcome(correct: answer.correct))
                        }
                    } else {
                        wire.entries[key] = entry
                    }
                }
            }
        }
        // Validate references against their own epoch even when that epoch will not be sent.
        wire.entries = wire.entries.filter { !$0.key.hasPrefix("study/") || $0.key.hasPrefix(activeStudyPrefix) }
        return wire
    }
    static func receive(_ wire: Replica, curriculum: Curriculum, local: Replica, schemaVersion: Int = schema) throws -> Replica {
        guard readableSchemas.contains(schemaVersion) else { throw ContentError.invalid }
        guard wire.entries.count <= 20_000, wire.entries.allSatisfy({ $0.key == $0.value.key }) else { throw ContentError.invalid }
        _ = try validatedStudyPrefix(in: wire)
        var received = Replica()
        let paths = Dictionary(uniqueKeysWithValues: curriculum.paths.map { ($0.id, $0) })
        let glossary = Dictionary(uniqueKeysWithValues: curriculum.words.map { ($0.id, $0) })
        var plans: [String: DayPlan] = [:]
        for entry in wire.entries.values where entry.key.contains("/plan/") {
            guard let descriptor: CloudPlan = try wire.get(entry.key),
                  let lesson = curriculum.lessons.first(where: { $0.id == descriptor.lessonID && $0.revision == descriptor.revision }),
                  let path = paths[descriptor.pathID],
                  path.lessons.contains(lesson.id), descriptor.id == entry.key.split(separator: "/").last.map(String.init),
                  descriptor.date.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil,
                  DailyGoal.isValid(descriptor.vocabGoal), DailyGoal.isValid(descriptor.verbGoal),
                  descriptor.wordIDs == StudyPlanner.words(lesson, count: descriptor.vocabGoal).map(\.id),
                  descriptor.prompts == StudyPlanner.prompts(lesson, count: descriptor.verbGoal) else { throw ContentError.invalid }
            // Keep the current device's passage and private snapshot when this exact plan is known.
            let existing: DayPlan? = try local.get(entry.key)
            if let existing {
                guard existing.date == descriptor.date, existing.pathID == descriptor.pathID,
                      existing.lesson.id == descriptor.lessonID, existing.lesson.revision == descriptor.revision,
                      existing.words.map(\.id) == descriptor.wordIDs, existing.prompts == descriptor.prompts,
                      existing.vocabGoal == descriptor.vocabGoal, existing.verbGoal == descriptor.verbGoal else {
                    throw ContentError.invalid
                }
            }
            let reading = try existing?.reading ?? ReadingEngine.generate(curriculum: curriculum, level: lesson.level, candidates: [], seed: 0)
            let plan = DayPlan(id: descriptor.id, date: descriptor.date, pathID: descriptor.pathID, lesson: lesson,
                words: try descriptor.wordIDs.map { id in guard let word = glossary[id] else { throw ContentError.invalid }; return word },
                prompts: descriptor.prompts, vocabGoal: descriptor.vocabGoal, verbGoal: descriptor.verbGoal, reading: reading)
            plans[entry.key] = plan
            received.entries[entry.key] = try replacing(entry, with: existing ?? plan)
        }
        // Resolve allowance for appended word IDs before validating their review entries.
        for key in wire.entries.keys {
            guard let marker = PlanMarker.parse(key) else { continue }
            guard schemaVersion == schema, let plan = plans[marker.planKey] else { throw ContentError.invalid }
            switch marker.kind {
            case .retired, .moreWords:
                guard try wire.get(key, as: Bool.self) == true else { throw ContentError.invalid }
            case .replaces:
                guard let previous: String = try wire.get(key), let old = plans["\(marker.study)/plan/\(previous)"],
                      try wire.get(PlanMarker.retired.key(marker.study, previous), as: Bool.self) == true else {
                    throw ContentError.invalid
                }
                try PlanMarker.validateReplacement(old, plan)
            }
        }
        let frozenPlans = plans
        for (key, frozen) in frozenPlans {
            let study = key.split(separator: "/").prefix(2).joined(separator: "/")
            if try PlanMarker.hasExtraWords(in: wire, study: study, planID: frozen.id) {
                plans[key] = frozen.extendingVocabulary()
            }
        }
        for entry in wire.entries.values {
            let key = entry.key
            guard entry.stamp.counter >= 0, entry.stamp.millis >= 0 else { throw ContentError.invalid }
            if PlanMarker.parse(key) != nil {
                received.entries[key] = entry
            } else if preferences.contains(key) {
                try validatePreference(key, in: wire)
                if key == "pref/path", let path: String = try wire.get(key), paths[path] == nil { throw ContentError.invalid }
                received.entries[key] = entry
            } else if key.hasPrefix("saved/") {
                let id = String(key.dropFirst(6))
                guard let word = glossary[id] else { throw ContentError.invalid }
                if entry.value != nil {
                    let payload: String? = try wire.get(key)
                    guard payload == id else { throw ContentError.invalid }
                }
                received.entries[key] = entry.value == nil ? entry : try replacing(entry, with: word)
            } else if key.hasPrefix("study/") {
                let components = key.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
                guard components.count >= 4 else { throw ContentError.invalid }
                let planPrefix = "\(components[0])/\(components[1])/plan/"
                switch components[2] {
                case "plan": continue
                case "position":
                    let pathID = components.dropFirst(3).joined(separator: "/")
                    guard let path = paths[pathID] else { throw ContentError.invalid }
                    try validatePosition(key, in: wire, path: path)
                    received.entries[key] = entry
                case "selected":
                    if let id: String = try wire.get(key) {
                        try validateSelectionDate(components[3], planDate: plans[planPrefix + id]?.date)
                    }
                    received.entries[key] = entry
                case "last", "touched":
                    try validatePlanMetadata(key, category: components[2], in: wire, planExists: plans[planPrefix + components[3]] != nil)
                    received.entries[key] = entry
                case "work":
                    guard components.count >= 6, let plan = plans[planPrefix + components[3]] else { throw ContentError.invalid }
                    let itemID = components.dropFirst(5).joined(separator: "/")
                    if components[4] == "verbs" {
                        guard let prompt = plan.prompts.first(where: { $0.id == itemID }),
                              let verb = curriculum.verbs.first(where: { $0.id == prompt.verbID }) else { throw ContentError.invalid }
                        if let outcome: CheckedOutcome = try wire.get(key) {
                            // New remote outcome supplies no learner answer, only whether it was correct.
                            received.entries[key] = try replacing(entry, with: DrillAnswer(given: "", expected: verb.spoken(prompt.person), correct: outcome.correct, word: nil))
                        } else { received.entries[key] = entry }
                    } else {
                        guard (components[4] == "vocab" && plan.words.contains { $0.id == itemID }) ||
                              (["text", "reading"].contains(components[4]) && itemID.isEmpty) else { throw ContentError.invalid }
                        let _: Bool? = try wire.get(key)
                        received.entries[key] = entry
                    }
                default: throw ContentError.invalid
                }
            } else { throw ContentError.invalid }
        }
        return received
    }

    private static func validatedStudyPrefix(in replica: Replica) throws -> String {
        let initialPrefix = "study/initial/"
        guard let reset = replica.entries[epochKey] else {
            guard !replica.entries.keys.contains(where: { $0.hasPrefix("study/") && !$0.hasPrefix(initialPrefix) })
            else { throw ContentError.invalid }
            return initialPrefix
        }
        // A tombstone is not a legacy absence: if merged, it would reset the active epoch to initial.
        guard reset.key == epochKey, reset.stamp.millis >= 0, reset.stamp.counter >= 0,
              let epoch: String = try replica.get(epochKey), !epoch.isEmpty, epoch.utf8.count < 512,
              epoch != "initial", !epoch.contains("/"),
              epoch.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil
        else { throw ContentError.invalid }
        return "study/\(epoch)/"
    }

    private static func validatePosition(_ key: String, in replica: Replica, path: LearningPath) throws {
        if let position: PathPosition = try replica.get(key), !path.lessons.contains(position.lessonID) {
            throw ContentError.invalid
        }
    }

    private static func validateSelectionDate(_ date: String, planDate: String?) throws {
        guard planDate == date else { throw ContentError.invalid }
    }

    private static func validatePlanMetadata(_ key: String, category: String, in replica: Replica, planExists: Bool) throws {
        guard planExists else { throw ContentError.invalid }
        switch category {
        case "last": let _: Activity? = try replica.get(key)
        case "touched": let _: Bool? = try replica.get(key)
        default: throw ContentError.invalid
        }
    }

    private static func validatePreference(_ key: String, in replica: Replica) throws {
        guard replica.entries[key]?.value != nil else { return }
        switch key {
        case "pref/language":
            guard let value: String = try replica.get(key), ["system", "en", "zh"].contains(value) else { throw ContentError.invalid }
        case "pref/theme":
            guard let value: String = try replica.get(key), ["system", "light", "dark"].contains(value) else { throw ContentError.invalid }
        case DailyGoal.vocabulary.rawValue, DailyGoal.conjugation.rawValue:
            guard let value: Int = try replica.get(key), DailyGoal.isValid(value) else { throw ContentError.invalid }
        case "pref/rate":
            // Changing the preset set requires a compatible change to the schema-2 contract.
            guard let value: Double = try replica.get(key), PronunciationSpeed(rawValue: value) != nil else { throw ContentError.invalid }
        default:
            guard let value: String = try replica.get(key), !value.isEmpty, value.utf8.count < 512 else { throw ContentError.invalid }
        }
    }
    private static func replacing<T: Encodable>(_ entry: Entry, with value: T) throws -> Entry {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return Entry(key: entry.key, stamp: entry.stamp, value: try encoder.encode(value))
    }
}
