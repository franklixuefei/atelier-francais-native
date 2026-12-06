import XCTest
@testable import AtelierCore

final class StoreTests: XCTestCase {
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
