import XCTest
@testable import AtelierCore

final class CloudProjectionTests: XCTestCase {
    @MainActor func testConcurrentOfflineExtensionAndReplacementKeepWorkOnItsOriginalQueue() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierMixedQueues-\(UUID().uuidString)")
        let leftName = UUID().uuidString, rightName = UUID().uuidString
        let leftDefaults = try XCTUnwrap(UserDefaults(suiteName: leftName))
        let rightDefaults = try XCTUnwrap(UserDefaults(suiteName: rightName))
        leftDefaults.set("legacy-left", forKey: "replicaDevice")
        rightDefaults.set("legacy-right", forKey: "replicaDevice")
        defer {
            try? FileManager.default.removeItem(at: root)
            leftDefaults.removePersistentDomain(forName: leftName)
            rightDefaults.removePersistentDomain(forName: rightName)
        }
        let a = StudyStore(directory: root.appendingPathComponent("a"), defaults: leftDefaults)
        let b = StudyStore(directory: root.appendingPathComponent("b"), defaults: rightDefaults)
        let course = try XCTUnwrap(a.curriculum)
        let frozen = try XCTUnwrap(a.plan)
        XCTAssertEqual(b.plan?.id, frozen.id)
        let original = try XCTUnwrap(b.assignment)
        let originalWorkKey = original.workKey(.vocab, item: frozen.words[0].id)
        var oldWire = try CloudProjection.export(b.replica, curriculum: course)
        try oldWire.set("\(b.prefix)/selected/\(frozen.date)", frozen.id, device: "stale", now: Date().addingTimeInterval(60))

        XCTAssertEqual(try a.saveGoals(vocabulary: 4, conjugation: 1), .today)
        let replacement = try XCTUnwrap(a.plan)
        let bContext = try XCTUnwrap(b.assignment)
        b.review(frozen.words[0], in: bContext)
        b.learnMoreToday(in: bContext)
        let last = try XCTUnwrap(b.plan?.words.last)
        XCTAssertFalse(frozen.words.contains(last))
        b.review(last, in: bContext)
        let bWire = try CloudProjection.export(b.replica, curriculum: course)
        let aWire = try CloudProjection.export(a.replica, curriculum: course)

        let bIncoming = try CloudProjection.receive(aWire, curriculum: course, local: b.replica)
        try b.merge(bIncoming, expectedGeneration: b.generation)
        XCTAssertEqual(b.plan?.id, frozen.id)
        XCTAssertEqual(b.plan?.words.count, 10)
        XCTAssertTrue(b.isReviewed(last))
        let reloaded = StudyStore(directory: root.appendingPathComponent("b"), defaults: rightDefaults)
        XCTAssertEqual(reloaded.plan?.id, frozen.id)
        XCTAssertTrue(reloaded.isReviewed(last))
        let persistedWire = try CloudProjection.export(reloaded.replica, curriculum: course)
        XCTAssertFalse(persistedWire.entries.keys.contains { $0.contains("/localSelection/") })

        let aIncoming = try CloudProjection.receive(bWire, curriculum: course, local: a.replica)
        try a.merge(aIncoming, expectedGeneration: a.generation)
        let extendedReplacement = try XCTUnwrap(a.plan)
        XCTAssertEqual(extendedReplacement.id, replacement.id)
        XCTAssertEqual(extendedReplacement.words.count, 10)
        XCTAssertFalse(a.isReviewed(last))
        XCTAssertTrue(a.read(originalWorkKey, fallback: false))
        XCTAssertTrue(a.todayAlternatives.contains { $0.id == frozen.id })

        let roundTrip = try CloudProjection.export(a.replica, curriculum: course)
        XCTAssertNoThrow(try CloudProjection.receive(roundTrip, curriculum: course, local: Replica()))
        XCTAssertThrowsError(try CloudProjection.receive(roundTrip, curriculum: course, local: Replica(), schemaVersion: 2))
        let stale = try CloudProjection.receive(oldWire, curriculum: course, local: a.replica, schemaVersion: 2)
        try a.merge(stale, expectedGeneration: a.generation)
        // Older work is preserved, but a stale selection doesn't reopen it automatically.
        XCTAssertEqual(a.plan, extendedReplacement)
        XCTAssertTrue(a.todayAlternatives.contains { $0.id == frozen.id })
        let sharedSelection = a.replica.entries["\(a.prefix)/selected/\(frozen.date)"]
        a.selectPlan(frozen)
        XCTAssertEqual(a.plan?.id, frozen.id)
        XCTAssertTrue(a.isReviewed(last))
        XCTAssertEqual(a.replica.entries["\(a.prefix)/selected/\(frozen.date)"], sharedSelection)
        a.selectPlan(extendedReplacement)
        XCTAssertEqual(a.plan, extendedReplacement)
        XCTAssertFalse(a.isReviewed(last))
    }

    @MainActor func testStaleSelectionCannotResurrectAnUntouchedRetiredQueue() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierRetirement-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let defaults = try legacyDefaults(directory)
        let store = StudyStore(directory: directory, defaults: defaults)
        let old = try XCTUnwrap(store.plan)
        let course = try XCTUnwrap(store.curriculum)
        var stale = try CloudProjection.export(store.replica, curriculum: course)
        try stale.set("\(store.prefix)/selected/\(old.date)", old.id, device: "stale", now: Date().addingTimeInterval(60))
        try store.saveGoals(vocabulary: 2, conjugation: nil)
        let replacement = try XCTUnwrap(store.plan)
        try store.merge(CloudProjection.receive(stale, curriculum: course, local: store.replica, schemaVersion: 2),
                        expectedGeneration: store.generation)
        XCTAssertEqual(store.plan, replacement)
        XCTAssertEqual(store.todayAlternatives.map(\.id), [replacement.id])
        let reloaded = StudyStore(directory: directory, defaults: defaults)
        XCTAssertEqual(reloaded.plan, replacement)
        reloaded.selectPlan(old)
        XCTAssertEqual(reloaded.plan, replacement)
    }

    @MainActor func testConcurrentExpansionAndStaleWireCannotShrinkTheSamePlan() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierAppend-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = StudyStore(directory: directory, defaults: try legacyDefaults(directory))
        let context = try XCTUnwrap(store.assignment)
        let plan = try XCTUnwrap(store.plan)
        let course = try XCTUnwrap(store.curriculum)
        let baseline = try CloudProjection.export(store.replica, curriculum: course)
        var stale = baseline
        try stale.set("\(store.prefix)/selected/\(plan.date)", plan.id, device: "stale", now: Date().addingTimeInterval(60))
        var concurrent = baseline
        try concurrent.set(PlanMarker.moreWords.key(store.prefix, plan.id), true, device: "offline")
        store.learnMoreToday(in: context)
        for wire in [concurrent, stale, concurrent] {
            try store.merge(CloudProjection.receive(wire, curriculum: course, local: store.replica),
                            expectedGeneration: store.generation)
        }
        XCTAssertEqual(store.plan?.id, plan.id)
        XCTAssertEqual(store.plan?.words, plan.words + plan.remainingWords)
        XCTAssertEqual(Set(store.plan?.words.map(\.id) ?? []).count, 10)
    }

    @MainActor func testPersonalMaterialIsNeverEncodedAndReceiveKeepsLocalNotes() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierPrivacyTest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = StudyStore(directory: directory, defaults: try legacyDefaults(directory))
        let course = try XCTUnwrap(store.curriculum)
        let plan = try XCTUnwrap(store.plan)
        let sentinel = "PRIVATE_NOTES_DRAFT_LOOKUP_IMPORTED_PASSAGE"
        store.set("grammarReference/test", sentinel)
        store.set("companion/test", CompanionRecord(volume: 1, lesson: "1", title: sentinel, pages: "5", notes: sentinel, audioURL: "", words: []))
        store.set("\(store.prefix)/drill/\(plan.id)/recall/draft/0", sentinel)
        store.set("lookup/\(plan.words[0].id)", plan.words[0])
        var imported = plan.lesson
        imported.id = "private-pack/one"; imported.packId = "private-pack"; imported.title = sentinel
        store.set("course/lesson/\(imported.id)", imported)
        store.set("\(store.prefix)/reading/\(plan.id)", Reading(sceneID: "private", title: sentinel, level: "A1", sentences: [sentinel], learnerCount: 0))
        let verb = try XCTUnwrap(course.verbs.first { $0.id == plan.prompts[0].verbID })
        store.answer(plan.prompts[0], given: sentinel, verb: verb)
        store.review(plan.words[0])
        store.save(plan.words[0])
        let projection = try CloudProjection.export(store.replica, curriculum: course)
        let encoded = try JSONEncoder().encode(projection)
        // Values are nested Data; check both the outer record and every decoded JSON payload.
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains(sentinel))
        XCTAssertTrue(projection.entries.values.allSatisfy { !String(decoding: $0.value ?? Data(), as: UTF8.self).contains(sentinel) })
        XCTAssertFalse(projection.entries.keys.contains { $0.hasPrefix("lookup/") || $0.hasPrefix("companion/") || $0.hasPrefix("course/") || $0.contains("/drill/") })
        let descriptor: CloudPlan = try XCTUnwrap(projection.get("\(store.prefix)/plan/\(plan.id)"))
        XCTAssertEqual(descriptor.lessonID, plan.lesson.id)
        let outcome: CheckedOutcome = try XCTUnwrap(projection.get(store.workKey(.verbs, item: plan.prompts[0].id)))
        XCTAssertFalse(outcome.correct)
        var remote = projection
        try remote.set("pref/theme", "dark", device: "remote")
        let received = try CloudProjection.receive(remote, curriculum: course, local: store.replica)
        try store.merge(received, expectedGeneration: store.generation)
        XCTAssertEqual(store.theme, "dark")
        XCTAssertEqual(store.companionRecords.first?.notes, sentinel)
        XCTAssertEqual(store.read("\(store.prefix)/drill/\(plan.id)/recall/draft/0", fallback: ""), sentinel)
        XCTAssertEqual(store.reading?.title, sentinel)
        XCTAssertEqual(store.verbAnswer(plan.prompts[0])?.given, sentinel)
    }
    func testReceiverRejectsOutOfAllowlistRecords() throws {
        let curriculum = try Curriculum.load()
        var remote = Replica()
        try remote.set("companion/attacker", "private text", device: "remote")
        XCTAssertThrowsError(try CloudProjection.receive(remote, curriculum: curriculum, local: Replica()))
        remote = Replica()
        try remote.set("pref/path", "private-import/path", device: "remote")
        XCTAssertThrowsError(try CloudProjection.receive(remote, curriculum: curriculum, local: Replica()))
    }

    @MainActor func testProjectionRejectsInvalidGoalsAndRejectsOversizedQueues() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierCloudGoals-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = StudyStore(directory: directory, defaults: try legacyDefaults(directory))
        let course = try XCTUnwrap(store.curriculum)
        let plan = try XCTUnwrap(store.plan)
        let key = "\(store.prefix)/plan/\(plan.id)"
        let wire = try CloudProjection.export(store.replica, curriculum: course)
        for invalid in [0, -1] {
            var local = store.replica
            try local.set(DailyGoal.vocabulary.rawValue, invalid, device: "local")
            XCTAssertThrowsError(try CloudProjection.export(local, curriculum: course))
            var remote = wire
            try remote.set(DailyGoal.vocabulary.rawValue, invalid, device: "remote")
            XCTAssertThrowsError(try CloudProjection.receive(remote, curriculum: course, local: Replica()))
            remote = wire
            var descriptor: CloudPlan = try XCTUnwrap(wire.get(key))
            descriptor.verbGoal = invalid
            try remote.set(key, descriptor, device: "remote")
            XCTAssertThrowsError(try CloudProjection.receive(remote, curriculum: course, local: Replica()))
        }
        var remote = wire
        var descriptor: CloudPlan = try XCTUnwrap(wire.get(key))
        descriptor.vocabGoal = Int.max
        descriptor.wordIDs.append(try XCTUnwrap(descriptor.wordIDs.first))
        try remote.set(key, descriptor, device: "remote")
        XCTAssertThrowsError(try CloudProjection.receive(remote, curriculum: course, local: Replica()))
    }
    @MainActor func testTouchedDayCannotBeReplacedAfterUndoOrDrillDraft() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierTouchedTest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = StudyStore(directory: directory)
        store.toggleRead(.reading)
        store.toggleRead(.reading)
        XCTAssertTrue(store.hasWork)
        let original = try XCTUnwrap(store.plan)
        let path = try XCTUnwrap(store.availablePaths.first { $0.id == "original/a2" })
        store.start(path: path, today: true)
        XCTAssertEqual(store.plan?.id, original.id)
        XCTAssertNotNil(store.error)
        store.error = nil
        store.resetProgress()
        XCTAssertFalse(store.hasWork)
        let fresh = try XCTUnwrap(store.plan)
        store.set("\(store.prefix)/drill/\(fresh.id)/recall/draft/0", "unfinished answer")
        XCTAssertTrue(store.hasWork)
        store.start(path: path, today: true)
        XCTAssertEqual(store.plan?.id, fresh.id)
    }

    private func legacyDefaults(_ directory: URL) throws -> UserDefaults {
        let suite = directory.lastPathComponent
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set("legacy-device", forKey: "replicaDevice")
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }
}
