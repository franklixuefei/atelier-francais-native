import Combine
import CryptoKit
import Foundation
import AtelierCloud
import AtelierSpeech

@MainActor
final class StudyStore: ObservableObject {
    @Published private(set) var curriculum: Curriculum?
    private(set) var bundledCourses: BundledCourseCatalog?
    @Published private(set) var replica = Replica()
    @Published private(set) var plan: DayPlan?
    @Published private(set) var scope = "guest"
    @Published var error: String?
    @Published var syncMessage = "Local study · not synced"
    @Published var syncing = false
    @Published private(set) var localVoiceID = ""
    @Published private(set) var offersQuickStart = false
    @Published private var laterWordReviews: [LaterWordPractice.Key: Set<String>] = [:]
    @Published private var laterPracticeReadError: Error?
    @Published private(set) var recentSearches: [String] = []
    @Published private(set) var recentSearchesUnavailable = false
    private var readableExportFence = ReadableStudyExport.ProfileFence()
    private(set) var generation = UUID() {
        didSet {
            readableExportFence.invalidate()
            readableExportFence = ReadableStudyExport.ProfileFence()
        }
    }
    private(set) var editGeneration = UUID()
    private var writable = false
    let device: String
    private let directory: URL
    private let defaults: UserDefaults
    private let now: () -> Date
    private let onProfileChange: @MainActor () -> Void
    private static let quickStartKey = "quickStartOffered"
    private static let officialPathKey = "pref/officialPath"
    private static let appleCourseProfileKey = "apple-course/observed"
    nonisolated private static let appleRejoinHoldKey = "apple-sync/held-after-pause"
    nonisolated private static let transitionBaseKey = "apple-sync/reset-base"
    nonisolated private static let localResetKey = "apple-sync/local-reset"
    nonisolated private static let relaunchProfileKey = "apple-sync/relaunch-profile"

    var syncRelaunchDirectory: URL { directory }

    func backupReplica(_ snapshot: Replica) -> Replica {
        var copy = snapshot
        copy.entries.removeValue(forKey: Self.relaunchProfileKey)
        copy.entries.removeValue(forKey: Self.offlineCopyKey)
        return copy
    }

    func readableStudyExport(expectedGeneration: UUID) throws -> ReadableStudyExport {
        guard expectedGeneration == generation else { throw CancellationError() }
        guard writable, let curriculum else { throw StoreError.unwritable }
        let appleCourseProfile = try replica.get(Self.appleCourseProfileKey, as: Bool.self)
        return ReadableStudyExport(replica: replica, legacyPaths: curriculum.paths,
            officialPaths: bundledCourses?.paths ?? [], verbs: curriculum.verbs, officialPathKey: Self.officialPathKey,
            usesAppleCourseRecord: scope != "guest" && appleCourseProfile == true, exportedAt: now(), fence: readableExportFence)
    }

    func markSyncRelaunchProfile() throws -> UUID {
        guard scope != "guest" else { throw StoreError.accountChanged }
        let profile = UUID()
        try commit { try $0.set(Self.relaunchProfileKey, profile, device: device) }
        return profile
    }

    struct RelaunchProfile: Equatable, Sendable {
        let replica: Replica
        let base: Data

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.replica.entries == rhs.replica.entries && lhs.base == rhs.base
        }
    }

    func readSyncRelaunchProfile(_ id: String, consent: SyncRelaunchConsent) -> Task<RelaunchProfile, any Error> {
        let directory = directory
        return SyncRelaunchConsentStore.submit { try Self.readRelaunchSnapshot(id: id, consent: consent, in: directory) }
    }

    nonisolated private static func readRelaunchSnapshot(id: String, consent: SyncRelaunchConsent,
                                                         in directory: URL) throws -> RelaunchProfile {
        guard id.hasPrefix("icloud-member-v1/") else { throw SyncRelaunchConsentStore.Failure.invalidGrant }
        let journal = lifecycleJournalURL(accountScope: consent.membership.scopeID, in: directory)
        guard try readLifecycleJournal(at: journal) == nil else { throw SyncRelaunchConsentStore.Failure.invalidGrant }
        let digest = Self.digest(id)
        let profileFile = directory.appendingPathComponent("\(digest).json")
        let snapshot = try JSONDecoder().decode(Replica.self, from: Data(contentsOf: profileFile))
        try validate(snapshot)
        guard try snapshot.get(Self.relaunchProfileKey, as: UUID.self) == consent.profile,
              try StudyResetPolicy.epoch(in: snapshot) == consent.epoch,
              try snapshot.get(Self.localResetKey, as: LocalStudyReset.self) == nil else {
            throw SyncRelaunchConsentStore.Failure.invalidGrant
        }
        _ = try appleRejoinHold(in: snapshot, scope: id, epoch: consent.epoch)
        let reset = try StudyResetStateFile(url: directory.appendingPathComponent("reset-\(digest).json")).load()
        let applied = try StudyResetPolicy.receipt(in: snapshot)
        guard reset.attemptedReset.map({ $0 == applied }) != false, reset.awaitingChoice.map({ $0 == applied }) != false,
              try EarlierShareEvidenceFile(root: directory, name: Self.digest(id + "/" + consent.epoch)).load() == nil else {
            throw SyncRelaunchConsentStore.Failure.invalidGrant
        }
        let base = try snapshot.get(Self.transitionBaseKey, as: Data.self) ??
            Data(contentsOf: directory.appendingPathComponent("base-\(digest).json"))
        return RelaunchProfile(replica: snapshot, base: base)
    }

    func activateSyncRelaunchProfile(_ id: String, verified: RelaunchProfile) throws {
        guard scope == "guest" else { throw StoreError.accountChanged }
        generation = UUID()
        onProfileChange()
        try activate(id, initialOfficialPath: nil, existingReplica: verified.replica)
    }

    struct PreviousProgress: Identifiable, Equatable, Sendable {
        let id: String
        let date: String
        let lesson: String
        let path: Translation?
        let wordReviews: Int
        let hasOfflineCopy: Bool
        fileprivate let files: [String?]
    }

    nonisolated private static let offlineScopePrefix = "icloud-local-copy-v1/"
    nonisolated private static let offlineCopyKey = "local-study/source"
    var isPreviousProgressCopy: Bool { scope.hasPrefix(Self.offlineScopePrefix) }

    nonisolated private static func offlineRoot(in directory: URL) -> URL {
        directory.appendingPathComponent("EarlierStudyCopies", isDirectory: true)
    }

    nonisolated private static func offlineFolder(_ scope: String, in directory: URL) -> URL {
        offlineRoot(in: directory).appendingPathComponent(digest(scope), isDirectory: true)
    }

    nonisolated private static func profileFile(_ scope: String, in directory: URL) -> URL {
        if scope.hasPrefix(offlineScopePrefix) { return offlineFolder(scope, in: directory).appendingPathComponent("study.json") }
        return directory.appendingPathComponent("\(digest(scope)).json")
    }

    nonisolated private static func practiceFile(_ scope: String, in directory: URL) -> URL {
        if scope.hasPrefix(offlineScopePrefix) { return offlineFolder(scope, in: directory).appendingPathComponent("word-practice.json") }
        return directory.appendingPathComponent("\(digest(scope))-word-practice.json")
    }

    func canLeaveForPreviousProgress(accountScope: String) throws -> Bool {
        guard try loadLifecycleJournal(accountScope: accountScope) == nil else { return false }
        guard scope.hasPrefix("icloud-member-v1/") else { return true }
        return try loadStudyResetState() == StudyResetState() && earlierShareEvidence.load() == nil
    }

    func reviewPreviousProgress(accountScope: String, curriculum: Curriculum, apple: CloudProjection.AppleCatalog) async throws -> [PreviousProgress] {
        let directory = directory, current = scope
        return try await Task.detached(priority: .userInitiated) {
            try Self.previousProgressFiles(in: directory, accountScope: accountScope, excluding: current,
                                           curriculum: curriculum, apple: apple)
        }.value
    }

    nonisolated private static func previousProgressFiles(in directory: URL, accountScope: String, excluding current: String,
                                                          curriculum: Curriculum, apple: CloudProjection.AppleCatalog) throws -> [PreviousProgress] {
        let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        return urls.compactMap { url -> PreviousProgress? in
            let name = url.lastPathComponent
            guard name.hasPrefix("base-"), url.pathExtension == "json",
                  name.count == 74 else { return nil }
            let id = String(name.dropFirst(5).dropLast(5))
            guard id.allSatisfy("0123456789abcdef".contains) else { return nil }
            do {
                let source = try previousProgressSource(id, in: directory, accountScope: accountScope, curriculum: curriculum, apple: apple)
                guard (source.choice.hasOfflineCopy || source.original != current),
                      offlineScopePrefix + id != current else { return nil }
                return source.choice
            } catch {
                // Individual files may be unverified, private to another account, or damaged. Never list them.
                return nil
            }
        }.sorted { ($0.date, $0.id) > ($1.date, $1.id) }
    }

    private struct PreviousProgressSource {
        let choice: PreviousProgress
        let original: String
        let snapshot: Replica
        let practice: Data?
        let sourceEpoch: String
    }

    private struct OfflineCopyOrigin: Codable, Equatable {
        let token: UUID
        let accountScope: String
        let source: String
        let epoch: String
    }

    nonisolated private static func previousFileBytes(_ url: URL) throws -> Data? {
        do {
            let details = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard details.isRegularFile == true, details.isSymbolicLink == false,
                  let size = details.fileSize, size > 0, size <= 32 * 1_024 * 1_024 else { throw ContentError.invalid }
            return try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return nil }
    }

    nonisolated private static func previousProgressSource(_ id: String, in directory: URL, accountScope: String,
                                                           curriculum: Curriculum, apple: CloudProjection.AppleCatalog) throws -> PreviousProgressSource {
        guard try readLifecycleJournal(at: lifecycleJournalURL(accountScope: accountScope, in: directory)) == nil,
              let baseBytes = try previousFileBytes(directory.appendingPathComponent("base-\(id).json"))
        else { throw ContentError.invalid }
        let record = try JSONDecoder().decode(SyncBase.self, from: baseBytes).record()
        guard record.revision.scopeID == accountScope, record.revision.key == "learner", record.revision.identity != nil,
              record.hasBoundLearnerVersion, let version = record.recordVersion, let generation = record.generation
        else { throw ContentError.invalid }
        let original = AccountController.profileID(scopeID: accountScope, key: record.revision.key, version: version, generation: generation)
        guard digest(original) == id, let bytes = try previousFileBytes(profileFile(original, in: directory)),
              try StudyResetStateFile(url: directory.appendingPathComponent("reset-\(id).json")).load() == StudyResetState()
        else { throw ContentError.invalid }
        let local = try JSONDecoder().decode(Replica.self, from: bytes)
        try validate(local)
        let epoch = try StudyResetPolicy.epoch(in: local)
        guard local.entries[transitionBaseKey] == nil,
              try EarlierShareEvidenceFile(root: directory, name: digest(original + "/" + epoch)).load() == nil
        else { throw ContentError.invalid }

        let copy = offlineScopePrefix + id
        let folder = offlineFolder(copy, in: directory)
        let copyBytes = try previousFileBytes(profileFile(copy, in: directory))
        let sealBytes = try previousFileBytes(folder.appendingPathComponent("source.json"))
        var snapshot: Replica
        let sourceEpoch: String
        if let copyBytes, let sealBytes {
            let origin = try JSONDecoder().decode(OfflineCopyOrigin.self, from: sealBytes)
            snapshot = try JSONDecoder().decode(Replica.self, from: copyBytes)
            try validate(snapshot)
            guard origin.accountScope == accountScope, origin.source == original,
                  origin.epoch == "initial" || UUID(uuidString: origin.epoch)?.uuidString == origin.epoch,
                  try snapshot.get(offlineCopyKey, as: OfflineCopyOrigin.self) == origin,
                  try EarlierShareEvidenceFile(root: directory, name: digest(original + "/" + origin.epoch)).load() == nil
            else { throw ContentError.invalid }
            // Copies have their own progress period. A later Reset of either profile does not bind it to a new source.
            _ = try CourseRecordPayload.checkedPayload(record, curriculum: curriculum, apple: apple)
            sourceEpoch = origin.epoch
        } else {
            guard copyBytes == nil, sealBytes == nil, !FileManager.default.fileExists(atPath: folder.path),
                  local.entries[localResetKey] == nil else { throw ContentError.invalid }
            let (acknowledged, _) = try CourseRecordPayload.checkedPayload(record, curriculum: curriculum, apple: apple, local: local)
            let active = "study/\(epoch)/"
            let hold = try appleRejoinHold(in: local, scope: original, epoch: epoch)
            let acknowledgedPlans = acknowledged.entries.filter { $0.key.hasPrefix(active + "plan/") }.mapValues(\.stamp)
            // A matching plan stamp binds this original to the verified base or to its exact enrollment hold.
            guard try StudyResetPolicy.epoch(in: acknowledged) == epoch,
                  local.entries.contains(where: { key, entry in
                      key.hasPrefix(active + "plan/") && entry.value != nil &&
                          (acknowledgedPlans[key] == entry.stamp || hold?.stamps[key] == entry.stamp)
                  }) else { throw ContentError.invalid }
            snapshot = local
            sourceEpoch = epoch
        }
        let displayPrefix = "study/\(try StudyResetPolicy.epoch(in: snapshot))"
        snapshot.entries = snapshot.entries.filter { key, _ in
            !key.hasPrefix("apple-sync/") && (!key.hasPrefix("study/") || key.hasPrefix(displayPrefix + "/"))
        }
        guard let plan = try previousSelectedPlan(in: snapshot, study: displayPrefix) else { throw ContentError.invalid }
        let path = try apple.paths[plan.pathID] ?? snapshot.get("course/path/\(plan.pathID)", as: LearningPath.self)
        let wordReviews = try plan.words.filter {
            try snapshot.get("\(displayPrefix)/work/\(plan.id)/vocab/\($0.id)", as: Bool.self) == true
        }.count
        let practice = try previousFileBytes(practiceFile(copyBytes == nil ? original : copy, in: directory))
        if let practice { _ = try JSONDecoder().decode([LaterWordPractice.Key: Set<String>].self, from: practice) }
        return PreviousProgressSource(choice: .init(id: id, date: plan.date, lesson: plan.lesson.title, path: path?.label,
                                                    wordReviews: wordReviews, hasOfflineCopy: copyBytes != nil,
                                                    files: [baseBytes, bytes, copyBytes, sealBytes, practice].map { $0.map(digest) }),
                                      original: original, snapshot: snapshot, practice: practice, sourceEpoch: sourceEpoch)
    }

    nonisolated private static func previousSelectedPlan(in snapshot: Replica, study: String) throws -> DayPlan? {
        let plans: [DayPlan] = try snapshot.entries.keys.filter { $0.hasPrefix(study + "/plan/") }.compactMap { key in
            guard let plan: DayPlan = try snapshot.get(key), key == "\(study)/plan/\(plan.id)" else { return nil }
            return plan
        }
        for date in Set(plans.map(\.date)).sorted(by: >) {
            let alternatives = plans.filter { $0.date == date }
            let active = try alternatives.filter { try snapshot.get(PlanMarker.retired.key(study, $0.id), as: Bool.self) != true }
            func selected(_ key: String) throws -> DayPlan? {
                guard let id: String = try snapshot.get("\(study)/\(key)/\(date)") else { return nil }
                return alternatives.first(where: { $0.id == id })
            }
            func hasStudy(_ plan: DayPlan) throws -> Bool {
                try snapshot.get("\(study)/touched/\(plan.id)", as: Bool.self) == true ||
                    snapshot.entries["\(study)/last/\(plan.id)"]?.value != nil ||
                    snapshot.entries.values.contains { recordsWork($0, in: plan, study: study) }
            }
            let official = try selected("officialSelection")
            let retained = try selected("localSelection")
            let usual = try selected("selected")
            let candidate: DayPlan?
            if let official, BundledCourseCatalog.owns(official.pathID), try active.contains(official) || hasStudy(official) {
                candidate = official
            } else if let retained, try hasStudy(retained) {
                candidate = retained
            } else if let usual, try active.contains(usual) || hasStudy(usual) {
                candidate = usual
            } else {
                candidate = active.count == 1 ? active.first : nil
            }
            if let candidate {
                return try PlanMarker.hasExtraWords(in: snapshot, study: study, planID: candidate.id)
                    ? candidate.extendingVocabulary() : candidate
            }
        }
        return nil
    }

    func openPreviousProgress(_ choice: PreviousProgress, accountScope: String, curriculum: Curriculum,
                              apple: CloudProjection.AppleCatalog) throws {
        let latest = try Self.previousProgressSource(choice.id, in: directory, accountScope: accountScope,
                                                     curriculum: curriculum, apple: apple)
        let target = Self.offlineScopePrefix + choice.id
        guard latest.choice == choice, (choice.hasOfflineCopy || latest.original != scope),
              target != scope else { throw StoreError.accountChanged }
        var snapshot = latest.snapshot
        if !choice.hasOfflineCopy {
            let root = Self.offlineRoot(in: directory)
            let manager = FileManager.default
            try manager.createDirectory(at: root, withIntermediateDirectories: true)
            let staging = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try manager.createDirectory(at: staging, withIntermediateDirectories: false)
            do {
                let origin = OfflineCopyOrigin(token: UUID(), accountScope: accountScope, source: latest.original, epoch: latest.sourceEpoch)
                try snapshot.set(Self.offlineCopyKey, origin, device: device)
                try JSONEncoder().encode(origin).write(to: staging.appendingPathComponent("source.json"), options: .atomic)
                try JSONEncoder().encode(snapshot).write(to: staging.appendingPathComponent("study.json"), options: .atomic)
                if let practice = latest.practice { try practice.write(to: staging.appendingPathComponent("word-practice.json"), options: .atomic) }
                try manager.moveItem(at: staging, to: Self.offlineFolder(target, in: directory))
            } catch {
                if manager.fileExists(atPath: staging.path) { try manager.removeItem(at: staging) }
                throw error
            }
        }
        showPreviousLocalProfile(target, snapshot: snapshot)
    }

    func returnFromPreviousProgressToGuest() throws {
        guard isPreviousProgressCopy, let bytes = try Self.previousFileBytes(Self.profileFile("guest", in: directory))
        else { throw ContentError.invalid }
        let guest = try JSONDecoder().decode(Replica.self, from: bytes)
        try Self.validate(guest)
        showPreviousLocalProfile("guest", snapshot: guest)
    }

    private func showPreviousLocalProfile(_ id: String, snapshot: Replica) {
        generation = UUID()
        onProfileChange()
        error = nil
        installLocalProfile(id, snapshot: snapshot)
        writable = true
        do { try ensureDay() }
        catch {
            self.error = t("The local profile is open, but today’s lesson could not be prepared.",
                           "本地档案已打开，但无法准备今天的课程。")
        }
    }

    init(directory customDirectory: URL? = nil, defaults: UserDefaults = .standard, now: @escaping () -> Date = Date.init,
         onProfileChange: @escaping @MainActor () -> Void = {}) {
        self.defaults = defaults
        self.now = now
        self.onProfileChange = onProfileChange
        let priorDevice = defaults.string(forKey: "replicaDevice")
        device = priorDevice ?? UUID().uuidString
        directory = customDirectory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AtelierFrancais", isDirectory: true)
        let guestFileExists = FileManager.default.fileExists(atPath: directory.appendingPathComponent("\(Self.digest("guest")).json").path)
        offersQuickStart = priorDevice == nil && !guestFileExists &&
            defaults.object(forKey: Self.quickStartKey) == nil
        defaults.set(device, forKey: "replicaDevice")
        do {
            let legacy = try Curriculum.load()
            curriculum = legacy
            do { bundledCourses = try BundledCourseCatalog.load(legacy: legacy) }
            catch { self.error = "Additional bundled courses could not be loaded: \(error.localizedDescription)" }
            try activate("guest", initialOfficialPath: offersQuickStart ? bundledCourses?.defaultPathID : nil)
        } catch { self.error = error.localizedDescription }
    }
    func claimFirstLaunchWelcome() -> Bool {
        guard scope == "guest", curriculum != nil, error == nil, offersQuickStart else { return false }
        dismissQuickStart()
        return true
    }

    private func dismissQuickStart() {
        guard offersQuickStart else { return }
        defaults.set(false, forKey: Self.quickStartKey)
        offersQuickStart = false
    }

    static func needsQuickStartVoiceSetup(_ availability: DeviceVoiceAvailability) -> Bool {
        availability == .noFrenchVoices || availability == .noAutomaticFranceVoice
    }

    nonisolated static func digest(_ value: String) -> String {
        digest(Data(value.utf8))
    }
    nonisolated private static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
    private var file: URL { Self.profileFile(scope, in: directory) }
    private var laterPracticeFile: URL { Self.practiceFile(scope, in: directory) }
    private var searchHistoryDirectory: URL { directory.appendingPathComponent("LocalSearchHistory", isDirectory: true) }
    private var searchHistoryFile: URL { searchHistoryDirectory.appendingPathComponent("\(Self.digest(scope)).json") }
    private static let searchHistoryLimit = 20
    private static let searchTermLimit = 1024
    @discardableResult
    func activate(_ newScope: String, initialEpoch: Entry? = nil) throws -> Entry? {
        generation = UUID()
        // Invalidate the old profile's work before publishing any of the new state.
        onProfileChange()
        return try activate(newScope, initialOfficialPath: nil, initialEpoch: initialEpoch)
    }

    @discardableResult
    private func activate(_ newScope: String, initialOfficialPath: String?, initialEpoch: Entry? = nil,
                          existingReplica: Replica? = nil) throws -> Entry? {
        installLocalProfile(newScope, snapshot: Replica())
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let existing = existingReplica != nil || FileManager.default.fileExists(atPath: file.path)
        if let existingReplica {
            replica = existingReplica
        } else if existing {
            let snapshot = try JSONDecoder().decode(Replica.self, from: Data(contentsOf: file))
            try Self.validate(snapshot)
            replica = snapshot
        }
        writable = true
        if !existing, let initialEpoch {
            guard newScope != "guest", initialEpoch.key == "progress/epoch", let bytes = initialEpoch.value,
                  let id = try? JSONDecoder().decode(String.self, from: bytes), UUID(uuidString: id)?.uuidString == id else {
                writable = false
                throw ContentError.invalid
            }
            try commit { $0.merge(initialEpoch) }
        }
        try ensureDay(initialOfficialPath: existing ? nil : initialOfficialPath)
        return existing ? nil : initialEpoch
    }

    private func installLocalProfile(_ newScope: String, snapshot: Replica) {
        writable = false
        plan = nil
        replica = Replica()
        scope = newScope
        laterWordReviews = [:]
        laterPracticeReadError = nil
        do { laterWordReviews = try loadLaterWordReviews() }
        catch { laterPracticeReadError = error }
        recentSearches = []
        recentSearchesUnavailable = false
        do { recentSearches = try loadSearchHistory() }
        catch { recentSearchesUnavailable = true }
        localVoiceID = defaults.string(forKey: "voice-\(Self.digest(newScope))") ?? ""
        replica = snapshot
    }
    nonisolated private static func validate(_ replica: Replica) throws {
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

    enum GoalTiming: Equatable {
        case today, nextStudyDay, todayWithExtraVocabulary
    }

    @discardableResult
    func saveGoals(vocabulary: Int?, conjugation: Int?, preserveStartedDay: Bool = false) throws -> GoalTiming? {
        let currentVocabulary = goal(.vocabulary), currentConjugation = goal(.conjugation)
        let vocabGoal = vocabulary ?? currentVocabulary, verbGoal = conjugation ?? currentConjugation
        guard DailyGoal.isValid(vocabGoal), DailyGoal.isValid(verbGoal) else { throw ContentError.invalid }
        guard vocabGoal != currentVocabulary || verbGoal != currentConjugation else { return nil }
        let current = plan
        let started = preserveStartedDay ? alternatives(on: studyDate).contains(where: hasRecordedWork) : hasWork
        let appliesToday = current?.date == studyDate && !started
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
        try writeSelection(for: replacement, in: &state)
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

    @discardableResult
    func learnMoreToday(in assignment: StudyAssignment) -> Int? {
        guard isCurrent(assignment), let before = plan, !before.remainingWords.isEmpty,
              set(PlanMarker.moreWords.key(prefix, assignment.planID), true),
              isCurrent(assignment), let after = plan, after.words.count > before.words.count else { return nil }
        return after.words.count - before.words.count
    }

    private func loadLaterWordReviews() throws -> [LaterWordPractice.Key: Set<String>] {
        do {
            return try JSONDecoder().decode([LaterWordPractice.Key: Set<String>].self,
                                            from: Data(contentsOf: laterPracticeFile))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return [:]
        }
    }

    private static func searchIdentity(_ term: String) -> String {
        term.precomposedStringWithCanonicalMapping.lowercased()
    }

    private func loadSearchHistory() throws -> [String] {
        do {
            let data = try Data(contentsOf: searchHistoryFile)
            guard data.count <= Self.searchHistoryLimit * Self.searchTermLimit * 6 + 64 else { throw ContentError.invalid }
            let terms = try JSONDecoder().decode([String].self, from: data)
            guard terms.count <= Self.searchHistoryLimit,
                  terms.allSatisfy({ !$0.isEmpty && $0 == $0.trimmingCharacters(in: .whitespacesAndNewlines)
                      && $0.utf8.count <= Self.searchTermLimit }),
                  Set(terms.map(Self.searchIdentity)).count == terms.count else { throw ContentError.invalid }
            return terms
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
    }

    func rememberSearch(_ query: String, generation: UUID) {
        guard self.generation == generation else { return }
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return }
        guard term.utf8.count <= Self.searchTermLimit else {
            error = t("This search is too long to save in recent searches.", "搜索词过长，无法保存到最近搜索。")
            return
        }
        let identity = Self.searchIdentity(term)
        let updated = [term] + recentSearches.filter { Self.searchIdentity($0) != identity }
        saveSearchHistory(Array(updated.prefix(Self.searchHistoryLimit)), generation: generation)
    }

    func removeRecentSearch(_ term: String, generation: UUID) {
        saveSearchHistory(recentSearches.filter { $0 != term }, generation: generation)
    }

    func clearRecentSearches(expected: [String], generation: UUID) {
        guard self.generation == generation else { return }
        guard expected == recentSearches else {
            error = t("Recent searches have changed. Confirm Clear history again.", "最近搜索已更改。请重新确认清除历史。")
            return
        }
        saveSearchHistory([], generation: generation)
    }

    private func saveSearchHistory(_ updated: [String], generation: UUID) {
        guard self.generation == generation, updated != recentSearches else { return }
        guard writable, !recentSearchesUnavailable else {
            error = t("Recent searches couldn’t be updated. Saved searches were not changed.",
                      "无法更新最近搜索。已保存的搜索未更改。")
            return
        }
        do {
            let onDisk = try loadSearchHistory()
            guard onDisk == recentSearches else {
                recentSearches = onDisk
                error = t("Recent searches changed in another window. Try again.", "最近搜索在另一窗口中已更改。请重试。")
                return
            }
            let historyDirectory = searchHistoryDirectory
            if !FileManager.default.fileExists(atPath: historyDirectory.path) {
                try FileManager.default.createDirectory(at: historyDirectory, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
            }
            var localDirectory = historyDirectory
            var attributes = URLResourceValues()
            attributes.isExcludedFromBackup = true
            try localDirectory.setResourceValues(attributes)
            // This local file is never part of the study replica, exports, or iCloud sync.
            try JSONEncoder().encode(updated).write(to: searchHistoryFile, options: .atomic)
            recentSearches = updated
        } catch {
            self.error = t("Recent searches couldn’t be updated. Saved searches were not changed.",
                           "无法更新最近搜索。已保存的搜索未更改。")
        }
    }

    var laterPracticeUnavailable: String? {
        guard laterPracticeReadError != nil else { return nil }
        return t("Extra practice couldn’t be loaded. Your saved reviews haven’t been changed.",
                 "无法载入额外练习。已保存的复习记录未更改。")
    }

    func laterWordPractice(in assignment: StudyAssignment) -> LaterWordPractice? {
        guard laterPracticeReadError == nil, isCurrent(assignment), let plan, plan.date == studyDate, plan.remainingWords.isEmpty,
              let path = availablePaths.first(where: { $0.id == plan.pathID }) else { return nil }
        let key = LaterWordPractice.Key(epoch: epoch, plan: plan)
        return LaterWordPractice(cards: LaterWordPractice.cards(after: plan, in: path, lessons: availableLessons),
                                 reviewed: laterWordReviews[key, default: []])
    }

    func reviewLaterWord(_ wordID: String, in assignment: StudyAssignment) {
        if let message = laterPracticeUnavailable {
            error = message
            return
        }
        guard writable, let plan, let practice = laterWordPractice(in: assignment), practice.next?.word.id == wordID else {
            error = t("That practice card is no longer current. Return to Today to continue.",
                      "这张练习卡已变更。请返回今日学习继续。")
            return
        }
        do {
            let onDisk = try loadLaterWordReviews()
            guard onDisk == laterWordReviews else { throw ContentError.invalid }
        } catch {
            laterPracticeReadError = error
            self.error = laterPracticeUnavailable
            return
        }
        let key = LaterWordPractice.Key(epoch: epoch, plan: plan)
        var updated = laterWordReviews.filter { $0.key.epoch == key.epoch && $0.key.date == key.date }
        updated[key, default: []].insert(wordID)
        do {
            // Dedicated local file: these reviews do not change the replica or schedule an iCloud write.
            try JSONEncoder().encode(updated).write(to: laterPracticeFile, options: .atomic)
            editGeneration = UUID()
            laterWordReviews = updated
        } catch {
            self.error = t("Extra practice was not saved: \(error.localizedDescription)",
                           "额外练习未保存：\(error.localizedDescription)")
        }
    }
    var rate: Double { read("pref/rate", fallback: 1.0) }
    var requestedSpeed: PronunciationSpeed { PronunciationSpeed(rawValue: rate) ?? .normal }
    static let deviceVoicePreview = "Bonjour ! Je suis prêt à apprendre le français."
    func setVoicePreference(_ identifier: String) {
        localVoiceID = identifier
        defaults.set(identifier, forKey: "voice-\(Self.digest(scope))")
    }
    var pathID: String {
        let official: String? = read(Self.officialPathKey, fallback: nil)
        if let official, bundledCourses?.paths.contains(where: { $0.id == official }) == true {
            return official
        }
        let local = read("pref/path", fallback: "original/a1")
        if usesAppleCourseRecord, isBundledPath(local),
           let shared: String = read(CloudProjection.applePathPreference, fallback: nil) {
            return shared
        }
        return local
    }
    var epoch: String { read("progress/epoch", fallback: "initial") }
    var prefix: String { "study/\(epoch)" }
    func t(_ en: String, _ zh: String) -> String { language == "zh" ? zh : en }
    func commit(invalidateOnEpochChange: Bool = false, _ mutate: (inout Replica) throws -> Void) throws {
        guard writable else { throw StoreError.unwritable }
        var copy = replica
        try mutate(&copy)
        var recordedWork = false
        if let plan {
            recordedWork = copy.entries.values.contains {
                replica.entries[$0.key] != $0 && Self.recordsWork($0, in: plan, study: prefix)
            }
            if recordedWork, (try copy.get("\(prefix)/touched/\(plan.id)", as: Bool.self)) != true {
                try copy.set("\(prefix)/touched/\(plan.id)", true, device: device)
            }
        }
        try Self.validate(copy)
        guard copy.entries != replica.entries else { return }
        let previousEpoch = epoch
        let nextEpoch = try StudyResetPolicy.epoch(in: copy)
        let displayedDate = plan?.date
        try JSONEncoder().encode(copy).write(to: file, options: .atomic)
        editGeneration = UUID()
        if invalidateOnEpochChange, nextEpoch != previousEpoch {
            generation = UUID()
            onProfileChange()
        }
        replica = copy
        if recordedWork, scope == "guest" { dismissQuickStart() }
        // Keep edits on the visible day until ensureDay advances it; never retain a reset epoch.
        refreshPlan(for: previousEpoch == epoch ? displayedDate ?? studyDate : studyDate)
    }
    @discardableResult
    func set<T: Encodable>(_ key: String, _ value: T) -> Bool {
        saveEntry(key, value)
    }

    func setRequestedSpeed(_ speed: PronunciationSpeed) -> Bool {
        saveEntry("pref/rate", speed.rawValue)
    }

    private func saveEntry<T: Encodable>(_ key: String, _ value: T) -> Bool {
        do {
            try commit { try $0.set(key, value, device: device) }
            return true
        } catch {
            self.error = t("Could not save: \(error.localizedDescription)", "无法保存：\(error.localizedDescription)")
            return false
        }
    }
    @discardableResult
    func delete(_ key: String) -> Bool {
        do {
            try commit { $0.delete(key, device: device) }
            return true
        } catch {
            self.error = t("Could not remove: \(error.localizedDescription)", "无法移除：\(error.localizedDescription)")
            return false
        }
    }
    func merge(_ remote: Replica, expectedGeneration: UUID) throws {
        guard generation == expectedGeneration else { throw StoreError.accountChanged }
        try Self.validate(remote)
        // Keep local, started work open while receiving an offline alternative or retirement.
        let currentAssignment = assignment
        let date = plan?.date ?? studyDate
        let preserveLocal = currentAssignment != nil && hasWork &&
            plan.map { !BundledCourseCatalog.owns($0.pathID) } == true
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

    var usesAppleCourseRecord: Bool {
        scope != "guest" && read(Self.appleCourseProfileKey, fallback: false)
    }

    func mergeAppleCourses(_ remote: Replica, expectedGeneration: UUID) throws {
        guard generation == expectedGeneration, scope != "guest" else { throw StoreError.accountChanged }
        try Self.validate(remote)
        let first = !usesAppleCourseRecord
        let date = studyDate
        let epochPrefix = prefix
        let prior = plan?.date == date ? plan : nil
        let explicit: String? = try replica.get("\(epochPrefix)/apple-local-choice/\(date)")
        let priorNext = try dueAppleNextLesson(on: date, in: replica)
        let preserveHere = prior.map { current in
            !isBundledPath(current.pathID) || hasRecordedWork(in: current) ||
            hasOpenedActivity(in: current) ||
            explicit == current.id ||
            replica.entries[PlanMarker.moreWords.key(epochPrefix, current.id)] != nil ||
            replica.entries[PlanMarker.replaces.key(epochPrefix, current.id)] != nil ||
            replica.entries["\(epochPrefix)/reading/\(current.id)"] != nil ||
            replica.entries.keys.contains { $0.hasPrefix("\(epochPrefix)/reader/\(current.id)/") }
        } ?? false
        var adopted = false
        var untouchedWithNext = false
        try commit { state in
            for entry in remote.entries.values where entry.key.hasPrefix("saved/") {
                if state.entries[entry.key] != nil,
                   state.entries["saved-origin/" + entry.key.dropFirst(6)] == nil { throw ContentError.invalid }
            }
            state.merge(remote)
            if first { try state.set(Self.appleCourseProfileKey, true, device: device) }
            guard !preserveHere, isBundledPath(pathID) else { return }
            let next = try dueAppleNextLesson(on: date, in: state)
            let destination: CloudProjection.AppleNextLesson? = try next?.lesson ?? state.get(appliedAppleNextKey(on: date))
            let planPrefix = "\(epochPrefix)/plan/"
            let offers: [DayPlan] = try remote.entries.keys.filter { $0.hasPrefix(planPrefix) }.compactMap { key in
                guard let plan: DayPlan = try state.get(key), plan.date == date,
                      destination.map({ matchesAppleNext($0, plan: plan) }) != false,
                      try state.get(PlanMarker.retired.key(epochPrefix, plan.id), as: Bool.self) != true else { return nil }
                return plan
            }
            if offers.count == 1, let offered = offers.first, offered.id != prior?.id {
                try writeSelection(for: offered, in: &state)
                if let next { try applyAppleNext(next, to: offered, in: &state) }
                let position = "\(epochPrefix)/position/\(offered.pathID)"
                let local: PathPosition? = try state.get(position)
                if local == nil || local?.date.map({ $0 <= date }) == true {
                    try state.set(position, PathPosition(lessonID: offered.lesson.id, date: date), device: device)
                }
                adopted = true
            } else if let next, next != priorNext {
                untouchedWithNext = prior.map { matchesAppleNext(next.lesson, plan: $0) } != true
                if let prior, !untouchedWithNext { try applyAppleNext(next, to: prior, in: &state) }
            }
        }
        if untouchedWithNext || (first && !preserveHere && !adopted) { try ensureDay(forceNew: true) }
        else { try ensureDay() }
    }

    func isBundledPath(_ id: String) -> Bool {
        curriculum?.paths.contains { $0.id == id } == true || bundledCourses?.paths.contains { $0.id == id } == true
    }

    func appleNextLessons(on date: String) throws -> Set<CloudProjection.AppleNextLesson> {
        try Set(CloudProjection.appleNextHeads(on: date, study: prefix, in: replica).values.map(\.destination))
    }

    private struct AppleNextGroup {
        let date: String
        let heads: [String: CloudProjection.AppleNextDecision]
        var distinct: Set<CloudProjection.AppleNextLesson> { Set(heads.values.map(\.destination)) }
        var notBefore: String { heads.values.compactMap(\.notBefore).max() ?? date }
    }

    private struct AppleNextApplication: Equatable {
        let group: String
        let lesson: CloudProjection.AppleNextLesson
    }

    private func matchesAppleNext(_ lesson: CloudProjection.AppleNextLesson, plan: DayPlan) -> Bool {
        plan.pathID == lesson.pathID && plan.lesson.id == lesson.lessonID && plan.lesson.revision == lesson.revision
    }

    private func newestAppleNext(through date: String, in state: Replica) throws -> AppleNextGroup? {
        let nextPrefix = prefix + "/apple-next/"
        let newestDate = state.entries.keys.compactMap { key -> Substring? in
            guard key.hasPrefix(nextPrefix), let target = key.dropFirst(nextPrefix.count).split(separator: "/").first,
                  target <= date else { return nil }
            return target
        }.max()
        guard let newestDate else { return nil }
        let group = String(newestDate)
        let heads = try CloudProjection.appleNextHeads(on: group, study: prefix, in: state)
        guard !heads.isEmpty else { throw ContentError.invalid }
        return AppleNextGroup(date: group, heads: heads)
    }

    private func appleNextApplications(for group: String, in state: Replica) throws -> [CloudProjection.AppleNextLesson] {
        try state.get("\(prefix)/apple-next-applied/\(group)") ?? []
    }

    private func dueAppleNextLesson(on date: String, in state: Replica) throws -> AppleNextApplication? {
        guard let group = try newestAppleNext(through: date, in: state), group.notBefore <= date,
              group.distinct.count == 1, let lesson = group.distinct.first,
              try !appleNextApplications(for: group.date, in: state).contains(lesson) else { return nil }
        // A selected day closes its window on this device. Peer plans alone don't close it.
        // A deliberately rescheduled conflict is instead pending until applied or superseded.
        if group.notBefore == group.date {
            let study = prefix + "/"
            let closed = state.entries.values.contains { entry in
                guard entry.value != nil, entry.key.hasPrefix(study) else { return false }
                let parts = entry.key.dropFirst(study.count).split(separator: "/")
                return parts.count == 2 && ["selected", "officialSelection", "localSelection"].contains(parts[0]) &&
                    parts[1] < date && parts[1] >= group.date
            }
            if closed { return nil }
        }
        return AppleNextApplication(group: group.date, lesson: lesson)
    }

    private func applyAppleNext(_ selection: AppleNextApplication, to plan: DayPlan, in state: inout Replica) throws {
        var applied = try appleNextApplications(for: selection.group, in: state)
        guard !applied.contains(selection.lesson) else { return }
        applied.append(selection.lesson)
        try state.set("\(prefix)/apple-next-applied/\(selection.group)", applied, device: device)
        try state.set(appliedAppleNextKey(on: plan.date), selection.lesson, device: device)
        try writePathPreference(plan.pathID, in: &state, sharing: false)
    }

    private func appliedAppleNextKey(on date: String) -> String { "\(prefix)/apple-next-selection/\(date)" }

    struct AppleNextChoice: Identifiable {
        let id: CloudProjection.AppleNextLesson
        let path: Translation
        let lesson: String
    }

    struct NextLessonContext: Equatable {
        let scope: String
        let generation: UUID
        let epoch: String
        let day: String
    }

    var nextLessonContext: NextLessonContext {
        NextLessonContext(scope: scope, generation: generation, epoch: epoch, day: studyDate)
    }

    struct AppleNextChoices {
        fileprivate let context: NextLessonContext
        fileprivate let date: String
        let observed: [String]
        let options: [AppleNextChoice]
    }

    enum AppleNextChoiceError: Error {
        case resolveFirst, stale, tooManyChoices
    }

    private func nextStudyDate() throws -> String {
        guard let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: now()) else { throw ContentError.invalid }
        return StudyPlanner.dateKey(tomorrow)
    }

    func isNextLessonScheduled(path: LearningPath, lesson: Lesson) throws -> Bool {
        if usesAppleCourseRecord, isBundledPath(path.id) {
            guard isBundledPath(pathID),
                  let choice = try dueAppleNextLesson(on: nextStudyDate(), in: replica)?.lesson,
                  choice.pathID == path.id, choice.lessonID == lesson.id, choice.revision == lesson.revision
            else { return false }
            return try choice.lessonFingerprint == CloudProjection.publicFingerprint(lesson)
        }
        guard pathID == path.id,
              let position: PathPosition = try replica.get("\(prefix)/position/\(path.id)")
        else { return false }
        return position.date == nil && position.lessonID == lesson.id
    }

    func appleNextChoices() throws -> AppleNextChoices? {
        guard usesAppleCourseRecord else { return nil }
        let context = nextLessonContext
        let tomorrow = try nextStudyDate()
        guard let group = try newestAppleNext(through: tomorrow, in: replica) else { return nil }
        let distinct = group.distinct
        if distinct.count == 1, let lesson = distinct.first {
            guard try !appleNextApplications(for: group.date, in: replica).contains(lesson),
                  group.date == tomorrow || group.notBefore > group.date else { return nil }
        }
        let options = try distinct.sorted { ($0.pathID, $0.lessonID) < ($1.pathID, $1.lessonID) }.map { choice in
            guard isBundledPath(choice.pathID),
                  let path = availablePaths.first(where: { $0.id == choice.pathID && $0.lessons.contains(choice.lessonID) }),
                  let lesson = availableLessons.first(where: { $0.id == choice.lessonID && $0.revision == choice.revision }),
                  try CloudProjection.publicFingerprint(lesson) == choice.lessonFingerprint else { throw ContentError.invalid }
            return AppleNextChoice(id: choice, path: path.label, lesson: lesson.title)
        }
        return AppleNextChoices(context: context, date: group.date, observed: group.heads.keys.sorted(), options: options)
    }

    func resolveAppleNextLesson(_ choice: CloudProjection.AppleNextLesson, from selection: AppleNextChoices) throws {
        guard selection.context == nextLessonContext,
              let current = try appleNextChoices(), current.date == selection.date,
              current.observed == selection.observed, current.options.count > 1,
              current.options.contains(where: { $0.id == choice })
        else { throw AppleNextChoiceError.stale }
        let tomorrow = try nextStudyDate()
        try writeAppleNext(choice, on: current.date, superseding: current.observed,
                           notBefore: tomorrow > current.date ? tomorrow : nil)
    }

    private func writeAppleNext(_ choice: CloudProjection.AppleNextLesson, on date: String,
                                superseding observed: [String], notBefore: String? = nil) throws {
        guard observed.count <= CloudProjection.AppleNextDecision.maximumObserved else { throw AppleNextChoiceError.tooManyChoices }
        try commit {
            if !isBundledPath(pathID) { try writePathPreference(choice.pathID, in: &$0, sharing: false) }
            try $0.set("\(prefix)/apple-next/\(date)/\(device)/\(UUID().uuidString)",
                       CloudProjection.AppleNextDecision(destination: choice, supersedes: observed, notBefore: notBefore), device: device)
        }
    }

    func reportAppleNextChoice(_ failure: Error) {
        switch failure {
        case AppleNextChoiceError.resolveFirst:
            error = t("Choose between the conflicting next lessons first.", "请先处理下个学习日的课程冲突。")
        case AppleNextChoiceError.stale:
            error = t("Next lesson choices have changed. Review them and choose again.", "下节课的选项已更改，请查看后重新选择。")
        case AppleNextChoiceError.tooManyChoices:
            error = t("There are too many next lesson choices to resolve together. No choice was changed.",
                      "下节课的选项过多，无法一起处理。选项没有更改。")
        default:
            error = failure.localizedDescription
        }
    }
    func loadSyncBase() throws -> Data? {
        if let transition: Data = try replica.get(Self.transitionBaseKey) { return transition }
        let url = directory.appendingPathComponent("base-\(Self.digest(scope)).json")
        return FileManager.default.fileExists(atPath: url.path) ? try Data(contentsOf: url) : nil
    }
    func saveSyncBase(_ data: Data) throws {
        try data.write(to: directory.appendingPathComponent("base-\(Self.digest(scope)).json"), options: .atomic)
        if replica.entries[Self.transitionBaseKey] != nil {
            try commit { $0.entries.removeValue(forKey: Self.transitionBaseKey) }
        }
    }

    func loadStudyResetState() throws -> StudyResetState {
        let state = try studyResetStateFile.load()
        if let applied = try StudyResetPolicy.receipt(in: replica),
           state.awaitingChoice == applied || state.attemptedReset == applied {
            // The profile and Reset base were committed before its separate decision file was cleared.
            return StudyResetState()
        }
        return state
    }

    func saveStudyResetState(_ state: StudyResetState) throws {
        try studyResetStateFile.save(state)
    }

    var studyResetStateFile: StudyResetStateFile {
        StudyResetStateFile(url: directory.appendingPathComponent("reset-\(Self.digest(scope)).json"))
    }

    func canReturnFromLocalReset(to cloudEpoch: String) throws -> Bool {
        guard let local: LocalStudyReset = try replica.get(Self.localResetKey), scope.hasPrefix("icloud-member-v1/")
        else { return false }
        return local.localEpoch == epoch && local.precedingEpoch == cloudEpoch
    }

    private var localResetArchives: URL {
        directory.appendingPathComponent("offline-reset-archives", isDirectory: true)
            .appendingPathComponent(Self.digest(scope), isDirectory: true)
    }

    var hasLocalResetArchive: Bool { FileManager.default.fileExists(atPath: localResetArchives.path) }

    func latestLocalResetArchive() throws -> Replica? {
        guard hasLocalResetArchive else { return nil }
        let files = try FileManager.default.contentsOfDirectory(at: localResetArchives, includingPropertiesForKeys: nil,
                                                               options: .skipsHiddenFiles)
        guard let newest = files.filter({ $0.pathExtension == "json" }).max(by: { $0.lastPathComponent < $1.lastPathComponent })
        else { return nil }
        let archived = try JSONDecoder().decode(Replica.self, from: Data(contentsOf: newest))
        try Self.validate(archived)
        return archived
    }

    private func archiveLocalResetWork() throws {
        var archive = backupReplica(replica)
        archive.entries.removeValue(forKey: Self.transitionBaseKey)
        var destination = localResetArchives
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var excluded = URLResourceValues()
        excluded.isExcludedFromBackup = true
        try destination.setResourceValues(excluded)
        let date = String(format: "%020lld", Int64(now().timeIntervalSince1970 * 1000))
        try JSONEncoder().encode(archive).write(to: destination.appendingPathComponent("\(date)-\(UUID()).json"), options: .atomic)
    }

    func applyVerifiedStudyReset(_ incoming: Replica, accepted: Replica, localProjection: Replica,
                                 acknowledgedBase: Data, expectedGeneration: UUID, returningToCloud: Bool = false) throws {
        guard scope != "guest", generation == expectedGeneration else { throw StoreError.accountChanged }
        let targetEpoch = try StudyResetPolicy.epoch(in: incoming)
        let dismissedReset: StudyResetReceipt?
        if returningToCloud {
            guard try canReturnFromLocalReset(to: targetEpoch), try StudyResetPolicy.epoch(in: accepted) == targetEpoch
            else { throw ContentError.invalid }
            dismissedReset = try loadStudyResetState().dismissedReset
            try archiveLocalResetWork()
        } else {
            guard try StudyResetPolicy.receipt(in: incoming) != nil else { throw ContentError.invalid }
            dismissedReset = nil
        }
        let prior: AppleRejoinHold? = try replica.get(Self.appleRejoinHoldKey)
        guard prior == nil || (prior?.scope == scope && prior?.schemaVersion == CloudProjection.appleCourseSchema)
        else { throw ContentError.invalid }
        let oldHeld = prior?.matching(replica) ?? []
        let kept = localProjection.entries.compactMapValues { entry -> Stamp? in
            guard StudyResetPolicy.retainsAcrossReset(entry.key),
                  oldHeld.contains(entry.key) || accepted.entries[entry.key] != entry else { return nil }
            return entry.stamp
        }
        let hold = AppleRejoinHold(scope: scope, epoch: targetEpoch, schemaVersion: CloudProjection.appleCourseSchema, stamps: kept)
        try commit(invalidateOnEpochChange: true) { state in
            if returningToCloud {
                // The old local copy of this same cloud epoch must not become active again.
                state.entries = state.entries.filter { !$0.key.hasPrefix("study/") }
            }
            for entry in incoming.entries.values {
                let protectedKey = entry.key.hasPrefix("saved-origin/")
                    ? "saved/" + entry.key.dropFirst("saved-origin/".count) : entry.key
                if kept[protectedKey] == nil { state.merge(entry) }
            }
            // Replace the epoch even when a local-only Reset had a newer local clock.
            state.entries[StudyResetPolicy.epochKey] = incoming.entries[StudyResetPolicy.epochKey]
            state.entries[StudyResetPolicy.receiptKey] = incoming.entries[StudyResetPolicy.receiptKey]
            state.entries.removeValue(forKey: Self.localResetKey)
            state.entries.removeValue(forKey: Self.appleRejoinHoldKey)
            if !kept.isEmpty { try state.set(Self.appleRejoinHoldKey, hold, device: device) }
            if !usesAppleCourseRecord { try state.set(Self.appleCourseProfileKey, true, device: device) }
            // Keep the accepted record and new epoch crash-consistent until the base file is replaced.
            try state.set(Self.transitionBaseKey, acknowledgedBase, device: device)
        }
        try saveSyncBase(acknowledgedBase)
        try saveStudyResetState(.init(dismissedReset: dismissedReset))
        try ensureDay()
    }

    func loadLifecycleJournal(accountScope: String) throws -> Data? {
        try Self.readLifecycleJournal(at: Self.lifecycleJournalURL(accountScope: accountScope, in: directory))
    }

    nonisolated private static func readLifecycleJournal(at url: URL) throws -> Data? {
        do { return try Data(contentsOf: url) }
        catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile { return nil }
    }

    func saveLifecycleJournal(_ data: Data?, accountScope: String) throws {
        let url = Self.lifecycleJournalURL(accountScope: accountScope, in: directory)
        if let data { try data.write(to: url, options: .atomic) }
        else if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }

    nonisolated private static func lifecycleJournalURL(accountScope: String, in directory: URL) -> URL {
        directory.appendingPathComponent("learner-action-\(Self.digest(accountScope)).json")
    }

    func appleRejoinHold() throws -> AppleRejoinHold? {
        try appleRejoinHold(in: replica)
    }

    var earlierShareEvidence: EarlierShareEvidenceFile {
        EarlierShareEvidenceFile(root: directory, name: Self.digest(scope + "/" + epoch))
    }

    func settleEarlierShare(_ hold: AppleRejoinHold, base: Data, expectedGeneration: UUID) throws {
        guard generation == expectedGeneration, scope != "guest", hold.scope == scope, hold.epoch == epoch
        else { throw StoreError.accountChanged }
        // A crash before changing the hold leaves the exact receipt available for a later explicit check.
        try saveSyncBase(base)
        try commit { try $0.set(Self.appleRejoinHoldKey, hold, device: device) }
    }

    private func appleRejoinHold(in snapshot: Replica) throws -> AppleRejoinHold? {
        try Self.appleRejoinHold(in: snapshot, scope: scope, epoch: epoch)
    }

    nonisolated private static func appleRejoinHold(in snapshot: Replica, scope: String, epoch: String) throws -> AppleRejoinHold? {
        guard let hold: AppleRejoinHold = try snapshot.get(Self.appleRejoinHoldKey) else { return nil }
        guard scope != "guest", hold.scope == scope, hold.epoch == epoch,
              hold.schemaVersion == CloudProjection.appleCourseSchema, hold.stamps.count <= 20_000
        else { throw ContentError.invalid }
        return hold
    }

    func holdAppleWorkBeforeRejoining(_ snapshot: Replica, exported: Replica, accepted: Replica?) throws {
        guard scope != "guest" else { throw ContentError.invalid }
        let prior = try appleRejoinHold(in: snapshot)
        let stamps = try CloudProjection.rejoinStamps(in: snapshot, exported: exported, against: accepted, retaining: prior,
                                                      schemaVersion: CloudProjection.appleCourseSchema)
        guard (prior != nil || !stamps.isEmpty), stamps != prior?.stamps else { return }
        let hold = AppleRejoinHold(scope: scope, epoch: epoch, schemaVersion: CloudProjection.appleCourseSchema, stamps: stamps)
        try commit { try $0.set(Self.appleRejoinHoldKey, hold, device: device) }
    }

    private var studyDate: String { StudyPlanner.dateKey(now()) }

    private func officialSelectionKey(for date: String) -> String { "\(prefix)/officialSelection/\(date)" }

    private func writeSelection(for plan: DayPlan, in state: inout Replica) throws {
        let officialKey = officialSelectionKey(for: plan.date)
        if BundledCourseCatalog.owns(plan.pathID) {
            // An official plan may use legacy lesson IDs, but never replaces the synced day pointer.
            try state.set(officialKey, plan.id, device: device)
        } else {
            state.entries.removeValue(forKey: officialKey)
            try state.set("\(prefix)/selected/\(plan.date)", plan.id, device: device)
        }
    }

    private func refreshPlan(for date: String) {
        let officialID: String? = read(officialSelectionKey(for: date), fallback: nil)
        if let officialID,
           let official: DayPlan = read("\(prefix)/plan/\(officialID)", fallback: Optional<DayPlan>.none),
           official.date == date, BundledCourseCatalog.owns(official.pathID),
           !isRetired(officialID) || retainsRetiredPlan(official) {
            plan = withExtraWords(official)
            return
        }
        let retainedID: String? = read("\(prefix)/localSelection/\(date)", fallback: nil)
        if let retainedID,
           let current: DayPlan = read("\(prefix)/plan/\(retainedID)", fallback: Optional<DayPlan>.none),
           current.date == date, retainsRetiredPlan(current) {
            plan = withExtraWords(current)
            return
        }
        let selected: String = read("\(prefix)/selected/\(date)", fallback: "")
        if let frozen: DayPlan = read("\(prefix)/plan/\(selected)", fallback: Optional<DayPlan>.none), frozen.date == date {
            if isRetired(selected), !(usesAppleCourseRecord && retainsRetiredPlan(frozen)) {
                let choices = alternatives(on: date).filter { !isRetired($0.id) }
                plan = !usesAppleCourseRecord || choices.count == 1 ? choices.first : nil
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

    func todayChoice(for plan: DayPlan) -> StudyAssignment {
        StudyAssignment(generation: generation, planID: plan.id, studyPrefix: prefix)
    }

    func selectTodayPlan(_ choice: StudyAssignment) {
        guard choice.generation == generation, choice.studyPrefix == prefix,
              let selected = todayAlternatives.first(where: { $0.id == choice.planID && $0.date == studyDate }) else { return }
        selectPlan(selected)
    }

    func todayChoiceProgress(_ plan: DayPlan) -> String {
        let assignment = todayChoice(for: plan)
        let words = plan.words.filter { read(assignment.workKey(.vocab, item: $0.id), fallback: false) }.count
        let forms = plan.prompts.filter {
            read(assignment.workKey(.verbs, item: $0.id), fallback: Optional<DrillAnswer>.none) != nil
        }.count
        let text: Bool? = read(assignment.workKey(.text), fallback: Optional<Bool>.none)
        let textStatus = switch text {
        case true?: t("Lesson text marked read", "课程文本已标为已读")
        case false?: t("Lesson text mark undone", "已撤销课程文本的已读标记")
        case nil: t("Lesson text not marked read", "课程文本未标为已读")
        }
        return t("Words reviewed: \(words) of \(plan.words.count) · Forms checked: \(forms) of \(plan.prompts.count) · \(textStatus)",
                 "已复习 \(words) 个单词，共 \(plan.words.count) 个 · 已检查 \(forms) 个变位，共 \(plan.prompts.count) 个 · \(textStatus)")
    }

    private func alternatives(on date: String) -> [DayPlan] {
        return frozenPlans.lazy
            .filter { $0.date == date && (!self.isRetired($0.id) || self.retainsRetiredPlan($0)) }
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
        selectPlan(selected, explicitly: true)
    }

    private func selectPlan(_ selected: DayPlan, explicitly: Bool) {
        guard !usesAppleCourseRecord || selected.date == studyDate,
              todayAlternatives.contains(where: { $0.id == selected.id }) else { return }
        do {
            try commit { try writeDayChoice(selected, explicitly: explicitly, in: &$0) }
        } catch { self.error = error.localizedDescription }
    }

    private func writeDayChoice(_ selected: DayPlan, explicitly: Bool, in state: inout Replica) throws {
        let key = "\(prefix)/localSelection/\(selected.date)"
        if usesAppleCourseRecord, explicitly {
            try state.set("\(prefix)/apple-local-choice/\(selected.date)", selected.id, device: device)
        }
        if BundledCourseCatalog.owns(selected.pathID) {
            try writeSelection(for: selected, in: &state)
        } else if isRetired(selected.id) {
            // Reopening preserved offline work is an explicit, device-local choice.
            state.entries.removeValue(forKey: officialSelectionKey(for: selected.date))
            try state.set(key, selected.id, device: device)
        } else {
            state.entries.removeValue(forKey: key)
            try writeSelection(for: selected, in: &state)
        }
    }
    func ensureDay() throws {
        try ensureDay(initialOfficialPath: nil)
    }

    private func ensureDay(forceNew: Bool = false, initialOfficialPath: String? = nil) throws {
        let date = studyDate
        refreshPlan(for: date)
        guard forceNew || plan == nil, let curriculum else { return }
        let bundledPath = isBundledPath(pathID)
        let application = usesAppleCourseRecord && bundledPath ? try dueAppleNextLesson(on: date, in: replica) : nil
        let next = application?.lesson
        if !forceNew, next == nil {
            let alternatives = todayAlternatives.filter { !usesAppleCourseRecord || bundledPath || $0.pathID == pathID }
            if let existing = alternatives.first {
                if !usesAppleCourseRecord || alternatives.count == 1 { selectPlan(existing, explicitly: false) }
                return
            }
        }
        let chosenPathID = next?.pathID ?? initialOfficialPath ?? pathID
        guard let path = availablePaths.first(where: { $0.id == chosenPathID }) else { throw ContentError.invalid }
        let position: PathPosition? = try replica.get("\(prefix)/position/\(path.id)")
        guard let lessonID = try next?.lessonID ?? StudyPlanner.nextLesson(path: path, position: position, date: date) else { return }
        guard let lesson = availableLessons.first(where: { $0.id == lessonID }) else { throw ContentError.invalid }
        if let next {
            guard next.revision == lesson.revision, next.lessonFingerprint == (try CloudProjection.publicFingerprint(lesson)),
                  path.lessons.contains(lessonID) else { throw ContentError.invalid }
        }
        let newPlan = try makeDayPlan(path: path, lesson: lesson, date: date, curriculum: curriculum)
        try commit {
            if let initialOfficialPath { try writePathPreference(initialOfficialPath, in: &$0) }
            if let application { try applyAppleNext(application, to: newPlan, in: &$0) }
            try $0.set("\(prefix)/plan/\(newPlan.id)", newPlan, device: device)
            try writeSelection(for: newPlan, in: &$0)
            try $0.set("\(prefix)/position/\(path.id)", PathPosition(lessonID: lessonID, date: date), device: device)
        }
    }

    private func makeDayPlan(path: LearningPath, lesson: Lesson, date: String, curriculum: Curriculum,
                             preservingGoalsFrom today: DayPlan? = nil) throws -> DayPlan {
        let reading = try ReadingEngine.generate(curriculum: curriculum, level: lesson.level,
                                                candidates: readingCandidates, seed: 0)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let snapshot = try encoder.encode(lesson).base64EncodedString()
        let vocabGoal = today?.vocabGoal ?? goal(.vocabulary)
        let verbGoal = today?.verbGoal ?? goal(.conjugation)
        var id = usesAppleCourseRecord && isBundledPath(path.id)
            ? DayPlan.appleCourseIDPrefix + UUID().uuidString
            : Self.digest("\(epoch)|\(date)|\(path.id)|\(snapshot)|\(reading.plain)|\(vocabGoal)|\(verbGoal)")
        while isRetired(id) { id = Self.digest("retired|\(id)") }
        return DayPlan(id: id, date: date, pathID: path.id, lesson: lesson,
                       words: StudyPlanner.words(lesson, count: vocabGoal),
                       prompts: StudyPlanner.prompts(lesson, count: verbGoal),
                       vocabGoal: vocabGoal, verbGoal: verbGoal, reading: reading)
    }

    enum PathTiming: Equatable {
        case today, nextStudyDay
    }

    enum PathChange: Equatable {
        case today, todayKeepingNextLesson, nextStudyDay
    }

    func changeStudyPath(_ id: String, timing: PathTiming, from context: NextLessonContext,
                         expectedPath: String) -> PathChange? {
        do {
            guard context == nextLessonContext, expectedPath == pathID,
                  plan == nil || plan?.date == context.day else { throw PathChangeError.stale }
            guard let path = availablePaths.first(where: { $0.id == id }), let curriculum else { throw ContentError.invalid }
            let keepsNext = try scheduledLocalLesson() != nil
            if timing == .nextStudyDay {
                guard !keepsNext || id == pathID else { throw PathChangeError.nextLessonSelected }
                try commit { try writePathPreference(path.id, in: &$0) }
                return .nextStudyDay
            }

            let date = context.day
            let key = "\(prefix)/position/\(path.id)"
            let position: PathPosition? = try replica.get(key)
            let existing = alternatives(on: date).filter { $0.pathID == id }
            let active = existing.filter { !isRetired($0.id) }
            let resumable = active.isEmpty ? existing : active
            let target: DayPlan
            if let plan, plan.pathID == id, plan.date == date {
                target = plan
            } else if resumable.count == 1, let plan = resumable.first {
                target = plan
            } else {
                guard resumable.isEmpty else { throw PathChangeError.multiplePlans }
                let prior: PathPosition?
                if let position, let savedDate = position.date, savedDate <= date {
                    prior = position
                } else {
                    // A specific next lesson is not the path's position for today.
                    let history = dayPlans.filter { $0.pathID == id && $0.date < date && !isRetired($0.id) }
                    let latest = history.last?.date
                    let lastLessons = Set(history.filter { $0.date == latest }.map(\.lesson.id))
                    guard lastLessons.count <= 1 else { throw PathChangeError.multiplePlans }
                    prior = lastLessons.first.map { PathPosition(lessonID: $0, date: latest) }
                }
                guard let lessonID = try StudyPlanner.nextLesson(path: path, position: prior, date: date),
                      let lesson = availableLessons.first(where: { $0.id == lessonID }) else { throw PathChangeError.finished }
                target = try makeDayPlan(path: path, lesson: lesson, date: date, curriculum: curriculum,
                                         preservingGoalsFrom: plan)
            }
            try commit {
                if !keepsNext { try writePathPreference(path.id, in: &$0) }
                if existing.isEmpty {
                    try $0.set("\(prefix)/plan/\(target.id)", target, device: device)
                    if position == nil || position?.date.map({ $0 <= date }) == true {
                        try $0.set(key, PathPosition(lessonID: target.lesson.id, date: date), device: device)
                    }
                }
                try writeDayChoice(target, explicitly: true, in: &$0)
            }
            return keepsNext ? .todayKeepingNextLesson : .today
        } catch {
            switch error {
            case PathChangeError.stale:
                self.error = t("The study day or path changed. Choose a study path again.",
                               "学习日期或路径已变更。请重新选择学习路径。")
            case PathChangeError.nextLessonSelected:
                self.error = t("A next lesson is already selected. To replace it, pick a specific lesson in Browse Courses.",
                               "已选定下节课。如需更换，请在“浏览课程”中选择具体课程。")
            case PathChangeError.multiplePlans:
                self.error = t("This path has more than one saved plan. Open Today to choose the one to continue.",
                               "此路径有多个已保存的计划。请前往今日学习选择要继续的计划。")
            case PathChangeError.finished:
                self.error = t("This path has no next lesson. Choose another path or a specific lesson.",
                               "此路径没有下节课。请选择其他路径或指定课程。")
            default:
                self.error = t("The path wasn’t changed: \(error.localizedDescription)",
                               "未能更改学习路径：\(error.localizedDescription)")
            }
            return nil
        }
    }

    private enum PathChangeError: Error {
        case stale, nextLessonSelected, multiplePlans, finished
    }

    func scheduledLocalLesson() throws -> Lesson? {
        guard !usesAppleCourseRecord || !isBundledPath(pathID),
              let position: PathPosition = try replica.get("\(prefix)/position/\(pathID)"),
              position.date == nil else { return nil }
        guard availablePaths.contains(where: { $0.id == pathID && $0.lessons.contains(position.lessonID) }),
              let lesson = availableLessons.first(where: { $0.id == position.lessonID }) else { throw ContentError.invalid }
        return lesson
    }

    @discardableResult
    func selectPath(_ id: String) -> Bool {
        do {
            guard availablePaths.contains(where: { $0.id == id }) else { throw ContentError.invalid }
            try commit { try writePathPreference(id, in: &$0) }
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    func pathLabel(_ path: LearningPath) -> String {
        let label = path.label.text(language)
        return replica.entries["course/path/\(path.id)"]?.value != nil ? t("\(label) (Imported)", "\(label)（导入）") : label
    }

    private func writePathPreference(_ id: String, in state: inout Replica, sharing: Bool = true) throws {
        if sharing, usesAppleCourseRecord, isBundledPath(id), try state.get(CloudProjection.applePathPreference, as: String.self) != id {
            try state.set(CloudProjection.applePathPreference, id, device: device)
        }
        if BundledCourseCatalog.owns(id) {
            try state.set(Self.officialPathKey, id, device: device)
        } else {
            state.entries.removeValue(forKey: Self.officialPathKey)
            try state.set("pref/path", id, device: device)
        }
    }

    @discardableResult
    func start(path: LearningPath, at lessonID: String? = nil, today: Bool) -> Bool {
        do {
            let date = studyDate
            if today, (plan != nil && hasWork || dayPlans.contains(where: { $0.date != date })) {
                throw StoreError.dayStarted
            }
            let first = lessonID ?? path.lessons[0]
            if usesAppleCourseRecord, !today, isBundledPath(path.id) {
                guard let trusted = availablePaths.first(where: { $0.id == path.id && $0.lessons.contains(first) }),
                      let lesson = availableLessons.first(where: { $0.id == first }) else { throw ContentError.invalid }
                let tomorrow = try nextStudyDate()
                let heads = try CloudProjection.appleNextHeads(on: tomorrow, study: prefix, in: replica)
                guard Set(heads.values.map(\.destination)).count <= 1 else { throw AppleNextChoiceError.resolveFirst }
                let choice = try CloudProjection.AppleNextLesson(pathID: trusted.id, lessonID: first,
                    revision: lesson.revision, lessonFingerprint: CloudProjection.publicFingerprint(lesson))
                try writeAppleNext(choice, on: tomorrow, superseding: heads.keys.sorted())
                return true
            }
            try commit {
                try writePathPreference(path.id, in: &$0, sharing: today)
                try $0.set("\(prefix)/position/\(path.id)", PathPosition(lessonID: first, date: nil), device: device)
                if today {
                    if let plan, plan.pathID != path.id,
                       !BundledCourseCatalog.owns(path.id) || BundledCourseCatalog.owns(plan.pathID) {
                        try $0.set("\(prefix)/position/\(plan.pathID)", PathPosition(lessonID: plan.lesson.id, date: nil), device: device)
                    }
                    if !BundledCourseCatalog.owns(path.id) {
                        $0.entries.removeValue(forKey: officialSelectionKey(for: date))
                        $0.delete("\(prefix)/selected/\(date)", device: device)
                    }
                }
            }
            if today { try ensureDay(forceNew: true) }
            return true
        } catch {
            reportAppleNextChoice(error)
            return false
        }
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
            replica.entries.values.contains { Self.recordsWork($0, in: plan, study: prefix) }
    }

    private func hasOpenedActivity(in plan: DayPlan) -> Bool {
        replica.entries["\(prefix)/last/\(plan.id)"]?.value != nil
    }

    private func retainsRetiredPlan(_ plan: DayPlan) -> Bool {
        hasRecordedWork(in: plan) || (usesAppleCourseRecord && hasOpenedActivity(in: plan))
    }

    nonisolated private static func recordsWork(_ entry: Entry, in plan: DayPlan, study: String) -> Bool {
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
        let last: Activity? = read("\(prefix)/last/\(plan.id)", fallback: nil)
        let hint: CloudProjection.AppleTodayActivity? = usesAppleCourseRecord
            ? read(CloudProjection.AppleTodayActivity.key(study: prefix, planID: plan.id), fallback: nil)
            : nil
        return StudyPlanner.resume(plan: plan, reviewed: Set(plan.words.filter(isReviewed).map(\.id)),
                                   answered: Set(plan.prompts.filter { verbAnswer($0) != nil }.map(\.id)),
                                   textDone: completed(.text), readingDone: completed(.reading),
                                   last: last ?? hint?.activity)
    }
    func touch(_ activity: Activity, in context: StudyAssignment? = nil) {
        guard let context = context ?? assignment, isCurrent(context) else { return }
        let last = "\(prefix)/last/\(context.planID)"
        guard usesAppleCourseRecord, let plan, plan.date == studyDate,
              plan.id.hasPrefix(DayPlan.appleCourseIDPrefix), isBundledPath(plan.pathID),
              let hint = CloudProjection.AppleTodayActivity(rawValue: activity.rawValue),
              hint.applies(to: plan) else {
            set(last, activity)
            return
        }
        do {
            try commit {
                try $0.set(last, activity, device: device)
                let key = CloudProjection.AppleTodayActivity.key(study: context.studyPrefix, planID: context.planID)
                if try $0.get(key, as: CloudProjection.AppleTodayActivity.self) != hint {
                    try $0.set(key, hint, device: device)
                }
            }
        } catch { self.error = "Could not save: \(error.localizedDescription)" }
    }
    @discardableResult
    func review(_ word: Word, in context: StudyAssignment? = nil) -> Bool {
        guard let context = context ?? assignment, isCurrent(context),
              plan?.words.contains(word) == true else { return false }
        let key = context.workKey(.vocab, item: word.id)
        if (try? replica.get(key, as: Bool.self)) == true { return true }
        return set(key, true)
    }
    func draftVerbAnswer(_ given: String, for prompt: VerbPrompt, in assignment: StudyAssignment) {
        guard isCurrent(assignment), plan?.prompts.contains(prompt) == true,
              verbAnswer(prompt) == nil else { return }
        let key = assignment.workKey(.verbs, item: "draft/\(prompt.id)")
        let draft: String? = read(key, fallback: nil)
        if (draft ?? "") != given { set(key, given) }
    }
    private func verbCursorKey(_ context: StudyAssignment) -> String {
        "\(context.studyPrefix)/verb-cursor/\(context.planID)"
    }

    func verbPracticePrompt(in context: StudyAssignment) -> VerbPrompt? {
        guard isCurrent(context), let plan else { return nil }
        let current: String? = read(verbCursorKey(context), fallback: nil)
        return plan.prompts.first { $0.id == current } ?? plan.prompts.first { verbAnswer($0) == nil } ?? plan.prompts.last
    }

    struct VerbReview {
        let anchor: VerbPrompt
        let prompt: VerbPrompt
        let previous: VerbPrompt?
        let next: VerbPrompt?
    }

    func verbReview(in context: StudyAssignment, anchor: VerbPrompt? = nil, inspecting: VerbPrompt? = nil) -> VerbReview? {
        guard let current = verbPracticePrompt(in: context), let prompts = plan?.prompts,
              let index = prompts.firstIndex(of: current) else { return nil }
        let answered = Set(prompts.filter { verbAnswer($0) != nil })
        let browsable = answered.count == prompts.count ? prompts : prompts[..<index].filter(answered.contains) + [current]
        let selection = anchor == current ? inspecting ?? current : current
        guard let position = browsable.firstIndex(of: selection) ?? browsable.firstIndex(of: current) else { return nil }
        return VerbReview(anchor: current, prompt: browsable[position],
                          previous: position > 0 ? browsable[position - 1] : nil,
                          next: browsable.indices.contains(position + 1) ? browsable[position + 1] : nil)
    }

    func nextVerbPracticePrompt(after prompt: VerbPrompt, in context: StudyAssignment) -> VerbPrompt? {
        guard isCurrent(context), let prompts = plan?.prompts,
              let index = prompts.firstIndex(of: prompt) else { return nil }
        let ordered = prompts.dropFirst(index + 1) + prompts.prefix(index)
        return ordered.first { verbAnswer($0) == nil }
    }

    func continueVerbPractice(after prompt: VerbPrompt, in context: StudyAssignment) {
        guard verbPracticePrompt(in: context) == prompt, verbAnswer(prompt) != nil,
              let next = nextVerbPracticePrompt(after: prompt, in: context) else { return }
        set(verbCursorKey(context), next.id)
    }

    @discardableResult
    func answer(_ prompt: VerbPrompt, given: String, verb: Verb, in context: StudyAssignment? = nil) -> Bool {
        guard let context = context ?? assignment, isCurrent(context), plan?.prompts.contains(prompt) == true,
              prompt.verbID == verb.id, verbAnswer(prompt) == nil,
              !given.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        let answer = DrillAnswer(given: given, expected: verb.spoken(prompt.person),
                                 correct: verb.accepts(given, person: prompt.person), word: nil)
        do {
            try commit {
                try $0.set(context.workKey(.verbs, item: prompt.id), answer, device: device)
                try $0.set(verbCursorKey(context), prompt.id, device: device)
                try appendAppleActivity(.verb(prompt.id), positive: answer.correct, in: &$0)
            }
            return true
        } catch {
            self.error = t("Could not save: \(error.localizedDescription)", "无法保存：\(error.localizedDescription)")
            return false
        }
    }
    struct DrillSession: Equatable {
        let key: String
        let generation: UUID
        let assignment: StudyAssignment?
        let deckRevision: Stamp?

        func draftKey(_ index: Int) -> String { "\(key)/draft/\(index)" }
    }

    struct DrillPosition {
        let anchor: Int
        let index: Int
        let previous: Int?
        let next: Int?
    }

    func drillSession(key: String, in context: StudyAssignment?) -> DrillSession? {
        let deck = replica.entries[key + "/deck"]
        guard key.hasPrefix("\(prefix)/drill/"),
              context.map({ isCurrent($0) && key.hasPrefix($0.drillPrefix) && plan?.date == studyDate }) ?? (deck?.value != nil)
        else { return nil }
        return DrillSession(key: key, generation: generation, assignment: context, deckRevision: deck?.stamp)
    }

    func isCurrent(_ session: DrillSession) -> Bool {
        drillSession(key: session.key, in: session.assignment) == session
    }

    func drillWords(_ session: DrillSession) -> [Word] {
        read(session.key + "/deck", fallback: session.assignment == nil ? [] : plan?.words ?? [])
    }

    func drillAnswer(_ index: Int, in session: DrillSession) -> DrillAnswer? {
        read("\(session.key)/answer/\(index)", fallback: Optional<DrillAnswer>.none)
    }

    func drillPosition(in session: DrillSession, inspecting: Int? = nil) -> DrillPosition? {
        guard isCurrent(session) else { return nil }
        let count = drillWords(session).count
        let anchor = read(session.key + "/index", fallback: 0)
        guard (0...count).contains(anchor) else { return nil }
        let visible = (0..<anchor).filter { drillAnswer($0, in: session) != nil } + [anchor]
        guard let position = visible.firstIndex(of: inspecting ?? anchor) ?? visible.indices.last else { return nil }
        return DrillPosition(anchor: anchor, index: visible[position],
                             previous: position > 0 ? visible[position - 1] : nil,
                             next: visible.indices.contains(position + 1) ? visible[position + 1] : nil)
    }

    func prepareDrill(_ session: DrillSession, mode: String) {
        guard isCurrent(session), replica.entries[session.key + "/deck"]?.value == nil else { return }
        do {
            let words = drillWords(session)
            try commit {
                try writeDrillDeck(words, in: session, mode: mode,
                                   pool: plan?.lesson.words.map(WordSprintRound.Choice.init) ?? [], to: &$0)
                try $0.set(session.key + "/mode", mode, device: device)
            }
        } catch { self.error = t("Could not start this drill: \(error.localizedDescription)", "无法开始此练习：\(error.localizedDescription)") }
    }

    @discardableResult
    func resetDrill(_ session: DrillSession, at anchor: Int, missedOnly: Bool = false) -> Bool {
        guard let position = drillPosition(in: session), position.anchor == anchor else {
            error = t("This drill has changed. Open it again before restarting.", "此练习已变更，请重新打开后再开始。")
            return false
        }
        let deck = drillWords(session)
        let words = missedOnly ? deck.enumerated().compactMap { index, word in
            drillAnswer(index, in: session)?.correct == false ? word : nil
        } : deck
        guard !missedOnly || !words.isEmpty else {
            error = t("No missed words to retry.", "没有需要重试的错误单词。")
            return false
        }
        do {
            let mode = try replica.get(session.key + "/mode", as: String.self) ?? "recall"
            let pool: [WordSprintRound.Choice]
            if mode == WordSprintRound.mode {
                guard let round = try replica.get(session.key + "/sprint-round", as: WordSprintRound.self) else {
                    throw ContentError.invalid
                }
                pool = round.pool
            } else {
                pool = []
            }
            try commit {
                for field in $0.entries.keys.filter({ $0.hasPrefix(session.key + "/answer/") || $0.hasPrefix(session.key + "/draft/") }) {
                    $0.delete(field, device: device)
                }
                try writeDrillDeck(words, in: session, mode: mode, pool: pool, to: &$0)
                try $0.set(session.key + "/index", 0, device: device)
            }
            return true
        } catch {
            self.error = t("The drill could not be restarted: \(error.localizedDescription)", "无法重新开始练习：\(error.localizedDescription)")
            return false
        }
    }

    private func writeDrillDeck(_ words: [Word], in session: DrillSession, mode: String,
                                pool: [WordSprintRound.Choice], to state: inout Replica) throws {
        if mode == WordSprintRound.mode {
            var generator = SystemRandomNumberGenerator()
            var seen = Set<String>()
            let deck = words.filter { seen.insert($0.id).inserted }.shuffled(using: &generator)
            let round = WordSprintRound(words: deck, pool: pool, using: &generator)
            try state.set(session.key + "/sprint-round", round, device: device)
            try state.set(session.key + "/deck", deck, device: device)
        } else {
            try state.set(session.key + "/deck", words, device: device)
        }
    }

    func sprintChoices(for word: Word, in session: DrillSession) -> [WordSprintRound.Choice] {
        let round: WordSprintRound? = read(session.key + "/sprint-round", fallback: nil)
        return round?.questions[word.id] ?? []
    }

    func checkSprintChoice(_ choiceID: String, for word: Word, index: Int, in session: DrillSession) {
        guard session.deckRevision != nil, drillPosition(in: session)?.index == index,
              read(session.key + "/mode", fallback: "") == WordSprintRound.mode,
              drillWords(session).dropFirst(index).first == word else { return }
        let choices = sprintChoices(for: word, in: session)
        guard choices.count > 1, choices.contains(where: { $0.id == word.id }),
              let choice = choices.first(where: { $0.id == choiceID }), drillAnswer(index, in: session) == nil else { return }
        saveDrillAnswer(DrillAnswer(given: choice.meaning.text(language), expected: word.prompt, correct: choice.id == word.id,
                                    word: word, chosenMeaning: choice.meaning), key: "\(session.key)/answer/\(index)")
    }

    func checkDrillAnswer(_ word: Word, given: String, sessionKey: String, index: Int, in context: StudyAssignment? = nil) {
        if let context, !isCurrent(context) || !sessionKey.hasPrefix(context.drillPrefix) { return }
        guard !sessionKey.hasSuffix("/" + WordSprintRound.mode),
              !given.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        saveDrillAnswer(DrillAnswer(given: given, expected: word.prompt,
                                   correct: French.normalize(word.prompt) == French.normalize(given), word: word),
                        key: "\(sessionKey)/answer/\(index)")
    }

    private func saveDrillAnswer(_ answer: DrillAnswer, key: String) {
        do {
            guard try replica.get(key, as: DrillAnswer.self) == nil else { return }
            try commit {
                try $0.set(key, answer, device: device)
                if !answer.correct { try $0.set("\(prefix)/mistake/\(UUID().uuidString)", answer, device: device) }
            }
        } catch { self.error = error.localizedDescription }
    }

    struct MistakeGroup: Identifiable {
        let word: Word
        let lastAnswer: String
        fileprivate let records: [Entry]
        fileprivate let generation: UUID
        fileprivate let studyPrefix: String

        var id: String { word.id }
        var count: Int { records.count }
    }

    var mistakeGroups: [MistakeGroup] {
        let records = replica.entries.values.filter { $0.key.hasPrefix("\(prefix)/mistake/") && $0.value != nil }
            .compactMap { entry -> (Entry, Word, String)? in
                guard let answer = read(entry.key, fallback: Optional<DrillAnswer>.none), let word = answer.word else { return nil }
                return (entry, word, answer.chosenMeaning?.text(language) ?? answer.given)
            }
        return Dictionary(grouping: records, by: { $0.1.id }).values.compactMap { group in
            let sorted = group.sorted {
                $0.0.stamp == $1.0.stamp ? $0.0.key < $1.0.key : $0.0.stamp < $1.0.stamp
            }
            guard let (_, word, given) = sorted.last else { return nil }
            return MistakeGroup(word: word, lastAnswer: given, records: sorted.map(\.0), generation: generation,
                                studyPrefix: prefix)
        }.sorted { $0.count == $1.count ? $0.id < $1.id : $0.count > $1.count }
    }

    @discardableResult
    func removeMistakeGroup(_ group: MistakeGroup) -> Bool {
        guard group.generation == generation, group.studyPrefix == prefix,
              mistakeGroups.first(where: { $0.id == group.id })?.records == group.records else {
            error = t("That mistake history has changed. Choose the row again.", "这条错误记录已变更。请重新选择该行。")
            return false
        }
        do {
            try commit { replica in
                for entry in group.records { replica.delete(entry.key, device: device) }
            }
            return true
        } catch {
            self.error = t("Could not remove those mistakes. The records were kept.",
                           "无法移除这些错误。错误记录已保留。")
            return false
        }
    }

    func advanceCheckedDrill(sessionKey: String, index: Int, generation: UUID, in context: StudyAssignment?) -> Bool {
        guard self.generation == generation, index >= 0, index < Int.max,
              context.map({ isCurrent($0) && sessionKey.hasPrefix($0.drillPrefix) }) != false else { return false }
        do {
            guard try (replica.get(sessionKey + "/index", as: Int.self) ?? 0) == index,
                  try replica.get(sessionKey + "/answer/\(index)", as: DrillAnswer.self) != nil else { return false }
            return set(sessionKey + "/index", index + 1)
        } catch {
            self.error = t("Could not open the next card: \(error.localizedDescription)",
                           "无法打开下一张卡片：\(error.localizedDescription)")
            return false
        }
    }
    func toggleRead(_ activity: Activity, in context: StudyAssignment? = nil) {
        guard let context = context ?? assignment, isCurrent(context),
              activity == .text || activity == .reading else { return }
        let positive = !completed(activity)
        do {
            try commit {
                try $0.set(context.workKey(activity), positive, device: device)
                if activity == .text { try appendAppleActivity(.lessonText, positive: positive, in: &$0) }
            }
        } catch { self.error = "Could not save: \(error.localizedDescription)" }
    }

    private func appendAppleActivity(_ item: CloudProjection.AppleActivity.Item, positive: Bool,
                                     in state: inout Replica) throws {
        guard usesAppleCourseRecord, let plan, plan.id.hasPrefix(DayPlan.appleCourseIDPrefix),
              let curriculum, let bundledCourses else { return }
        let catalog = try CloudProjection.AppleCatalog(curriculum: curriculum, bundled: bundledCourses)
        guard catalog.paths[plan.pathID]?.lessons.contains(plan.lesson.id) == true,
              catalog.lessons[plan.lesson.id] == plan.lesson else { return }
        let records = try CloudProjection.appleActivities(for: plan.id, study: prefix, in: state)
        let parents = CloudProjection.AppleActivityRecord.heads(records.filter { $0.activity.item == item }).map(\.id).sorted()
        guard parents.count <= CloudProjection.AppleActivity.maximumParents else { throw ContentError.invalid }
        let event = CloudProjection.AppleActivity(item: item, positive: positive, parents: parents)
        try state.set("\(prefix)/apple-activity/\(plan.id)/\(UUID().uuidString)", event, device: device)
    }

    struct AppleEarlierDay: Identifiable {
        let id: String
        let reviewed: Int
        let assigned: Int?
        let vocabularyGoals: [Int]
        let activities: [AppleEarlierActivity]

        func dateLabel(language: String) throws -> String {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(secondsFromGMT: 0)!
            let parser = DateFormatter()
            parser.locale = Locale(identifier: "en_US_POSIX")
            parser.calendar = calendar
            parser.timeZone = calendar.timeZone
            parser.dateFormat = "yyyy-MM-dd"
            guard let date = parser.date(from: id), parser.string(from: date) == id else { throw ContentError.invalid }
            return Date.FormatStyle(date: .abbreviated, time: .omitted, locale: Locale(identifier: language == "zh" ? "zh-Hans" : "en"),
                                    calendar: calendar, timeZone: calendar.timeZone).format(date)
        }

        func vocabularyLabel(language: String) -> String {
            let zh = language == "zh"
            if let assigned, vocabularyGoals == [assigned] {
                return zh ? "已复习 \(reviewed)/\(assigned) 个单词" : "\(reviewed) of \(assigned) words reviewed"
            }
            let goals = vocabularyGoals.map(String.init).formatted(.list(type: .and).locale(Locale(identifier: zh ? "zh-Hans" : "en")))
            let count = assigned.map { "\(reviewed)/\($0)" } ?? String(reviewed)
            let noun = reviewed == 1 && assigned == nil ? "word" : "words"
            let goal = vocabularyGoals.count == 1 ? "goal" : "goals"
            return zh ? "已复习 \(count) 个单词 · 目标 \(goals)" : "\(count) \(noun) reviewed · \(goal) \(goals)"
        }
    }

    struct AppleEarlierActivity: Identifiable {
        let id: String
        let item: CloudProjection.AppleActivity.Item
        let verb: String?
        let outcomes: Set<Bool>
        let vocabularyGoal: Int
        let verbGoal: Int

        func label(language: String) -> String {
            let zh = language == "zh"
            switch item {
            case .lessonText:
                if outcomes.contains(false) { return zh ? "课程文本：已取消已读标记" : "Lesson text: no longer marked as read" }
                return zh ? "课程文本：已标为已读" : "Lesson text: marked as read"
            case .verb:
                let result = if outcomes.count > 1 {
                    zh ? "有正确也有错误的作答记录" : "Both correct and incorrect results"
                } else if outcomes.contains(true) {
                    zh ? "正确" : "Correct"
                } else {
                    zh ? "错误" : "Incorrect"
                }
                return "\(verb ?? "")\(zh ? "：" : ": ")\(result)"
            }
        }
    }

    func earlierAppleProgress(path: LearningPath, lesson: Lesson) throws -> [AppleEarlierDay] {
        guard usesAppleCourseRecord, let curriculum, let bundledCourses else { return [] }
        let catalog = try CloudProjection.AppleCatalog(curriculum: curriculum, bundled: bundledCourses)
        guard catalog.paths[path.id]?.lessons.contains(lesson.id) == true, catalog.lessons[lesson.id] == lesson else { return [] }
        var days: [String: [(plan: DayPlan, words: Set<String>, activities: [AppleEarlierActivity])]] = [:]
        for plan in dayPlans where plan.date < studyDate && plan.pathID == path.id && plan.lesson == lesson &&
            plan.id.hasPrefix(DayPlan.appleCourseIDPrefix) {
            let context = StudyAssignment(generation: generation, planID: plan.id, studyPrefix: prefix)
            let reviewed = try Set(plan.words.filter { try replica.get(context.workKey(.vocab, item: $0.id), as: Bool.self) == true }.map(\.id))
            let records = try CloudProjection.appleActivities(for: plan.id, study: prefix, in: replica)
            let heads = Dictionary(grouping: CloudProjection.AppleActivityRecord.heads(records), by: \.activity.item)
            func outcomes(_ item: CloudProjection.AppleActivity.Item, legacy: Bool?) -> Set<Bool> {
                heads[item].map { Set($0.map(\.activity.positive)) } ?? Set([legacy].compactMap { $0 })
            }
            func row(_ item: CloudProjection.AppleActivity.Item, _ outcomes: Set<Bool>, verb: String? = nil) -> AppleEarlierActivity {
                AppleEarlierActivity(id: "\(plan.id)/\(item.sortKey)", item: item, verb: verb, outcomes: outcomes,
                                     vocabularyGoal: plan.vocabGoal, verbGoal: plan.verbGoal)
            }
            var activities: [AppleEarlierActivity] = []
            let text = try replica.get(context.workKey(.text), as: Bool.self)
            let textOutcomes = outcomes(.lessonText, legacy: text)
            if !textOutcomes.isEmpty { activities.append(row(.lessonText, textOutcomes)) }
            for prompt in plan.prompts {
                let item = CloudProjection.AppleActivity.Item.verb(prompt.id)
                let answer = try replica.get(context.workKey(.verbs, item: prompt.id), as: DrillAnswer.self)
                let checks = outcomes(item, legacy: answer?.correct)
                if !checks.isEmpty, let verb = curriculum.verbs.first(where: { $0.id == prompt.verbID }) {
                    activities.append(row(item, checks, verb: "\(verb.infinitive) (\(verb.subject(prompt.person)))"))
                }
            }
            if !reviewed.isEmpty || !activities.isEmpty {
                days[plan.date, default: []].append((plan, reviewed, activities))
            }
        }
        return days.map { date, assignments in
            let queues = Set(assignments.map { $0.plan.words.map(\.id) })
            let goals = Set(assignments.map(\.plan.vocabGoal)).sorted()
            return AppleEarlierDay(id: date, reviewed: Set(assignments.flatMap(\.words)).count,
                assigned: queues.count == 1 && goals.count == 1 ? queues.first?.count : nil,
                vocabularyGoals: goals, activities: assignments.flatMap(\.activities))
        }.sorted { $0.id > $1.id }
    }

    var savedWords: [Word] {
        replica.entries.keys.filter { $0.hasPrefix("saved/") }.compactMap { read($0, fallback: Optional<Word>.none) }.sorted { $0.fr < $1.fr }
    }
    func isSaved(_ word: Word) -> Bool { replica.entries["saved/\(word.id)"]?.value != nil }
    func save(_ word: Word) {
        let key = "saved/\(word.id)", saved = !isSaved(word)
        guard usesAppleCourseRecord, let curriculum, let bundledCourses else {
            if saved { set(key, word) } else { delete(key) }
            return
        }
        do {
            let catalog = try CloudProjection.AppleCatalog(curriculum: curriculum, bundled: bundledCourses)
            try commit {
                let trusted = catalog.words[word.id] == word
                if $0.entries["saved-origin/\(word.id)"] != nil, !trusted { throw ContentError.invalid }
                if trusted, !saved, try $0.get(key, as: Word.self) != word { throw ContentError.invalid }
                if saved { try $0.set(key, word, device: device) } else { $0.delete(key, device: device) }
                if trusted, let entry = $0.entries[key] {
                    let origin = try CloudProjection.appleBookmarkOrigin(for: entry, word: word, saved: saved)
                    $0.entries[origin.key] = origin
                }
            }
        } catch { self.error = "Could not save: \(error.localizedDescription)" }
    }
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
    struct ReadingProposal: Identifiable {
        let id = UUID()
        let candidate: Reading
        fileprivate let assignment: StudyAssignment
        fileprivate let original: Reading
        fileprivate let selection: Entry?
        fileprivate let seedState: Entry?
        fileprivate let readState: Entry?
        fileprivate let seed: Int
    }

    enum ReadingUseResult: Equatable {
        case used, stale(String), failed(String)
    }

    func proposeReading(in context: StudyAssignment) -> ReadingProposal? {
        guard isCurrent(context), let plan, plan.date == studyDate, let curriculum, !completed(.reading) else {
            error = t("Today’s unread passage has changed. Return to it before trying another.",
                      "今日未读文章已变更。请返回文章后再试另一篇。")
            return nil
        }
        let readingKey = "\(context.studyPrefix)/reading/\(plan.id)"
        let seedKey = "\(context.studyPrefix)/readingSeed/\(plan.id)"
        do {
            let current = try replica.get(readingKey, as: Reading.self) ?? plan.reading
            let saved = try replica.get(seedKey, as: Int.self) ?? 0
            let (seed, overflow) = saved.addingReportingOverflow(1)
            guard !overflow, seed >= 0 else { throw ContentError.invalid }
            let candidate = try ReadingEngine.generate(curriculum: curriculum, level: plan.lesson.level,
                                                       candidates: readingCandidates, seed: seed, excluding: French.normalize(current.plain))
            return ReadingProposal(candidate: candidate, assignment: context, original: current, selection: replica.entries[readingKey],
                                   seedState: replica.entries[seedKey], readState: replica.entries[context.workKey(.reading)],
                                   seed: seed)
        } catch ReadingError.noAlternative {
            self.error = t("No different passage is available. You can keep reading this one.",
                           "暂无不同的文章。你可以继续阅读当前这篇。")
        } catch {
            self.error = t("Could not prepare another passage: \(error.localizedDescription)",
                           "无法准备另一篇文章：\(error.localizedDescription)")
        }
        return nil
    }

    func useReading(_ proposal: ReadingProposal) -> ReadingUseResult {
        let context = proposal.assignment
        let readingKey = "\(context.studyPrefix)/reading/\(context.planID)"
        let seedKey = "\(context.studyPrefix)/readingSeed/\(context.planID)"
        guard isCurrent(context), plan?.date == studyDate, reading == proposal.original, !completed(.reading),
              replica.entries[readingKey] == proposal.selection, replica.entries[seedKey] == proposal.seedState,
              replica.entries[context.workKey(.reading)] == proposal.readState else {
            return .stale(t("Today’s unread passage has changed. Try another preview from the current passage.",
                            "今日未读文章已变更。请从当前文章重新预览。"))
        }
        do {
            try commit {
                try $0.set(readingKey, proposal.candidate, device: device)
                try $0.set(seedKey, proposal.seed, device: device)
                try $0.set("\(context.studyPrefix)/reader/\(context.planID)/reading", -1, device: device)
            }
            return .used
        } catch {
            return .failed(t("Could not use that passage. The current passage is unchanged. Try again.",
                             "无法使用该文章。当前文章未更改，请重试。"))
        }
    }
    func resetProgress(expectedGeneration: UUID) {
        guard generation == expectedGeneration else { return }
        do {
            let nextEpoch = UUID().uuidString
            let previousEpoch = epoch
            let prior: LocalStudyReset? = try replica.get(Self.localResetKey)
            let cloudEpoch = prior?.localEpoch == previousEpoch ? prior?.precedingEpoch ?? previousEpoch : previousEpoch
            let hold = try appleRejoinHold()
            let globalStamps = hold?.stamps.filter { StudyResetPolicy.retainsAcrossReset($0.key) } ?? [:]
            try commit(invalidateOnEpochChange: true) {
                $0.entries.removeValue(forKey: StudyResetPolicy.receiptKey)
                try $0.set(StudyResetPolicy.epochKey, nextEpoch, device: device)
                if scope.hasPrefix("icloud-member-v1/") {
                    try $0.set(Self.localResetKey, LocalStudyReset(localEpoch: nextEpoch, precedingEpoch: cloudEpoch), device: device)
                    $0.entries.removeValue(forKey: Self.appleRejoinHoldKey)
                    if !globalStamps.isEmpty {
                        let held = AppleRejoinHold(scope: scope, epoch: nextEpoch, schemaVersion: CloudProjection.appleCourseSchema,
                                                  stamps: globalStamps)
                        try $0.set(Self.appleRejoinHoldKey, held, device: device)
                    }
                }
            }
            try ensureDay()
            if scope != "guest" {
                syncMessage = t("Not synced · progress was reset only on this device.",
                                "未同步 · 仅重置了此设备的学习进度。")
            }
        } catch { self.error = error.localizedDescription }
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
        return (curriculum?.lessons ?? []) + (bundledCourses?.lessons ?? []) + imported + companion
    }
    var availablePaths: [LearningPath] {
        let imported: [LearningPath] = replica.entries.keys.filter { $0.hasPrefix("course/path/") }
            .compactMap { read($0, fallback: Optional<LearningPath>.none) }
        let companion = availableLessons.filter { $0.packId == "companion" }.map(\.id)
        return (bundledCourses?.paths ?? []) + (curriculum?.paths ?? []) + imported + (companion.isEmpty ? [] : [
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
