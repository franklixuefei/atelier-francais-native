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
    @Published private(set) var offersQuickStart = false
    private(set) var generation = UUID()
    private var writable = false
    let device: String
    private let directory: URL
    private let defaults: UserDefaults
    private let now: () -> Date
    private static let quickStartKey = "quickStartOffered"

    init(directory customDirectory: URL? = nil, defaults: UserDefaults = .standard, now: @escaping () -> Date = Date.init) {
        self.defaults = defaults
        self.now = now
        let priorDevice = defaults.string(forKey: "replicaDevice")
        device = priorDevice ?? UUID().uuidString
        directory = customDirectory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AtelierFrancais", isDirectory: true)
        let guestFileExists = FileManager.default.fileExists(atPath: directory.appendingPathComponent("\(Self.digest("guest")).json").path)
        offersQuickStart = defaults.object(forKey: Self.quickStartKey) as? Bool ?? (priorDevice == nil && !guestFileExists)
        defaults.set(offersQuickStart, forKey: Self.quickStartKey)
        defaults.set(device, forKey: "replicaDevice")
        do {
            curriculum = try Curriculum.load()
            try activate("guest")
        } catch { self.error = error.localizedDescription }
    }
    func dismissQuickStart() {
        guard offersQuickStart else { return }
        defaults.set(false, forKey: Self.quickStartKey)
        offersQuickStart = false
    }

    static func needsQuickStartVoiceSetup(_ availability: DeviceVoiceAvailability) -> Bool {
        availability == .noFrenchVoices
    }

    static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    private var file: URL { directory.appendingPathComponent("\(Self.digest(scope)).json") }
    private static let cloudGenerationKey = "local/cloudGeneration"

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
            if let marker = PlanMarker.parse(key) {
                guard let plan: DayPlan = try replica.get(marker.planKey) else { throw ContentError.invalid }
                switch marker.kind {
                case .moreWords, .retired:
                    guard try replica.get(key, as: Bool.self) == true else { throw ContentError.invalid }
                case .replaces:
                    guard let previous: String = try replica.get(key),
                          let old: DayPlan = try replica.get("\(marker.study)/plan/\(previous)"),
                          try replica.get(PlanMarker.retired.key(marker.study, previous), as: Bool.self) == true else {
                        throw ContentError.invalid
                    }
                    try PlanMarker.validateReplacement(old, plan)
                    _ = try PlanMarker.hasExtraWords(in: replica, study: marker.study, planID: plan.id)
                }
                continue
            }
            guard let data = entry.value else { continue }
            _ = try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)
            if key == Self.cloudGenerationKey {
                guard try replica.get(key, as: UUID.self) != nil else { throw ContentError.invalid }
            } else if key == "pref/language" {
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

    enum GoalTiming: Equatable {
        case today, nextStudyDay, todayWithExtraVocabulary
    }

    @discardableResult
    func saveGoals(vocabulary: Int?, conjugation: Int?) throws -> GoalTiming? {
        let currentVocabulary = goal(.vocabulary), currentConjugation = goal(.conjugation)
        let vocabGoal = vocabulary ?? currentVocabulary, verbGoal = conjugation ?? currentConjugation
        guard DailyGoal.isValid(vocabGoal), DailyGoal.isValid(verbGoal) else { throw ContentError.invalid }
        guard vocabGoal != currentVocabulary || verbGoal != currentConjugation else { return nil }
        let current = plan
        let appliesToday = current?.date == studyDate && !hasWork
        try commit { state in
            if vocabGoal != currentVocabulary {
                try state.set(DailyGoal.vocabulary.rawValue, vocabGoal, device: device)
            }
            if verbGoal != currentConjugation {
                try state.set(DailyGoal.conjugation.rawValue, verbGoal, device: device)
            }
            if let current, appliesToday,
               current.vocabGoal != vocabGoal || current.verbGoal != verbGoal {
                try replaceUntouchedPlan(current, vocabulary: vocabGoal, conjugation: verbGoal, in: &state)
            }
        }
        guard appliesToday else { return .nextStudyDay }
        if vocabGoal != currentVocabulary, let plan,
           plan.words.count > StudyPlanner.words(plan.lesson, count: vocabGoal).count {
            return .todayWithExtraVocabulary
        }
        return .today
    }

    private func replaceUntouchedPlan(_ current: DayPlan, vocabulary: Int, conjugation: Int, in state: inout Replica) throws {
        var replacement = current
        // Include the previous identity so restoring earlier goals can't recreate a retired queue.
        replacement.id = DayPlan.replacementID(current.id, vocabulary: vocabulary, conjugation: conjugation)
        replacement.vocabGoal = vocabulary
        replacement.verbGoal = conjugation
        replacement.words = StudyPlanner.words(current.lesson, count: vocabulary)
        replacement.prompts = StudyPlanner.prompts(current.lesson, count: conjugation)
        try state.set("\(prefix)/plan/\(replacement.id)", replacement, device: device)
        try state.set(PlanMarker.retired.key(prefix, current.id), true, device: device)
        try state.set("\(prefix)/selected/\(current.date)", replacement.id, device: device)
        try state.set(PlanMarker.replaces.key(prefix, replacement.id), current.id, device: device)
        // Browsing and choosing a passage carry no answers, so preserve them for the same lesson.
        for path in ["last", "reading", "readingSeed"] {
            copyPlanEntry("\(prefix)/\(path)/\(current.id)", to: "\(prefix)/\(path)/\(replacement.id)", in: &state)
        }

        for activity in [Activity.text, .reading] {
            copyPlanEntry("\(prefix)/reader/\(current.id)/\(activity.rawValue)",
                          to: "\(prefix)/reader/\(replacement.id)/\(activity.rawValue)", in: &state)
        }
    }

    private func copyPlanEntry(_ source: String, to destination: String, in state: inout Replica) {
        guard let entry = state.entries[source] else { return }
        state.entries[destination] = Entry(key: destination, stamp: entry.stamp, value: entry.value)
    }

    func learnMoreToday(in assignment: StudyAssignment) {
        guard isCurrent(assignment), plan?.remainingWords.isEmpty == false else { return }
        set(PlanMarker.moreWords.key(prefix, assignment.planID), true)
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
        var recordedWork = false
        if let plan {
            recordedWork = copy.entries.values.contains {
                replica.entries[$0.key] != $0 && recordsWork($0, in: plan, study: prefix)
            }
            if recordedWork, (try copy.get("\(prefix)/touched/\(plan.id)", as: Bool.self)) != true {
                try copy.set("\(prefix)/touched/\(plan.id)", true, device: device)
            }
        }
        try validate(copy)
        guard copy.entries != replica.entries else { return }
        let previousEpoch = epoch
        let displayedDate = plan?.date
        try JSONEncoder().encode(copy).write(to: file, options: .atomic)
        replica = copy
        if recordedWork, scope == "guest" { dismissQuickStart() }
        // Keep edits on the visible day until ensureDay advances it; never retain a reset epoch.
        refreshPlan(for: previousEpoch == epoch ? displayedDate ?? studyDate : studyDate)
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
        // Keep local, started work open while receiving an offline alternative or retirement.
        let currentAssignment = assignment
        let date = plan?.date ?? studyDate
        let preserveLocal = currentAssignment != nil && hasWork
        try commit { state in
            state.merge(remote)
            // This pointer stays local to the profile. A merged selection can't move an open, started lesson.
            if preserveLocal, let currentAssignment {
                let epoch: String = try state.get("progress/epoch") ?? "initial"
                let key = "\(currentAssignment.studyPrefix)/localSelection/\(date)"
                if currentAssignment.studyPrefix == "study/\(epoch)",
                   let selected: String = try state.get("\(currentAssignment.studyPrefix)/selected/\(date)"),
                   selected != currentAssignment.planID,
                   try state.get(key, as: String.self) != currentAssignment.planID {
                    try state.set(key, currentAssignment.planID, device: device)
                }
            }
        }
        try ensureDay()
    }
    func loadSyncBase(for target: String? = nil) throws -> Data? {
        try readProfileFile(directory.appendingPathComponent("base-\(Self.digest(target ?? scope)).json"))
    }
    func saveSyncBase(_ data: Data) throws {
        try data.write(to: directory.appendingPathComponent("base-\(Self.digest(scope)).json"), options: .atomic)
    }

    func cloudGeneration(for target: String? = nil) throws -> UUID? {
        guard let target, target != scope else { return try replica.get(Self.cloudGenerationKey) }
        let url = directory.appendingPathComponent("\(Self.digest(target)).json")
        guard let data = try readProfileFile(url) else { return nil }
        return try JSONDecoder().decode(Replica.self, from: data).get(Self.cloudGenerationKey)
    }

    func adoptCloudProfile(_ cloud: Replica, generation cloudGeneration: UUID) throws {
        guard scope != "guest" else { throw StoreError.accountChanged }
        let hash = Self.digest(scope)
        try removeProfileFile(directory.appendingPathComponent("base-\(hash).json"))
        defaults.removeObject(forKey: "voice-\(hash)")
        localVoiceID = ""
        try commit { state in
            state = cloud
            try state.set(Self.cloudGenerationKey, cloudGeneration, device: device)
        }
        generation = UUID()
        try ensureDay()
    }

    func rememberVerifiedProfile(scope: String, appleID: String) {
        let scopes = verifiedProfiles(appleID: appleID).filter { $0 != scope } + [scope]
        defaults.set(scopes, forKey: verifiedProfilesKey(appleID))
    }

    func verifiedProfiles(appleID: String) -> [String] {
        defaults.stringArray(forKey: verifiedProfilesKey(appleID)) ?? []
    }

    func forgetVerifiedProfile(scope: String, appleID: String) {
        let key = verifiedProfilesKey(appleID)
        let remaining = verifiedProfiles(appleID: appleID).filter { $0 != scope }
        if remaining.isEmpty { defaults.removeObject(forKey: key) }
        else { defaults.set(remaining, forKey: key) }
    }

    private func verifiedProfilesKey(_ appleID: String) -> String { "verified-profiles-\(Self.digest(appleID))" }

    func pendingDeletion(for scope: String) throws -> PrivateDeletionIntent? {
        guard let data = try readProfileFile(deletionFile(for: scope)) else { return nil }
        return try JSONDecoder().decode(PrivateDeletionIntent.self, from: data)
    }

    func saveDeletion(_ intent: PrivateDeletionIntent, for scope: String) throws {
        try JSONEncoder().encode(intent).write(to: deletionFile(for: scope), options: .atomic)
    }

    func clearDeletion(for scope: String) throws {
        try removeProfileFile(deletionFile(for: scope))
    }

    func purgeCloudProfile(_ target: String) throws {
        try validateCloudScope(target)
        if scope == target { try activate("guest") }
        let hash = Self.digest(target)
        try removeProfileFile(directory.appendingPathComponent("\(hash).json"))
        try removeProfileFile(directory.appendingPathComponent("base-\(hash).json"))
        defaults.removeObject(forKey: "voice-\(hash)")
    }

    private func deletionFile(for scope: String) throws -> URL {
        try validateCloudScope(scope)
        return directory.appendingPathComponent("delete-\(Self.digest(scope)).json")
    }

    private func validateCloudScope(_ scope: String) throws {
        let hexadecimal = "0123456789abcdef".utf8
        guard scope.utf8.count == 64, scope.utf8.allSatisfy(hexadecimal.contains) else { throw StoreError.accountChanged }
    }

    private func readProfileFile(_ url: URL) throws -> Data? {
        do { return try Data(contentsOf: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return nil }
    }

    private func removeProfileFile(_ url: URL) throws {
        do {
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw StoreError.unwritable
            }
            try FileManager.default.removeItem(at: url)
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return
        }
    }
    private var studyDate: String { StudyPlanner.dateKey(now()) }
    private func refreshPlan(for date: String) {
        let retainedID: String? = read("\(prefix)/localSelection/\(date)", fallback: nil)
        if let retainedID,
           let current: DayPlan = read("\(prefix)/plan/\(retainedID)", fallback: Optional<DayPlan>.none),
           current.date == date, hasRecordedWork(in: current) {
            plan = withExtraWords(current)
            return
        }
        let selected: String = read("\(prefix)/selected/\(date)", fallback: "")
        if let frozen: DayPlan = read("\(prefix)/plan/\(selected)", fallback: Optional<DayPlan>.none), frozen.date == date {
            if isRetired(selected) {
                plan = alternatives(on: date).first { !isRetired($0.id) }
            } else {
                plan = withExtraWords(frozen)
            }
        } else {
            plan = nil
        }
    }
    private func isRetired(_ id: String) -> Bool {
        read(PlanMarker.retired.key(prefix, id), fallback: false)
    }
    private func withExtraWords(_ frozen: DayPlan) -> DayPlan {
        do {
            return try PlanMarker.hasExtraWords(in: replica, study: prefix, planID: frozen.id) ? frozen.extendingVocabulary() : frozen
        } catch {
            self.error = "The study plan could not be loaded: \(error.localizedDescription)"
            return frozen
        }
    }
    var dayPlans: [DayPlan] {
        frozenPlans
            .map(withExtraWords)
            .sorted { ($0.date, $0.id) < ($1.date, $1.id) }
    }
    var todayAlternatives: [DayPlan] { alternatives(on: plan?.date ?? studyDate) }
    private func alternatives(on date: String) -> [DayPlan] {
        return frozenPlans.lazy
            .filter { $0.date == date && (!self.isRetired($0.id) || self.hasRecordedWork(in: $0)) }
            .map(withExtraWords)
            .sorted { $0.id < $1.id }
    }
    private var frozenPlans: [DayPlan] {
        let planPrefix = "\(prefix)/plan/"
        return replica.entries.keys
            .filter { $0.hasPrefix(planPrefix) }
            .compactMap { read($0, fallback: Optional<DayPlan>.none) }
    }
    func selectPlan(_ selected: DayPlan) {
        guard todayAlternatives.contains(where: { $0.id == selected.id }) else { return }
        do {
            try commit {
                let key = "\(prefix)/localSelection/\(selected.date)"
                if isRetired(selected.id) {
                    // Reopening preserved offline work is an explicit, device-local choice.
                    try $0.set(key, selected.id, device: device)
                } else {
                    $0.entries.removeValue(forKey: key)
                    try $0.set("\(prefix)/selected/\(selected.date)", selected.id, device: device)
                }
            }
        } catch { self.error = error.localizedDescription }
    }
    func ensureDay(forceNew: Bool = false) throws {
        let date = studyDate
        refreshPlan(for: date)
        guard plan == nil, let curriculum else { return }
        if !forceNew, let existing = todayAlternatives.first {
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
        var id = Self.digest("\(epoch)|\(date)|\(path.id)|\(snapshot)|\(reading.plain)|\(vocabGoal)|\(verbGoal)")
        while isRetired(id) { id = Self.digest("retired|\(id)") }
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
    var assignment: StudyAssignment? {
        plan.map { StudyAssignment(generation: generation, planID: $0.id, studyPrefix: prefix) }
    }
    func isCurrent(_ assignment: StudyAssignment) -> Bool {
        self.assignment == assignment
    }
    func workKey(_ activity: Activity, item: String = "") -> String {
        assignment?.workKey(activity, item: item) ?? "\(prefix)/work/none/\(activity.rawValue)/\(item)"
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
        return hasRecordedWork(in: plan)
    }

    private func hasRecordedWork(in plan: DayPlan) -> Bool {
        read("\(prefix)/touched/\(plan.id)", fallback: false) ||
            replica.entries.values.contains { recordsWork($0, in: plan, study: prefix) }
    }

    private func recordsWork(_ entry: Entry, in plan: DayPlan, study: String) -> Bool {
        guard let data = entry.value else { return false }
        let key = entry.key
        let work = "\(study)/work/\(plan.id)/"
        let drill = "\(study)/drill/\(plan.id)/"
        if key.hasPrefix(work), !key.hasPrefix(work + "verbs/draft/") { return true }
        if key.hasPrefix(drill), key.contains("/answer/") { return true }
        if key.hasPrefix(work + "verbs/draft/") || (key.hasPrefix(drill) && key.contains("/draft/")) ||
            (key.hasPrefix("\(study)/reader/\(plan.id)/text/self/")) {
            return (try? JSONDecoder().decode(String.self, from: data))?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        }
        return false
    }
    var resume: Activity? {
        guard let plan else { return nil }
        return StudyPlanner.resume(plan: plan, reviewed: Set(plan.words.filter(isReviewed).map(\.id)),
                                   answered: Set(plan.prompts.filter { verbAnswer($0) != nil }.map(\.id)),
                                   textDone: completed(.text), readingDone: completed(.reading),
                                   last: read("\(prefix)/last/\(plan.id)", fallback: Optional<Activity>.none))
    }
    func touch(_ activity: Activity, in context: StudyAssignment? = nil) {
        guard let context = context ?? assignment, isCurrent(context) else { return }
        set("\(prefix)/last/\(context.planID)", activity)
    }
    func review(_ word: Word, in context: StudyAssignment? = nil) {
        guard let context = context ?? assignment, isCurrent(context),
              plan?.words.contains(word) == true else { return }
        set(context.workKey(.vocab, item: word.id), true)
    }
    func draftVerbAnswer(_ given: String, for prompt: VerbPrompt, in assignment: StudyAssignment) {
        guard isCurrent(assignment), plan?.prompts.contains(prompt) == true,
              verbAnswer(prompt) == nil else { return }
        let key = assignment.workKey(.verbs, item: "draft/\(prompt.id)")
        let draft: String? = read(key, fallback: nil)
        if (draft ?? "") != given { set(key, given) }
    }
    func answer(_ prompt: VerbPrompt, given: String, verb: Verb, in context: StudyAssignment? = nil) {
        guard let context = context ?? assignment, isCurrent(context), plan?.prompts.contains(prompt) == true,
              prompt.verbID == verb.id, verbAnswer(prompt) == nil else { return }
        set(workKey(.verbs, item: prompt.id),
            DrillAnswer(given: given, expected: verb.spoken(prompt.person), correct: verb.accepts(given, person: prompt.person), word: nil))
    }
    func checkDrillAnswer(_ word: Word, given: String, sessionKey: String, index: Int, in context: StudyAssignment? = nil) {
        if let context, !isCurrent(context) || !sessionKey.hasPrefix(context.drillPrefix) { return }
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
    func toggleRead(_ activity: Activity, in context: StudyAssignment? = nil) {
        guard let context = context ?? assignment, isCurrent(context),
              activity == .text || activity == .reading else { return }
        set(context.workKey(activity), !completed(activity))
    }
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
    func switchReading(in context: StudyAssignment? = nil) {
        guard let context = context ?? assignment, isCurrent(context),
              let plan, let curriculum, let current = reading, !completed(.reading) else { return }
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
