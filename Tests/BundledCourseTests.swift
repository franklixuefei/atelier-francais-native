import XCTest
@testable import AtelierCore

final class BundledCourseTests: XCTestCase {
    private let official = "official:atelier-a1-extended/a1"
    private let imported = "atelier-a1-extended/a1"

    @MainActor func testFreshGuestStudiesAllEightBundledLessonsOffline() throws {
        try withProfile { directory, defaults in
            var now = Date(timeIntervalSince1970: 1_800_000_000)
            let store = StudyStore(directory: directory, defaults: defaults, now: { now })
            XCTAssertNil(store.error)
            let path = try XCTUnwrap(store.availablePaths.first)
            XCTAssertEqual(path.id, official)
            XCTAssertEqual(path.label.en, "A1 Extended")
            XCTAssertEqual(store.pathID, official)
            let expected = ["original/a1-01", "original/a1-02", "original/a1-03", "original/a1-04",
                            "official:atelier-a1-extended/a1-05", "official:atelier-a1-extended/a1-06",
                            "official:atelier-a1-extended/a1-07", "official:atelier-a1-extended/a1-08"]
            XCTAssertEqual(path.lessons, expected)
            let legacy = try XCTUnwrap(store.curriculum)
            XCTAssertEqual(legacy.paths.first { $0.id == "original/a1" }?.lessons, Array(expected.prefix(4)))
            for id in expected {
                try store.ensureDay()
                let plan = try XCTUnwrap(store.plan)
                XCTAssertEqual(plan.pathID, official)
                XCTAssertEqual(plan.lesson.id, id)
                XCTAssertEqual(plan.lesson.level, "A1")
                XCTAssertFalse(plan.words.isEmpty)
                XCTAssertFalse(plan.prompts.isEmpty)
                XCTAssertFalse(plan.lesson.text.paragraphs.isEmpty)
                XCTAssertTrue(plan.lesson.grammar.allSatisfy(Set(legacy.grammar.map(\.id)).contains))
                now = now.addingTimeInterval(86_400)
            }
            let reloaded = StudyStore(directory: directory, defaults: defaults, now: { now.addingTimeInterval(-86_400) })
            XCTAssertEqual(reloaded.pathID, official)
            XCTAssertEqual(reloaded.plan?.lesson.id, expected.last)
            XCTAssertFalse(reloaded.replica.entries.keys.contains { $0.hasPrefix("course/") })
        }
    }

    @MainActor func testUpgradeKeepsImplicitLegacyDefaultAndSeparateImportedCopy() throws {
        try withProfile { directory, defaults in
            defaults.set("existing-replica", forKey: "replicaDevice")
            var now = Date(timeIntervalSince1970: 1_800_000_000)
            let first = StudyStore(directory: directory, defaults: defaults, now: { now })
            let legacy = try XCTUnwrap(first.plan)
            first.review(legacy.words[0])
            let legacyEntries = first.replica.entries
            let restarted = StudyStore(directory: directory, defaults: defaults, now: { now })
            XCTAssertEqual(restarted.pathID, "original/a1")
            XCTAssertEqual(restarted.plan, legacy)
            XCTAssertEqual(restarted.replica.entries, legacyEntries)
            XCTAssertTrue(restarted.isReviewed(legacy.words[0]))

            let source = try manualPackData()
            let course = try XCTUnwrap(restarted.curriculum)
            let manual = try CoursePack(data: source, origin: .imported, existingLessons: course.lessons,
                                        verbIDs: Set(course.verbs.map(\.id)))
            // Write the same keys that a pre-upgrade file import would have persisted.
            try restarted.commit { state in
                for lesson in manual.lessons {
                    try state.set("course/lesson/\(lesson.id)", lesson, device: restarted.device)
                }
                for path in manual.paths {
                    try state.set("course/path/\(path.id)", path, device: restarted.device)
                }
                try state.set("course/credit/\(manual.id)", manual.credit, device: restarted.device)
            }
            let path = try XCTUnwrap(restarted.availablePaths.first { $0.id == imported })
            restarted.start(path: path, at: "atelier-a1-extended/a1-05", today: false)
            XCTAssertEqual(restarted.plan, legacy)
            now = now.addingTimeInterval(86_400)
            try restarted.ensureDay()
            let existingImport = try XCTUnwrap(restarted.plan)
            XCTAssertEqual(existingImport.lesson.id, "atelier-a1-extended/a1-05")
            restarted.review(existingImport.words[0])
            let entries = restarted.replica.entries
            let upgraded = StudyStore(directory: directory, defaults: defaults, now: { now })
            XCTAssertEqual(upgraded.pathID, imported)
            XCTAssertEqual(upgraded.plan, existingImport)
            XCTAssertTrue(upgraded.isReviewed(existingImport.words[0]))
            XCTAssertEqual(upgraded.replica.entries, entries)
            XCTAssertEqual(upgraded.availableLessons.filter { $0.packId == manual.id }.sorted(by: { $0.id < $1.id }),
                           manual.lessons)
            XCTAssertTrue(upgraded.availableLessons.contains { $0.id == "official:atelier-a1-extended/a1-05" })
            XCTAssertThrowsError(try CoursePack(data: source, store: upgraded))
            XCTAssertEqual(upgraded.replica.entries, entries)
        }
    }

    @MainActor func testOfficialSelectionDoesNotOverwriteLegacyProjectionOrAcceptRemoteSelection() throws {
        try withProfile { directory, defaults in
            defaults.set("existing-replica", forKey: "replicaDevice")
            let store = StudyStore(directory: directory, defaults: defaults)
            let legacy = try XCTUnwrap(store.plan)
            let course = try XCTUnwrap(store.curriculum)
            store.selectPath(legacy.pathID)
            let legacyWire = try CloudProjection.export(store.replica, curriculum: course)
            let sharedKey = "\(store.prefix)/selected/\(legacy.date)"
            XCTAssertEqual(try legacyWire.get(sharedKey, as: String.self), legacy.id)

            let path = try XCTUnwrap(store.availablePaths.first { $0.id == official })
            store.start(path: path, at: "official:atelier-a1-extended/a1-05", today: true)
            let local = try XCTUnwrap(store.plan)
            XCTAssertEqual(local.pathID, official)
            XCTAssertNotEqual(local.id, legacy.id)
            XCTAssertEqual(try CloudProjection.export(store.replica, curriculum: course).entries, legacyWire.entries)

            var remote = legacyWire
            try remote.set(sharedKey, legacy.id, device: "remote", now: Date().addingTimeInterval(60))
            try store.merge(CloudProjection.receive(remote, curriculum: course, local: store.replica),
                            expectedGeneration: store.generation)
            XCTAssertEqual(store.plan, local, "Even untouched local-only plans have a separate day pointer")
            XCTAssertEqual(store.pathID, official)
            let word = try XCTUnwrap(local.words.first)
            store.review(word)
            store.save(word)
            let exported = try CloudProjection.export(store.replica, curriculum: course)
            XCTAssertEqual(exported.entries, remote.entries)
            XCTAssertTrue(store.isReviewed(word))
            XCTAssertTrue(store.isSaved(word))
            XCTAssertEqual(store.todayAlternatives.map(\.id).sorted(), [legacy.id, local.id].sorted())

            try store.activate("unseen-signed-profile")
            XCTAssertEqual(store.pathID, "original/a1", "An unseen account may have previous synced progress")
            try store.activate("guest")
            XCTAssertEqual(store.plan, local)
            XCTAssertTrue(store.isReviewed(word))
        }
    }

    @MainActor func testA2B1ExpansionUsesFourIndependentPathsWithoutChangingFreshA1() throws {
        try withProfile { directory, defaults in
            let store = StudyStore(directory: directory, defaults: defaults)
            XCTAssertNil(store.error)
            XCTAssertEqual(store.pathID, official)
            XCTAssertEqual(store.plan?.lesson.id, "original/a1-01")
            let legacy = try XCTUnwrap(store.curriculum)
            let expanded = "official:atelier-a2-b1-extended/"
            let added = store.availablePaths.filter { $0.id.hasPrefix(expanded) }
            XCTAssertEqual(added.map(\.id), ["a2", "b1", "a2-to-b1", "travel"].map { expanded + $0 })
            XCTAssertEqual(added.map(\.label.en), ["A2 Extended", "B1 Extended", "A2 → B1 Bridge", "French for travel · Extended"])
            let expected = [
                ["original/a2-01", "original/a2-02", "original/a2-03", "a2-04", "a2-05", "a2-06", "a2-07"],
                ["b1-starter/b1-01", "b1-starter/b1-02", "b1-03", "b1-04", "b1-05", "b1-06"],
                ["original/a2-01", "original/a2-02", "original/a2-03", "a2-07", "b1-starter/b1-01", "b1-starter/b1-02", "b1-03", "b1-04"],
                ["original/a2-01", "original/a1-03", "original/a1-02", "original/a2-02", "a2-04", "b1-starter/b1-02", "b1-03"],
            ]
            XCTAssertEqual(added.map(\.lessons), expected.map { $0.map { $0.contains("/") ? $0 : expanded + $0 } })
            let ids = Set(store.availableLessons.map(\.id))
            XCTAssertTrue(added.flatMap(\.lessons).allSatisfy(ids.contains))
            XCTAssertEqual(store.availableLessons.filter { $0.id.hasPrefix(expanded) }.count, 8)
            let originalPaths = store.availablePaths.filter { !BundledCourseCatalog.owns($0.id) }
            XCTAssertEqual(originalPaths.map(\.id), legacy.paths.map(\.id))
            XCTAssertEqual(originalPaths.map(\.lessons), legacy.paths.map(\.lessons))

            let bridge = try XCTUnwrap(added.first { $0.id == expanded + "a2-to-b1" })
            store.start(path: bridge, at: expanded + "b1-03", today: true)
            let plan = try XCTUnwrap(store.plan)
            XCTAssertEqual(plan.lesson.id, expanded + "b1-03")
            XCTAssertFalse(plan.words.isEmpty)
            XCTAssertFalse(plan.prompts.isEmpty)
            XCTAssertNotNil(store.reading)
            store.review(plan.words[0])
            XCTAssertFalse(try CloudProjection.export(store.replica, curriculum: legacy).entries.keys.contains { $0.contains(plan.id) })
        }
    }

    @MainActor func testPreviouslyImportedA2B1StaysSelectedAndKeepsItsOwnProgress() throws {
        try withProfile { directory, defaults in
            defaults.set("existing-replica", forKey: "replicaDevice")
            let store = StudyStore(directory: directory, defaults: defaults)
            let legacy = try XCTUnwrap(store.curriculum)
            let before = try CloudProjection.export(store.replica, curriculum: legacy)
            let bytes = try manualPackData("atelier-a2-b1-extended")
            let manual = try CoursePack(data: bytes, origin: .imported, existingLessons: legacy.lessons,
                                        verbIDs: Set(legacy.verbs.map(\.id)))
            try store.commit { replica in
                for lesson in manual.lessons { try replica.set("course/lesson/\(lesson.id)", lesson, device: store.device) }
                for path in manual.paths { try replica.set("course/path/\(path.id)", path, device: store.device) }
                try replica.set("course/credit/\(manual.id)", manual.credit, device: store.device)
            }
            let path = try XCTUnwrap(store.availablePaths.first { $0.id == "\(manual.id)/b1" })
            store.start(path: path, at: "\(manual.id)/b1-03", today: true)
            let plan = try XCTUnwrap(store.plan)
            store.review(plan.words[0])
            let entries = store.replica.entries
            let reloaded = StudyStore(directory: directory, defaults: defaults)
            XCTAssertEqual(reloaded.pathID, path.id)
            XCTAssertEqual(reloaded.plan, plan)
            XCTAssertEqual(reloaded.replica.entries, entries)
            XCTAssertTrue(reloaded.isReviewed(plan.words[0]))
            XCTAssertTrue(reloaded.availablePaths.contains { $0.id == "official:\(path.id)" })
            XCTAssertThrowsError(try CoursePack(data: bytes, store: reloaded))
            let wire = try CloudProjection.export(reloaded.replica, curriculum: legacy)
            let originalPlanKey = try XCTUnwrap(before.entries.keys.first { $0.contains("/plan/") })
            XCTAssertEqual(wire.entries[originalPlanKey], before.entries[originalPlanKey])
            XCTAssertFalse(wire.entries.keys.contains { $0.hasPrefix("course/") || $0.contains(plan.id) })
        }
    }

    private func manualPackData(_ name: String = "atelier-a1-extended") throws -> Data {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try Data(contentsOf: root.appendingPathComponent("App/Core/Resources/course-packs/\(name).json"))
    }

    @MainActor private func withProfile(_ body: (URL, UserDefaults) throws -> Void) throws {
        let suite = "AtelierBundledCourseTest-\(UUID().uuidString)"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suite)
        }
        try body(directory, defaults)
    }
}
