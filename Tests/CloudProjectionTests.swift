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

    @MainActor func testResetExportsOnlyActiveEpochAfterStalePeerMerge() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierActiveEpoch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let localDirectory = root.appendingPathComponent("\(root.lastPathComponent)-local")
        let peerDirectory = root.appendingPathComponent("\(root.lastPathComponent)-peer")
        var day = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-01-15T12:00:00Z"))
        let local = StudyStore(directory: localDirectory, defaults: try legacyDefaults(localDirectory), now: { day })
        let peerDefaults = try legacyDefaults(peerDirectory)
        peerDefaults.set("stale-peer", forKey: "replicaDevice")
        let peer = StudyStore(directory: peerDirectory, defaults: peerDefaults, now: { day })
        let course = try XCTUnwrap(local.curriculum)
        let oldStudy = local.prefix
        let oldPlan = try XCTUnwrap(local.plan)
        let saved = try XCTUnwrap(oldPlan.words.first)
        local.review(saved)
        local.save(saved)
        local.set("pref/theme", "dark")
        let initialReview = local.workKey(.vocab, item: saved.id)
        let legacy = try CloudProjection.export(local.replica, curriculum: course)
        try peer.merge(CloudProjection.receive(legacy, curriculum: course, local: peer.replica, schemaVersion: 2),
                       expectedGeneration: peer.generation)

        day = day.addingTimeInterval(86_400)
        local.resetProgress(expectedGeneration: local.generation)
        let active = try XCTUnwrap(local.plan)
        let fresh = try XCTUnwrap(active.words.first)
        XCTAssertFalse(local.isReviewed(fresh))
        local.review(fresh)
        let newReview = local.workKey(.vocab, item: fresh.id)
        try peer.ensureDay()
        let stalePlan = try XCTUnwrap(peer.plan)
        let staleWord = try XCTUnwrap(stalePlan.words.first)
        peer.review(staleWord)
        let staleReview = peer.workKey(.vocab, item: staleWord.id)
        let stale = try CloudProjection.export(peer.replica, curriculum: course)
        try local.merge(CloudProjection.receive(stale, curriculum: course, local: local.replica, schemaVersion: 2),
                        expectedGeneration: local.generation)
        XCTAssertEqual(local.plan, active)
        XCTAssertEqual(try local.replica.get(initialReview, as: Bool.self), true)
        XCTAssertEqual(try local.replica.get(staleReview, as: Bool.self), true)

        let wire = try CloudProjection.export(local.replica, curriculum: course)
        XCTAssertEqual(wire.entries["progress/epoch"], local.replica.entries["progress/epoch"])
        XCTAssertFalse(wire.entries.keys.contains { $0.hasPrefix(oldStudy + "/") })
        XCTAssertEqual(try wire.get(newReview, as: Bool.self), true)
        XCTAssertEqual(try wire.get("pref/theme", as: String.self), "dark")
        XCTAssertEqual(try wire.get("saved/\(saved.id)", as: String.self), saved.id)
        try peer.merge(CloudProjection.receive(wire, curriculum: course, local: peer.replica), expectedGeneration: peer.generation)
        XCTAssertEqual(peer.prefix, local.prefix)
        XCTAssertEqual(peer.plan?.id, active.id)
        XCTAssertTrue(peer.isReviewed(fresh))

        for key in ["\(oldStudy)/touched/\(active.id)", "\(oldStudy)/work/\(active.id)/vocab/\(fresh.id)"] {
            var inconsistent = local.replica
            try inconsistent.set(key, true, device: "fixture")
            XCTAssertThrowsError(try CloudProjection.export(inconsistent, curriculum: course), key)
        }
        var inconsistent = local.replica
        try inconsistent.set("\(oldStudy)/selected/\(active.date)", active.id, device: "fixture")
        XCTAssertThrowsError(try CloudProjection.export(inconsistent, curriculum: course))
    }

    @MainActor func testInvalidResetMarkerCannotReactivateInitialWorkAndLegacyRecordsStillLoad() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierEpochMarker-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = StudyStore(directory: directory, defaults: try legacyDefaults(directory))
        let course = try XCTUnwrap(store.curriculum)
        let word = try XCTUnwrap(store.plan?.words.first)
        store.review(word)
        let initialReview = store.workKey(.vocab, item: word.id)
        let key = "progress/epoch"
        let legacy = try CloudProjection.export(store.replica, curriculum: course)
        XCTAssertNil(legacy.entries[key])
        XCTAssertEqual(try CloudProjection.receive(legacy, curriculum: course, local: Replica(), schemaVersion: 2)
            .get(initialReview, as: Bool.self), true)

        store.resetProgress(expectedGeneration: store.generation)
        let reset = store.replica
        let marker = try XCTUnwrap(reset.entries[key])
        let invalidStrings = try ["", " ", "root/other", "initial", String(repeating: "a", count: 512)].map { try JSONEncoder().encode($0) }
        let invalidValues: [Data?] = [nil, Data("null".utf8), Data("1".utf8)] + invalidStrings.map(Optional.some)
        for value in invalidValues {
            var badMarker = marker
            badMarker.stamp.millis += 1
            badMarker.value = value
            var incoming = legacy
            incoming.entries[key] = badMarker
            XCTAssertThrowsError(try store.merge(CloudProjection.receive(incoming, curriculum: course, local: store.replica),
                                                 expectedGeneration: store.generation))
            var local = reset
            local.entries[key] = badMarker
            XCTAssertThrowsError(try CloudProjection.export(local, curriculum: course))
        }
        XCTAssertEqual(store.replica.entries, reset.entries)
        XCTAssertFalse(store.isReviewed(word))

        let active = try CloudProjection.export(reset, curriculum: course)
        var mixed = legacy
        mixed.merge(active)
        mixed.delete("pref/theme", device: "legacy-peer")
        let admitted = try CloudProjection.receive(mixed, curriculum: course, local: reset)
        XCTAssertEqual(admitted.entries[key], marker)
        XCTAssertEqual(admitted.entries["pref/theme"], mixed.entries["pref/theme"])
        XCTAssertEqual(try admitted.get(initialReview, as: Bool.self), true)
        XCTAssertTrue(admitted.entries.keys.contains { $0.hasPrefix(store.prefix + "/plan/") })

        var missing = active
        missing.entries.removeValue(forKey: key)
        XCTAssertThrowsError(try CloudProjection.receive(missing, curriculum: course, local: reset))
        var local = reset
        local.entries.removeValue(forKey: key)
        XCTAssertThrowsError(try CloudProjection.export(local, curriculum: course))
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
        let store = StudyStore(directory: directory, defaults: try legacyDefaults(directory))
        store.toggleRead(.reading)
        store.toggleRead(.reading)
        XCTAssertTrue(store.hasWork)
        let original = try XCTUnwrap(store.plan)
        let path = try XCTUnwrap(store.availablePaths.first { $0.id == "original/a2" })
        store.start(path: path, today: true)
        XCTAssertEqual(store.plan?.id, original.id)
        XCTAssertNotNil(store.error)
        store.error = nil
        store.resetProgress(expectedGeneration: store.generation)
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
