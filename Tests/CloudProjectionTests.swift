import XCTest
@testable import AtelierCore

final class CloudProjectionTests: XCTestCase {
    @MainActor func testPersonalMaterialIsNeverEncodedAndReceiveKeepsLocalNotes() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierPrivacyTest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = StudyStore(directory: directory)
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
        let store = StudyStore(directory: directory)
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
}
