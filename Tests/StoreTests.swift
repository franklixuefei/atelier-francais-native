import XCTest
@testable import AtelierCore

final class StoreTests: XCTestCase {
    @MainActor func testFailedWritesDoNotReportReviewDrillOrCompanionSuccess() throws {
        let suite = "AtelierRetry-\(UUID().uuidString)"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suite)
        }
        let store = StudyStore(directory: directory, defaults: defaults)
        let assignment = try XCTUnwrap(store.assignment)
        let word = try XCTUnwrap(store.plan?.words.first)
        XCTAssertFalse(try XCTUnwrap(store.plan).remainingWords.isEmpty)
        let prompt = try XCTUnwrap(store.plan?.prompts.first)
        let verb = try XCTUnwrap(store.curriculum?.verbs.first { $0.id == prompt.verbID })
        let key = assignment.drillPrefix + "recall"
        let draft = "mon essai"
        XCTAssertTrue(store.set(key + "/draft/0", draft))
        XCTAssertFalse(store.advanceCheckedDrill(sessionKey: key, index: 0, generation: store.generation, in: assignment))
        store.checkDrillAnswer(word, given: draft, sessionKey: key, index: 0, in: assignment)
        let record = CompanionRecord(volume: 1, lesson: "1", title: "Notes", pages: "", notes: "", audioURL: "", words: [])
        let recordKey = "companion/\(record.id)"
        XCTAssertTrue(store.set(recordKey, record))
        store.draftVerbAnswer(draft, for: prompt, in: assignment)
        let proposal = try XCTUnwrap(store.proposeReading(in: assignment))
        let reading = store.reading
        let original = store.replica.entries
        let file = directory.appendingPathComponent("\(StudyStore.digest("guest")).json")
        let backup = directory.appendingPathComponent("preserved.json")
        try FileManager.default.moveItem(at: file, to: backup)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)

        XCTAssertFalse(store.review(word))
        if case .failed = store.useReading(proposal) {} else { XCTFail("Expected a retryable write failure") }
        XCTAssertEqual(store.reading, reading)
        XCTAssertNil(store.learnMoreToday(in: assignment), "A failed save cannot confirm added words")
        XCTAssertFalse(store.answer(prompt, given: draft, verb: verb))
        XCTAssertEqual(store.verbPracticePrompt(in: assignment), prompt)
        XCTAssertNil(store.verbAnswer(prompt))
        XCTAssertFalse(store.advanceCheckedDrill(sessionKey: key, index: 0, generation: store.generation, in: assignment))
        var edited = record
        edited.notes = "Keep this draft"
        XCTAssertFalse(store.set(recordKey, edited))
        XCTAssertFalse(store.delete(recordKey))
        XCTAssertEqual(store.replica.entries, original)
        XCTAssertEqual(store.read(key + "/draft/0", fallback: ""), draft)
        XCTAssertEqual(store.read(assignment.workKey(.verbs, item: "draft/\(prompt.id)"), fallback: ""), draft)
        XCTAssertEqual(store.companionRecords.map(\.title), ["Notes"])
        XCTAssertNotNil(store.error)

        try FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: backup, to: file)
        XCTAssertEqual(store.useReading(proposal), .used, "A failed save can retry the identical proposal")
        XCTAssertEqual(store.reading, proposal.candidate)
        XCTAssertTrue(store.review(word), "The current action's result is independent of an earlier error")
        XCTAssertTrue(store.answer(prompt, given: draft, verb: verb))
        XCTAssertTrue(store.advanceCheckedDrill(sessionKey: key, index: 0, generation: store.generation, in: assignment))
        XCTAssertFalse(store.advanceCheckedDrill(sessionKey: key, index: 0, generation: store.generation, in: assignment))
        XCTAssertTrue(store.set(recordKey, edited))
        XCTAssertTrue(store.delete(recordKey))
        XCTAssertTrue(store.companionRecords.isEmpty)
        let saved = store.replica.entries
        XCTAssertNil(try store.saveGoals(vocabulary: store.goal(.vocabulary), conjugation: store.goal(.conjugation),
                                         preserveStartedDay: true))
        XCTAssertEqual(store.replica.entries, saved, "Retyping the active goals isn't a save")
    }

    @MainActor func testDailyVerbFeedbackPinsExactPromptAcrossReopenSkipsGapsAndCompletes() throws {
        let suite = "AtelierVerbFeedback-\(UUID().uuidString)"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suite)
        }
        let store = StudyStore(directory: directory, defaults: defaults)
        let assignment = try XCTUnwrap(store.assignment)
        let plan = try XCTUnwrap(store.plan)
        let first = plan.prompts[0]
        let second = plan.prompts[1]
        let last = try XCTUnwrap(plan.prompts.last)
        let verbs = try XCTUnwrap(store.curriculum?.verbs)
        let firstVerb = try XCTUnwrap(verbs.first { $0.id == first.verbID })
        let secondVerb = try XCTUnwrap(verbs.first { $0.id == second.verbID })
        XCTAssertFalse(store.answer(first, given: " ", verb: firstVerb))
        XCTAssertTrue(store.answer(second, given: "held answer", verb: secondVerb))
        XCTAssertTrue(store.answer(first, given: firstVerb.spoken(first.person), verb: firstVerb))
        XCTAssertEqual(store.verbPracticePrompt(in: assignment), first)
        let restored = StudyStore(directory: directory, defaults: defaults)
        let current = try XCTUnwrap(restored.assignment)
        XCTAssertEqual(restored.verbPracticePrompt(in: current), first)
        XCTAssertEqual(restored.verbAnswer(first)?.given, firstVerb.spoken(first.person))
        XCTAssertEqual(restored.nextVerbPracticePrompt(after: first, in: current), plan.prompts[2])
        restored.continueVerbPractice(after: first, in: current)
        XCTAssertEqual(restored.verbPracticePrompt(in: current), plan.prompts[2])
        let lastVerb = try XCTUnwrap(verbs.first { $0.id == last.verbID })
        XCTAssertTrue(restored.answer(last, given: lastVerb.spoken(last.person), verb: lastVerb))
        XCTAssertEqual(restored.nextVerbPracticePrompt(after: last, in: current), plan.prompts[2], "Visit remaining gaps")
        XCTAssertEqual(restored.verbReview(in: current)?.previous, second, "Review doesn't open an unchecked gap")
        XCTAssertEqual(restored.verbReview(in: current, anchor: last, inspecting: plan.prompts[2])?.prompt, last)
        for prompt in plan.prompts.dropFirst(2).dropLast() {
            let verb = try XCTUnwrap(verbs.first { $0.id == prompt.verbID })
            XCTAssertTrue(restored.answer(prompt, given: verb.spoken(prompt.person), verb: verb))
        }
        let completed = try XCTUnwrap(restored.verbPracticePrompt(in: current))
        XCTAssertTrue(restored.completed(.verbs))
        XCTAssertNil(restored.nextVerbPracticePrompt(after: completed, in: current))
        XCTAssertEqual(restored.verbReview(in: current)?.next, last, "A completed gap still lets you review later forms")
        XCTAssertEqual(restored.verbReview(in: current, anchor: completed, inspecting: last)?.previous, completed)
        let state = restored.replica.entries
        restored.continueVerbPractice(after: completed, in: current)
        XCTAssertEqual(restored.replica.entries, state)
    }

    @MainActor func testDailyVerbReviewReturnsToUnfinishedDraftWithoutWritingProgress() throws {
        let suite = "AtelierVerbReview-\(UUID().uuidString)"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suite)
        }
        let store = StudyStore(directory: directory, defaults: defaults)
        let context = try XCTUnwrap(store.assignment)
        let prompts = try XCTUnwrap(store.plan?.prompts)
        let a = prompts[0], b = prompts[1], current = prompts[2]
        for prompt in [a, b] {
            let verb = try XCTUnwrap(store.curriculum?.verbs.first { $0.id == prompt.verbID })
            XCTAssertTrue(store.answer(prompt, given: "tried it", verb: verb, in: context))
            store.continueVerbPractice(after: prompt, in: context)
        }
        for draft in ["", "je vis"] {
            store.draftVerbAnswer(draft, for: current, in: context)
            let before = store.replica.entries
            let previous = try XCTUnwrap(store.verbReview(in: context))
            XCTAssertEqual(previous.prompt, current)
            XCTAssertEqual(previous.previous, b)
            XCTAssertNil(previous.next)
            let middle = try XCTUnwrap(store.verbReview(in: context, anchor: current, inspecting: b))
            XCTAssertEqual(middle.previous, a)
            XCTAssertEqual(middle.next, current)
            let first = try XCTUnwrap(store.verbReview(in: context, anchor: current, inspecting: a))
            XCTAssertEqual(first.next, b)
            XCTAssertEqual(store.verbReview(in: context, anchor: b, inspecting: a)?.prompt, current, "Ignore a stale review anchor")
            XCTAssertEqual(store.read(context.workKey(.verbs, item: "draft/\(current.id)"), fallback: ""), draft)
            XCTAssertEqual(store.replica.entries, before)
            XCTAssertEqual(store.verbPracticePrompt(in: context), current)
            XCTAssertNil(store.verbAnswer(current))
        }
        _ = try store.activate("different-profile")
        XCTAssertNil(store.verbReview(in: context, anchor: current, inspecting: b))
    }

    @MainActor func testGuestLessonPreviewTracksThePersistedNextChoiceWithoutChangingToday() async throws {
        let suite = "AtelierGuestNextLesson-\(UUID().uuidString)"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suite)
        }
        var date = try XCTUnwrap(Calendar.current.date(from: DateComponents(year: 2026, month: 6, day: 10, hour: 12)))
        let store = StudyStore(directory: directory, defaults: defaults, now: { date })
        let account = AccountController(configured: false, defaults: defaults)
        await account.attach(store)
        let today = try XCTUnwrap(store.plan)
        let word = try XCTUnwrap(today.words.first)
        store.review(word)
        let path = try XCTUnwrap(store.availablePaths.first { $0.id == today.pathID })
        let candidates = path.lessons.filter { $0 != today.lesson.id }
        let first = try XCTUnwrap(store.availableLessons.first { $0.id == candidates.first })
        let second = try XCTUnwrap(store.availableLessons.first { $0.id == candidates.last })
        func control(_ lesson: Lesson) throws -> AccountController.NextLessonStartControl {
            try account.nextLessonStartControl(path: path, lesson: lesson, for: store)
        }

        XCTAssertFalse(try control(first).isScheduled)
        account.startNextLesson(from: try control(first), for: store)
        XCTAssertTrue(try control(first).isScheduled)
        XCTAssertFalse(try control(second).isScheduled)

        let file = directory.appendingPathComponent("\(StudyStore.digest("guest")).json")
        let backup = directory.appendingPathComponent("saved-guest.json")
        try FileManager.default.moveItem(at: file, to: backup)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        account.startNextLesson(from: try control(second), for: store)
        XCTAssertNotNil(store.error)
        XCTAssertTrue(try control(first).isScheduled)
        XCTAssertFalse(try control(second).isScheduled)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: backup, to: file)

        account.startNextLesson(from: try control(second), for: store)
        XCTAssertTrue(try control(second).isScheduled)
        XCTAssertFalse(try control(first).isScheduled)
        XCTAssertEqual(store.plan, today)
        XCTAssertTrue(store.isReviewed(word))
        let expired = try control(first)
        let unchanged = store.replica.entries
        date = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: 1, to: date))
        store.error = nil
        account.startNextLesson(from: expired, for: store)
        XCTAssertNotNil(store.error)
        XCTAssertEqual(store.replica.entries, unchanged)
        let reopened = StudyStore(directory: directory, defaults: defaults, now: { date })
        XCTAssertEqual(reopened.plan?.lesson, second)
        XCTAssertFalse(try reopened.isNextLessonScheduled(path: path, lesson: second))
    }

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

    @MainActor func testDailyTranslationReadsLegacyPlanAndOverrideWithoutWriting() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierReading-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = StudyStore(directory: directory)
        var plan = try XCTUnwrap(store.plan)
        let course = try XCTUnwrap(store.curriculum)
        let original = try XCTUnwrap(ReadingEngine.translations(for: plan.reading, curriculum: course))
        plan.reading.translationSnapshot = nil
        store.set("\(store.prefix)/plan/\(plan.id)", plan)
        let restored = StudyStore(directory: directory)
        let planReading = try XCTUnwrap(restored.reading)
        XCTAssertNil(planReading.translationSnapshot)
        let beforePlan = restored.replica.entries
        XCTAssertEqual(ReadingEngine.translations(for: planReading, curriculum: course), original)
        XCTAssertEqual(restored.replica.entries, beforePlan)

        let assignment = try XCTUnwrap(restored.assignment)
        XCTAssertEqual(restored.useReading(try XCTUnwrap(restored.proposeReading(in: assignment))), .used)
        var override = try XCTUnwrap(restored.reading)
        let translatedOverride = try XCTUnwrap(ReadingEngine.translations(for: override, curriculum: course))
        XCTAssertNotEqual(override.plain, planReading.plain)
        override.translationSnapshot = nil
        restored.set("\(restored.prefix)/reading/\(plan.id)", override)
        restored.set("\(restored.prefix)/reader/\(plan.id)/reading", 2)
        restored.toggleRead(.reading)
        let beforeOverride = restored.replica.entries
        XCTAssertEqual(ReadingEngine.translations(for: try XCTUnwrap(restored.reading), curriculum: course), translatedOverride)
        XCTAssertEqual(restored.replica.entries, beforeOverride)
        XCTAssertEqual(restored.plan?.id, plan.id)
        XCTAssertTrue(restored.completed(.reading))
    }

    @MainActor func testAlternativeReadingIsReadOnlyUntilUseAndCannotReplaceAChangedPassage() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierReadingPreview-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = StudyStore(directory: directory)
        let assignment = try XCTUnwrap(store.assignment)
        let original = try XCTUnwrap(store.reading)
        let scroll = "\(assignment.studyPrefix)/reader/\(assignment.planID)/reading"
        XCTAssertTrue(store.set(scroll, 3))
        let initial = store.replica.entries
        let dismissed = try XCTUnwrap(store.proposeReading(in: assignment))
        let accepted = try XCTUnwrap(store.proposeReading(in: assignment))
        XCTAssertNotEqual(accepted.candidate.plain, original.plain)
        XCTAssertEqual(dismissed.candidate, accepted.candidate)
        XCTAssertEqual(store.reading, original)
        XCTAssertEqual(store.replica.entries, initial)

        store.toggleRead(.reading)
        if case .stale = store.useReading(accepted) {} else { XCTFail("A marked passage must invalidate the preview") }
        XCTAssertNil(store.proposeReading(in: assignment))
        store.toggleRead(.reading)
        if case .stale = store.useReading(accepted) {} else { XCTFail("Undo doesn't revalidate an older preview") }
        XCTAssertEqual(store.reading, original)
        XCTAssertEqual(store.read(scroll, fallback: -1), 3)

        let preview = try XCTUnwrap(store.proposeReading(in: assignment))
        let beforeUse = store.replica.entries
        XCTAssertEqual(store.useReading(preview), .used)
        XCTAssertEqual(store.reading, preview.candidate, "Save the exact preview, including its French and translation snapshot")
        XCTAssertEqual(store.read(scroll, fallback: 42), -1)
        XCTAssertFalse(store.completed(.reading))
        XCTAssertEqual(store.assignment, assignment)
        XCTAssertEqual(Set(Set(beforeUse.keys).union(store.replica.entries.keys).filter {
            beforeUse[$0] != store.replica.entries[$0]
        }), [scroll, "\(assignment.studyPrefix)/reading/\(assignment.planID)", "\(assignment.studyPrefix)/readingSeed/\(assignment.planID)"])
        if case .stale = store.useReading(preview) {} else { XCTFail("A consumed preview is stale") }
        let reopened = StudyStore(directory: directory)
        XCTAssertEqual(reopened.reading, preview.candidate)
        XCTAssertEqual(reopened.read(scroll, fallback: 42), -1)
        let reopenedAssignment = try XCTUnwrap(reopened.assignment)
        let pending = try XCTUnwrap(reopened.proposeReading(in: reopenedAssignment))
        _ = try reopened.activate("other-offline-profile")
        if case .stale = reopened.useReading(pending) {} else { XCTFail("A profile switch invalidates the preview") }
    }

    @MainActor func testCheckedDrillHistoryKeepsCurrentDraftAndRejectsRetriedAttempt() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierDrillReview-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = StudyStore(directory: directory)
        let assignment = try XCTUnwrap(store.assignment)
        let key = assignment.drillPrefix + "recall"
        store.prepareDrill(try XCTUnwrap(store.drillSession(key: key, in: assignment)), mode: "recall")
        let session = try XCTUnwrap(store.drillSession(key: key, in: assignment))
        let words = store.drillWords(session)
        XCTAssertTrue(store.set(session.draftKey(0), "deliberately wrong"))
        store.checkDrillAnswer(words[0], given: "deliberately wrong", sessionKey: key, index: 0, in: assignment)
        XCTAssertTrue(store.advanceCheckedDrill(sessionKey: key, index: 0, generation: session.generation, in: assignment))
        XCTAssertTrue(store.set(session.draftKey(1), "unfinished"))
        let before = store.replica.entries
        XCTAssertEqual(store.drillPosition(in: session)?.index, 1)
        XCTAssertEqual(store.drillPosition(in: session)?.previous, 0)
        XCTAssertEqual(store.drillPosition(in: session, inspecting: 0)?.next, 1)
        XCTAssertEqual(store.drillPosition(in: session, inspecting: 2)?.index, 1)
        XCTAssertEqual(store.drillAnswer(0, in: session)?.given, "deliberately wrong")
        XCTAssertEqual(store.read(session.draftKey(1), fallback: ""), "unfinished")
        XCTAssertEqual(store.replica.entries, before)

        for index in words.indices.dropFirst() {
            store.checkDrillAnswer(words[index], given: words[index].prompt, sessionKey: key, index: index, in: assignment)
            XCTAssertTrue(store.advanceCheckedDrill(sessionKey: key, index: index, generation: session.generation, in: assignment))
        }
        XCTAssertEqual(store.drillPosition(in: session)?.previous, words.count - 1)
        XCTAssertEqual(store.drillPosition(in: session, inspecting: words.count - 1)?.next, words.count)
        let mistakes = store.replica.entries.filter { $0.key.hasPrefix("\(store.prefix)/mistake/") }
        XCTAssertEqual(mistakes.count, 1)
        XCTAssertFalse(store.resetDrill(session, at: 1), "A stale restart dialog cannot reset a later position")
        XCTAssertTrue(store.resetDrill(session, at: words.count, missedOnly: true))
        XCTAssertNil(store.drillPosition(in: session), "Retry uses a new deck revision")
        XCTAssertFalse(store.resetDrill(session, at: 0))
        let retry = try XCTUnwrap(store.drillSession(key: key, in: assignment))
        XCTAssertEqual(store.drillWords(retry), [words[0]])
        XCTAssertNil(store.drillPosition(in: retry)?.previous)
        XCTAssertNil(store.drillAnswer(0, in: retry))
        XCTAssertEqual(store.read(retry.draftKey(1), fallback: ""), "")
        XCTAssertEqual(store.replica.entries.filter { $0.key.hasPrefix("\(store.prefix)/mistake/") }, mistakes)
        _ = try store.activate("other-offline-profile")
        XCTAssertFalse(store.resetDrill(retry, at: 0))
        XCTAssertNil(store.drillSession(key: key, in: nil))
    }

    @MainActor func testRecentSearchesStayLocalAndProfileScopedAcrossRemovalAndClear() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierSearchHistory-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = StudyStore(directory: directory)
        let guest = store.generation
        let original = store.replica.entries
        store.rememberSearch(" \n ", generation: guest)
        store.rememberSearch("  lumineux ", generation: guest)
        store.rememberSearch("côté", generation: guest)
        store.rememberSearch("中文", generation: guest)
        store.rememberSearch("Lumineux", generation: guest)
        XCTAssertEqual(store.recentSearches, ["Lumineux", "中文", "côté"])
        XCTAssertEqual(store.replica.entries, original)
        XCTAssertEqual(store.backupReplica(store.replica).entries, store.backupReplica(Replica(entries: original)).entries)
        let historyDirectory = directory.appendingPathComponent("LocalSearchHistory", isDirectory: true)
        XCTAssertEqual(try historyDirectory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)

        _ = try store.activate("other-offline-profile")
        XCTAssertTrue(store.recentSearches.isEmpty)
        store.rememberSearch("stale", generation: guest)
        store.clearRecentSearches(expected: [], generation: guest)
        XCTAssertTrue(store.recentSearches.isEmpty)
        store.rememberSearch("other", generation: store.generation)
        XCTAssertEqual(store.recentSearches, ["other"])
        _ = try store.activate("guest")
        XCTAssertEqual(store.recentSearches, ["Lumineux", "中文", "côté"])
        store.removeRecentSearch("中文", generation: store.generation)
        store.clearRecentSearches(expected: ["Lumineux", "中文", "côté"], generation: store.generation)
        XCTAssertEqual(store.recentSearches, ["Lumineux", "côté"], "Stale clear must not remove remaining queries")

        let reopened = StudyStore(directory: directory)
        XCTAssertEqual(reopened.recentSearches, ["Lumineux", "côté"])
        for number in 0..<25 { reopened.rememberSearch("terme \(number)", generation: reopened.generation) }
        XCTAssertEqual(reopened.recentSearches.count, 20)
        XCTAssertEqual(reopened.recentSearches.first, "terme 24")
        XCTAssertEqual(reopened.recentSearches.last, "terme 5")
        reopened.clearRecentSearches(expected: reopened.recentSearches, generation: reopened.generation)
        let cleared = StudyStore(directory: directory)
        XCTAssertTrue(cleared.recentSearches.isEmpty)
        _ = try cleared.activate("other-offline-profile")
        XCTAssertEqual(cleared.recentSearches, ["other"])
    }

    @MainActor func testRecentSearchesDoNotOverwriteUnreadableLocalHistory() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierUnreadableHistory-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = StudyStore(directory: directory)
        store.rememberSearch("école", generation: store.generation)
        let path = directory.appendingPathComponent("LocalSearchHistory/\(StudyStore.digest("guest")).json")
        let corrupt = Data("invalid fixture".utf8)
        try corrupt.write(to: path, options: .atomic)
        let reopened = StudyStore(directory: directory)
        XCTAssertTrue(reopened.recentSearchesUnavailable)
        reopened.rememberSearch("chien", generation: reopened.generation)
        XCTAssertNotNil(reopened.error)
        XCTAssertEqual(try Data(contentsOf: path), corrupt)
    }

    @MainActor func testRemovingAMistakeGroupKeepsOtherWordsAndDrillAnswers() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierMistakeRemoval-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = StudyStore(directory: directory)
        let assignment = try XCTUnwrap(store.assignment)
        let words = try XCTUnwrap(store.plan?.words)
        let first = words[0], second = words[1]
        let recall = assignment.drillPrefix + "recall"
        let dictation = assignment.drillPrefix + "dictation"
        store.checkDrillAnswer(first, given: "old answer", sessionKey: recall, index: 0, in: assignment)
        let stale = try XCTUnwrap(store.mistakeGroups.first)
        store.checkDrillAnswer(second, given: "another word", sessionKey: recall, index: 1, in: assignment)
        store.checkDrillAnswer(first, given: "new answer", sessionKey: dictation, index: 0, in: assignment)
        let current = try XCTUnwrap(store.mistakeGroups.first { $0.id == first.id })
        XCTAssertEqual(current.count, 2)
        XCTAssertEqual(current.lastAnswer, "new answer")
        XCTAssertFalse(store.removeMistakeGroup(stale))

        let path = directory.appendingPathComponent("\(StudyStore.digest("guest")).json")
        let preserved = directory.appendingPathComponent("preserved.json")
        let original = store.replica.entries
        try FileManager.default.moveItem(at: path, to: preserved)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
        XCTAssertFalse(store.removeMistakeGroup(current))
        XCTAssertEqual(store.replica.entries, original)
        XCTAssertEqual(store.mistakeGroups.first?.count, 2)
        try FileManager.default.removeItem(at: path)
        try FileManager.default.moveItem(at: preserved, to: path)
        XCTAssertTrue(store.removeMistakeGroup(current))
        XCTAssertEqual(store.mistakeGroups.map(\.id), [second.id])
        XCTAssertEqual(store.read(recall + "/answer/0", fallback: Optional<DrillAnswer>.none)?.given, "old answer")
        XCTAssertEqual(store.read(dictation + "/answer/0", fallback: Optional<DrillAnswer>.none)?.given, "new answer")
        XCTAssertFalse(store.completed(.vocab))

        let reopened = StudyStore(directory: directory)
        let context = try XCTUnwrap(reopened.assignment)
        XCTAssertEqual(reopened.mistakeGroups.map(\.id), [second.id])
        XCTAssertFalse(reopened.removeMistakeGroup(current), "A stale row from the prior view generation cannot delete")
        reopened.checkDrillAnswer(first, given: "new miss", sessionKey: context.drillPrefix + "sprint", index: 0, in: context)
        let new = try XCTUnwrap(reopened.mistakeGroups.first { $0.id == first.id })
        XCTAssertEqual(new.count, 1)
        XCTAssertEqual(new.lastAnswer, "new miss")
        _ = try reopened.activate("other-offline-profile")
        XCTAssertFalse(reopened.removeMistakeGroup(new))
        XCTAssertTrue(reopened.mistakeGroups.isEmpty)
    }

    @MainActor func testWordSprintKeepsChoicesAndScoresOnceWithoutChangingLegacyDrill() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierWordSprint-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = StudyStore(directory: directory)
        let assignment = try XCTUnwrap(store.assignment)
        let legacy = assignment.drillPrefix + "sprint"
        let key = assignment.drillPrefix + WordSprintRound.mode
        let originalWords = try XCTUnwrap(store.plan?.words)
        store.prepareDrill(try XCTUnwrap(store.drillSession(key: legacy, in: assignment)), mode: "sprint")
        XCTAssertTrue(store.set(legacy + "/draft/0", "retained"))
        let baseline = store.replica.entries.filter { !$0.key.hasPrefix(key) }

        store.prepareDrill(try XCTUnwrap(store.drillSession(key: key, in: assignment)), mode: WordSprintRound.mode)
        let round = try XCTUnwrap(store.drillSession(key: key, in: assignment))
        let deck = store.drillWords(round)
        XCTAssertEqual(Set(deck), Set(originalWords))
        XCTAssertEqual(deck.count, originalWords.count)
        XCTAssertEqual(store.replica.entries.filter { !$0.key.hasPrefix(key) }, baseline)
        let word = try XCTUnwrap(deck.first)
        let choices = store.sprintChoices(for: word, in: round)
        let wrong = try XCTUnwrap(choices.first { $0.id != word.id })
        XCTAssertTrue(choices.contains { $0.id == word.id })
        store.checkSprintChoice(wrong.id, for: word, index: 1, in: round)
        XCTAssertNil(store.drillAnswer(0, in: round))
        let file = directory.appendingPathComponent("\(StudyStore.digest("guest")).json")
        let backup = directory.appendingPathComponent("preserved.json")
        try FileManager.default.moveItem(at: file, to: backup)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        store.checkSprintChoice(wrong.id, for: word, index: 0, in: round)
        XCTAssertNil(store.drillAnswer(0, in: round), "Failed save must not report a score or advance")
        XCTAssertNotNil(store.error)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: backup, to: file)
        store.checkSprintChoice(wrong.id, for: word, index: 0, in: round)
        let checked = store.replica.entries
        store.checkSprintChoice(word.id, for: word, index: 0, in: round)
        XCTAssertEqual(store.replica.entries, checked)
        XCTAssertEqual(store.drillAnswer(0, in: round)?.correct, false)
        XCTAssertEqual(store.drillAnswer(0, in: round)?.chosenMeaning, wrong.meaning)
        XCTAssertEqual(store.mistakeGroups.map(\.id), [word.id])
        XCTAssertEqual(store.mistakeGroups.first?.lastAnswer, wrong.meaning.text(store.language))
        XCTAssertFalse(store.completed(.vocab))

        let reopened = StudyStore(directory: directory)
        let reopenedRound = try XCTUnwrap(reopened.drillSession(key: key, in: try XCTUnwrap(reopened.assignment)))
        XCTAssertEqual(reopened.drillWords(reopenedRound), deck)
        XCTAssertEqual(reopened.sprintChoices(for: word, in: reopenedRound), choices)
        XCTAssertEqual(reopened.drillPosition(in: reopenedRound)?.index, 0)
        XCTAssertEqual(reopened.read(legacy + "/draft/0", fallback: ""), "retained")
        XCTAssertTrue(reopened.advanceCheckedDrill(sessionKey: key, index: 0, generation: reopenedRound.generation, in: reopenedRound.assignment))
        for index in deck.indices.dropFirst() {
            reopened.checkSprintChoice(deck[index].id, for: deck[index], index: index, in: reopenedRound)
            XCTAssertTrue(reopened.advanceCheckedDrill(sessionKey: key, index: index, generation: reopenedRound.generation, in: reopenedRound.assignment))
        }
        XCTAssertEqual(deck.indices.filter { reopened.drillAnswer($0, in: reopenedRound)?.correct == true }.count, deck.count - 1)
        XCTAssertEqual(reopened.drillPosition(in: reopenedRound)?.previous, deck.count - 1)
        XCTAssertTrue(reopened.resetDrill(reopenedRound, at: deck.count, missedOnly: true))
        let retry = try XCTUnwrap(reopened.drillSession(key: key, in: reopenedRound.assignment))
        XCTAssertEqual(reopened.drillWords(retry), [word])
        XCTAssertGreaterThan(reopened.sprintChoices(for: word, in: retry).count, 1)
        reopened.checkSprintChoice(word.id, for: word, index: 0, in: reopenedRound)
        XCTAssertNil(reopened.drillAnswer(0, in: retry))
        reopened.checkSprintChoice(word.id, for: word, index: 0, in: retry)
        XCTAssertEqual(reopened.drillAnswer(0, in: retry)?.correct, true)
        XCTAssertEqual(reopened.mistakeGroups.first?.count, 1)
    }

    @MainActor func testUntouchedGoalsChangeTodayWithoutChangingLessonOrPathPosition() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierTest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = StudyStore(directory: directory)
        let original = try XCTUnwrap(store.plan)
        let oldAssignment = try XCTUnwrap(store.assignment)
        let positionKey = "\(store.prefix)/position/\(original.pathID)"
        let position = store.replica.entries[positionKey]
        store.touch(.text)
        store.set("\(store.prefix)/reader/\(original.id)/text", 1)
        XCTAssertFalse(store.hasWork)
        XCTAssertEqual(try store.saveGoals(vocabulary: 100, conjugation: 1), .today)
        let updated = try XCTUnwrap(store.plan)
        XCTAssertNotEqual(updated.id, original.id)
        XCTAssertEqual(updated.lesson, original.lesson)
        XCTAssertEqual(updated.date, original.date)
        XCTAssertEqual(updated.reading, original.reading)
        XCTAssertEqual(updated.words.count, original.lesson.words.count)
        XCTAssertEqual(updated.prompts.count, 1)
        XCTAssertEqual(store.replica.entries[positionKey], position)
        XCTAssertEqual(store.read("\(store.prefix)/reader/\(updated.id)/text", fallback: 0), 1)
        XCTAssertEqual(store.resume, .text)
        XCTAssertFalse(store.isCurrent(oldAssignment))

        store.review(original.words[0], in: oldAssignment)
        store.toggleRead(.text, in: oldAssignment)
        XCTAssertNil(store.learnMoreToday(in: oldAssignment))
        store.selectPlan(original)
        XCTAssertEqual(store.plan?.id, updated.id)
        XCTAssertFalse(store.hasWork)
        XCTAssertEqual(store.todayAlternatives.map(\.id), [updated.id])
        let restored = StudyStore(directory: directory)
        XCTAssertEqual(restored.plan, updated)
        XCTAssertEqual(try restored.saveGoals(vocabulary: 8, conjugation: 5), .today)
        XCTAssertNotEqual(restored.plan?.id, original.id)
        XCTAssertEqual(restored.plan?.words, original.words)
    }

    @MainActor func testLearnMoreAppendsRemainingSameLessonWordsToStartedQueue() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierTest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = StudyStore(directory: directory)
        let original = try XCTUnwrap(store.plan)
        let assignment = try XCTUnwrap(store.assignment)
        XCTAssertEqual(original.words.count, 8)
        XCTAssertEqual(original.lesson.words.count, 10)
        for word in original.words.prefix(4) { store.review(word) }
        let draftKey = assignment.drillPrefix + "recall/draft/0"
        let deckKey = assignment.drillPrefix + "recall/deck"
        store.set(draftKey, "Bonjour")
        store.set(deckKey, original.words)
        store.toggleRead(.text)
        store.touch(.vocab)

        XCTAssertEqual(store.learnMoreToday(in: assignment), 2)
        let expanded = try XCTUnwrap(store.plan)
        XCTAssertEqual(expanded.id, original.id)
        XCTAssertEqual(store.assignment, assignment)
        XCTAssertEqual(expanded.words, original.words + original.remainingWords)
        XCTAssertEqual(expanded.words.count, 10)
        XCTAssertEqual(expanded.prompts, original.prompts)
        XCTAssertEqual(expanded.reading, original.reading)
        XCTAssertEqual(store.nextWordIndex(in: expanded), 4)
        XCTAssertEqual(store.resume, .vocab)
        XCTAssertEqual(store.goal(.vocabulary), 8)
        XCTAssertTrue(store.completed(.text))
        XCTAssertEqual(store.read(draftKey, fallback: ""), "Bonjour")
        XCTAssertEqual(store.read(deckKey, fallback: []), original.words)
        let entries = store.replica.entries
        XCTAssertNil(store.learnMoreToday(in: assignment), "An already expanded lesson cannot confirm again")
        XCTAssertEqual(store.replica.entries, entries)

        let restored = StudyStore(directory: directory)
        XCTAssertEqual(restored.plan, expanded)
        XCTAssertEqual(restored.nextWordIndex(in: expanded), 4)
        XCTAssertEqual(restored.read(draftKey, fallback: ""), "Bonjour")
    }

    @MainActor func testUntouchedGoalChangeRetainsExplicitExtraVocabularyAndReportsIt() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierTest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = StudyStore(directory: directory)
        let original = try XCTUnwrap(store.plan)
        store.learnMoreToday(in: try XCTUnwrap(store.assignment))
        XCTAssertFalse(store.hasWork)
        XCTAssertEqual(try store.saveGoals(vocabulary: 4, conjugation: 2), .todayWithExtraVocabulary)
        let updated = try XCTUnwrap(store.plan)
        XCTAssertEqual(updated.words, original.extendingVocabulary().words)
        XCTAssertEqual(updated.vocabGoal, 4)
        XCTAssertEqual(updated.prompts.count, 2)
        XCTAssertEqual(try store.saveGoals(vocabulary: 100, conjugation: nil), .today)
        XCTAssertEqual(store.plan?.words, updated.words)
    }

    @MainActor func testLateDraftStaysOnVisibleQueueUntilDayChanges() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierTest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        var date = Date()
        let store = StudyStore(directory: directory, now: { date })
        let displayed = try XCTUnwrap(store.plan)
        let assignment = try XCTUnwrap(store.assignment)
        let prompt = try XCTUnwrap(displayed.prompts.first)
        let oldDraft = assignment.workKey(.verbs, item: "draft/\(prompt.id)")
        date = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: 1, to: date))
        store.draftVerbAnswer("late draft", for: prompt, in: assignment)
        XCTAssertEqual(store.plan?.id, displayed.id)
        XCTAssertEqual(store.read(oldDraft, fallback: ""), "late draft")
        try store.ensureDay()
        XCTAssertNotEqual(store.plan?.id, displayed.id)
        XCTAssertFalse(store.isCurrent(assignment))
        store.draftVerbAnswer("stale callback", for: prompt, in: assignment)
        XCTAssertEqual(store.read(oldDraft, fallback: ""), "late draft")
    }

    @MainActor func testUndoAndClearedRealDraftStillDeferGoalsButBlankDraftDoesNot() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierTest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        var date = Date()
        let store = StudyStore(directory: directory, now: { date })
        let first = try XCTUnwrap(store.plan)
        let scope = try XCTUnwrap(store.assignment)
        let prompt = try XCTUnwrap(first.prompts.first)
        store.draftVerbAnswer("", for: prompt, in: scope)
        store.set(scope.drillPrefix + "recall/draft/0", " \n ")
        XCTAssertFalse(store.hasWork)
        date = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: 1, to: date))
        try store.ensureDay()
        let next = try XCTUnwrap(store.plan)
        XCTAssertEqual(try store.saveGoals(vocabulary: 3, conjugation: nil), .today)
        let reassigned = try XCTUnwrap(store.plan)
        XCTAssertEqual(reassigned.lesson, next.lesson)
        XCTAssertEqual(reassigned.words.count, 3)

        let updated = try XCTUnwrap(store.assignment)
        let updatedPrompt = try XCTUnwrap(reassigned.prompts.first)
        store.draftVerbAnswer("suis", for: updatedPrompt, in: updated)
        store.draftVerbAnswer("", for: updatedPrompt, in: updated)
        store.toggleRead(.reading)
        store.toggleRead(.reading)
        XCTAssertFalse(store.completed(.reading))
        XCTAssertTrue(store.hasWork)
        XCTAssertEqual(try store.saveGoals(vocabulary: 5, conjugation: 2), .nextStudyDay)
        XCTAssertEqual(store.plan, reassigned)
    }

    @MainActor func testLargeGoalsPersistAndSyncWithoutChangingTodaysAssignment() async throws {
        let suite = "AtelierGoals-\(UUID().uuidString)"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suite)
        }
        let calendar = Calendar.current
        var today = calendar.startOfDay(for: Date())
        defaults.set("legacy-device", forKey: "replicaDevice")
        let store = StudyStore(directory: directory, defaults: defaults, now: { today })
        let original = try XCTUnwrap(store.plan)
        XCTAssertEqual(original.words.count, 8)
        XCTAssertNil(store.nextDayTarget(for: .vocabulary, comparedTo: original))
        XCTAssertNil(store.nextDayTarget(for: .conjugation, comparedTo: original))
        let first = try XCTUnwrap(original.words.first)
        store.review(first)
        try store.saveGoals(vocabulary: 100, conjugation: nil)
        XCTAssertEqual(store.nextDayTarget(for: .vocabulary, comparedTo: original), 100)
        XCTAssertNil(store.nextDayTarget(for: .conjugation, comparedTo: original))
        try store.saveGoals(vocabulary: nil, conjugation: Int.max)
        XCTAssertEqual(store.plan, original)
        let restored = StudyStore(directory: directory, defaults: defaults, now: { today })
        XCTAssertEqual(restored.goal(.vocabulary), 100)
        XCTAssertEqual(restored.goal(.conjugation), Int.max)
        XCTAssertEqual(restored.plan, original)
        XCTAssertEqual(restored.nextDayTarget(for: .vocabulary, comparedTo: original), 100)
        XCTAssertEqual(restored.nextDayTarget(for: .conjugation, comparedTo: original), Int.max)
        XCTAssertTrue(restored.isReviewed(first))

        today = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: today))
        try restored.ensureDay()
        let assigned = try XCTUnwrap(restored.plan)
        XCTAssertNotEqual(assigned.lesson.id, original.lesson.id)
        XCTAssertEqual(assigned.vocabGoal, 100)
        XCTAssertEqual(assigned.verbGoal, Int.max)
        XCTAssertEqual(assigned.words.map(\.id), assigned.lesson.words.map(\.id))
        XCTAssertLessThan(assigned.words.count, assigned.vocabGoal)
        XCTAssertNil(restored.nextDayTarget(for: .vocabulary, comparedTo: assigned))
        XCTAssertNil(restored.nextDayTarget(for: .conjugation, comparedTo: assigned))
        XCTAssertEqual(assigned.prompts.count, Set(assigned.lesson.verbs).count * 6)
        XCTAssertEqual(Set(assigned.prompts).count, assigned.prompts.count)

        let course = try XCTUnwrap(restored.curriculum)
        let wire = try CloudProjection.export(restored.replica, curriculum: course)
        let received = try CloudProjection.receive(wire, curriculum: course, local: Replica())
        XCTAssertEqual(try received.get(DailyGoal.vocabulary.rawValue, as: Int.self), 100)
        XCTAssertEqual(try received.get(DailyGoal.conjugation.rawValue, as: Int.self), Int.max)
        let receivedPlan: DayPlan = try XCTUnwrap(received.get("\(restored.prefix)/plan/\(assigned.id)"))
        XCTAssertEqual(receivedPlan.vocabGoal, 100)
        XCTAssertEqual(receivedPlan.verbGoal, Int.max)
        XCTAssertEqual(receivedPlan.words, assigned.words)
        XCTAssertEqual(receivedPlan.prompts, assigned.prompts)
    }

    @MainActor func testRejectingAnInvalidGoalDoesNotSaveTheOtherGoal() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierGoals-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = StudyStore(directory: directory)
        XCTAssertThrowsError(try store.saveGoals(vocabulary: 40, conjugation: 0))
        XCTAssertEqual(store.goal(.vocabulary), 8)
        XCTAssertEqual(store.goal(.conjugation), 5)
        try store.saveGoals(vocabulary: nil, conjugation: 40)
        XCTAssertNil(store.replica.entries[DailyGoal.vocabulary.rawValue])
        XCTAssertEqual(store.goal(.conjugation), 40)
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

    @MainActor func testResetConfirmationIsBoundToOneProfileActivation() throws {
        let suite = "AtelierResetProfile-\(UUID().uuidString)"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suite)
        }
        let day = Date(timeIntervalSince1970: 1_800_000_000)
        let store = StudyStore(directory: directory, defaults: defaults, now: { day })
        let original = "profile-x"
        store.toggleRead(.text)
        try store.activate(original)
        let word = try XCTUnwrap(store.plan?.words.first)
        store.review(word)
        store.save(word)
        store.set("pref/theme", "dark")
        store.set("pref/language", "zh")
        store.setVoicePreference("installed-french-fixture")
        let staleConfirmation = store.generation

        for scope in ["guest", "profile-y", original] {
            try store.activate(scope)
            let file = directory.appendingPathComponent("\(StudyStore.digest(scope)).json")
            let bytes = try Data(contentsOf: file)
            let entries = store.replica.entries
            store.resetProgress(expectedGeneration: staleConfirmation)
            XCTAssertEqual(store.replica.entries, entries, scope)
            XCTAssertEqual(try Data(contentsOf: file), bytes, scope)
        }

        XCTAssertTrue(store.isReviewed(word))
        let epoch = store.epoch
        store.resetProgress(expectedGeneration: store.generation)
        let reopened = StudyStore(directory: directory, defaults: defaults, now: { day })
        try reopened.activate(original)
        XCTAssertEqual(reopened.epoch, store.epoch)
        XCTAssertNotEqual(reopened.epoch, epoch)
        XCTAssertFalse(reopened.isReviewed(word))
        XCTAssertTrue(reopened.isSaved(word))
        XCTAssertEqual(reopened.theme, "dark")
        XCTAssertEqual(reopened.languagePreference, "zh")
        XCTAssertEqual(reopened.localVoiceID, "installed-french-fixture")
        XCTAssertNil(store.error)
        XCTAssertNil(reopened.error)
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
