import XCTest
@testable import AtelierCore

final class StoreTests: XCTestCase {
    @MainActor func testSharedAssignmentCheckpointsIgnoreReferenceAndOptionalPractice() throws {
        let suite = "AtelierAssignments-\(UUID().uuidString)"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suite)
        }
        let store = StudyStore(directory: directory, defaults: defaults)
        let plan = try XCTUnwrap(store.plan)
        let word = try XCTUnwrap(plan.words.first)
        let prompt = try XCTUnwrap(plan.prompts.first)
        let verb = try XCTUnwrap(store.curriculum?.verbs.first { $0.id == prompt.verbID })
        XCTAssertEqual(store.nextWordIndex(in: plan), 0)
        XCTAssertEqual(store.nextVerbIndex(in: plan), 0)

        store.touch(.vocab)
        store.review(word)
        store.touch(.verbs)
        store.answer(prompt, given: verb.spoken(prompt.person), verb: verb)

        let restored = StudyStore(directory: directory, defaults: defaults)
        let current = try XCTUnwrap(restored.plan)
        XCTAssertEqual(current.id, plan.id)
        XCTAssertEqual(restored.nextWordIndex(in: current), 1)
        XCTAssertEqual(restored.nextVerbIndex(in: current), 1)
        XCTAssertEqual(restored.resume, .verbs)
        let assignments = restored.replica.entries.filter { $0.key.hasPrefix("\(restored.prefix)/work/") }

        restored.save(word)
        restored.set("lookup/\(word.id)", word)
        restored.set("\(restored.prefix)/reader/\(plan.lesson.id)/text", 1)
        restored.set("grammarReference/test", "Reference")
        let sessionKey = "\(restored.prefix)/drill/\(plan.id)/recall"
        restored.checkDrillAnswer(word, given: "incorrect", sessionKey: sessionKey, index: 0)
        restored.checkDrillAnswer(word, given: word.prompt, sessionKey: sessionKey, index: 0)
        let answer: DrillAnswer? = try restored.replica.get("\(sessionKey)/answer/0")
        XCTAssertEqual(answer?.correct, false)
        XCTAssertEqual(restored.replica.entries.keys.filter { $0.hasPrefix("\(restored.prefix)/mistake/") }.count, 1)
        XCTAssertEqual(restored.replica.entries.filter { $0.key.hasPrefix("\(restored.prefix)/work/") }, assignments)
        XCTAssertFalse(restored.completed(.text))
        XCTAssertFalse(restored.completed(.reading))
        XCTAssertEqual(restored.resume, .verbs)
    }

    @MainActor func testRelaunchPreservesExactDailyResumeAndIndependentReading() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierTest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = StudyStore(directory: directory)
        let plan = try XCTUnwrap(store.plan)
        store.review(plan.words[0])
        store.toggleRead(.reading)
        store.touch(.verbs)
        let restored = StudyStore(directory: directory)
        XCTAssertEqual(restored.plan?.id, plan.id)
        XCTAssertTrue(restored.isReviewed(plan.words[0]))
        XCTAssertTrue(restored.completed(.reading))
        XCTAssertFalse(restored.completed(.text))
        XCTAssertEqual(restored.resume, .verbs)
    }
    @MainActor func testGoalChangeDoesNotReassignTodayAndPreviewCannotConsumePath() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierTest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = StudyStore(directory: directory)
        let original = try XCTUnwrap(store.plan)
        store.set("pref/vocabGoal", 20)
        store.set("pref/path", "original/a2")
        try store.ensureDay()
        XCTAssertEqual(store.plan, original)
        let restored = StudyStore(directory: directory)
        XCTAssertEqual(restored.plan?.words, original.words)
    }
    @MainActor func testAccountPartitionsNeverMergeAndStaleSyncIsRejected() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierTest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = StudyStore(directory: directory)
        let guestWord = try XCTUnwrap(store.plan?.words.first)
        store.save(guestWord)
        let oldGeneration = store.generation
        let guestData = store.replica
        try store.activate("cloud-user-A")
        XCTAssertTrue(store.savedWords.isEmpty)
        XCTAssertThrowsError(try store.merge(guestData, expectedGeneration: oldGeneration))
        store.set("pref/theme", "dark")
        try store.activate("cloud-user-B")
        XCTAssertEqual(store.theme, "system")
        try store.activate("cloud-user-A")
        XCTAssertEqual(store.theme, "dark")
        try store.activate("guest")
        XCTAssertEqual(store.savedWords.first?.id, guestWord.id)
    }
    @MainActor func testConcurrentDifferentPlansKeepTheirAnswersSeparate() async throws {
        let directoryA = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierTest-\(UUID().uuidString)")
        let directoryB = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierTest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directoryA); try? FileManager.default.removeItem(at: directoryB) }
        let a = StudyStore(directory: directoryA), b = StudyStore(directory: directoryB)
        let original = try XCTUnwrap(a.plan)
        a.review(original.words[0])
        let a2 = try XCTUnwrap(b.availablePaths.first { $0.id == "original/a2" })
        b.start(path: a2, today: true)
        let alternate = try XCTUnwrap(b.plan)
        b.review(alternate.words[0])
        try a.merge(b.replica, expectedGeneration: a.generation)
        XCTAssertEqual(a.todayAlternatives.count, 2)
        a.selectPlan(original)
        XCTAssertTrue(a.isReviewed(original.words[0]))
        XCTAssertFalse(a.isReviewed(alternate.words[0]))
        a.selectPlan(alternate)
        XCTAssertTrue(a.isReviewed(alternate.words[0]))
    }
    @MainActor func testCorruptLocalProfileIsNotOverwrittenWithFreshProgress() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierTest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("\(StudyStore.digest("guest")).json")
        let corrupt = Data("invalid json".utf8)
        try corrupt.write(to: file)
        let store = StudyStore(directory: directory)
        XCTAssertNotNil(store.error)
        store.set("pref/theme", "dark")
        XCTAssertEqual(try Data(contentsOf: file), corrupt)
    }
}
