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

    @MainActor func testSwitchingStartedPathsResumesBothSavedPlansAndKeepsEarlierDays() throws {
        try withProfile { directory, defaults in
            var now = Date(timeIntervalSince1970: 1_800_000_000)
            let store = StudyStore(directory: directory, defaults: defaults, now: { now })
            let firstDay = try XCTUnwrap(store.plan)
            store.review(firstDay.words[0])
            now = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: 1, to: now))
            try store.ensureDay()
            let a = try XCTUnwrap(store.plan)
            let aContext = try XCTUnwrap(store.assignment)
            store.review(a.words[0])
            let prompt = try XCTUnwrap(a.prompts.first)
            store.draftVerbAnswer("un brouillon", for: prompt, in: aContext)
            store.touch(.verbs)
            XCTAssertEqual(try store.saveGoals(vocabulary: 100, conjugation: nil, preserveStartedDay: true), .nextStudyDay)

            let bPath = try XCTUnwrap(store.availablePaths.first { $0.label.en == "B1 Starter" })
            @MainActor func start(_ id: String) -> StudyStore.PathChange? {
                store.changeStudyPath(id, timing: .today, from: store.nextLessonContext, expectedPath: store.pathID)
            }
            XCTAssertEqual(start(bPath.id), .today)
            let b = try XCTUnwrap(store.plan)
            XCTAssertEqual(b.lesson.id, bPath.lessons.first)
            XCTAssertEqual(b.vocabGoal, a.vocabGoal)
            XCTAssertFalse(store.hasWork)
            XCTAssertEqual(try store.saveGoals(vocabulary: 7, conjugation: nil, preserveStartedDay: true), .nextStudyDay)
            XCTAssertEqual(store.plan, b, "A's started work still freezes today's goals while B is untouched")
            store.review(b.words[0])
            XCTAssertEqual(start(a.pathID), .today)
            XCTAssertEqual(store.plan, a)
            XCTAssertEqual(store.nextWordIndex(in: a), 1)
            XCTAssertEqual(store.resume, .verbs)
            XCTAssertEqual(store.read(aContext.workKey(.verbs, item: "draft/\(prompt.id)"), fallback: ""), "un brouillon")
            XCTAssertEqual(start(bPath.id), .today)
            XCTAssertEqual(store.plan, b)
            XCTAssertEqual(store.nextWordIndex(in: b), 1)
            XCTAssertEqual(Set(store.todayAlternatives.map(\.id)), [a.id, b.id])
            XCTAssertTrue(store.dayPlans.contains(firstDay))

            let reopened = StudyStore(directory: directory, defaults: defaults, now: { now })
            XCTAssertEqual(reopened.plan, b)
            reopened.selectTodayPlan(reopened.todayChoice(for: a))
            XCTAssertEqual(reopened.plan, a)
            XCTAssertTrue(reopened.isReviewed(a.words[0]))
            XCTAssertEqual(reopened.pathID, bPath.id, "Returning to a saved Today plan is not a new default")
            now = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: 1, to: now))
            try reopened.ensureDay()
            XCTAssertEqual(reopened.plan?.lesson.id, bPath.lessons[1])
            XCTAssertEqual(reopened.plan?.vocabGoal, 7)
        }
    }

    @MainActor func testPathTimingKeepsAnExplicitNextLessonAndRejectsAnExpiredChoice() throws {
        try withProfile { directory, defaults in
            var now = Date(timeIntervalSince1970: 1_800_000_000)
            let store = StudyStore(directory: directory, defaults: defaults, now: { now })
            let a = try XCTUnwrap(store.availablePaths.first { $0.id == official })
            let b = try XCTUnwrap(store.availablePaths.first { $0.label.en == "B1 Starter" })
            let chosen = try XCTUnwrap(store.availableLessons.first { $0.id == a.lessons.last })
            let original = try XCTUnwrap(store.plan)
            XCTAssertTrue(store.start(path: a, at: chosen.id, today: false))
            let staged = store.nextLessonContext
            let before = store.replica.entries
            XCTAssertNil(store.changeStudyPath(b.id, timing: .nextStudyDay, from: staged, expectedPath: a.id))
            XCTAssertEqual(store.replica.entries, before)
            XCTAssertEqual(store.plan, original)
            store.error = nil
            XCTAssertEqual(store.changeStudyPath(b.id, timing: .today, from: staged, expectedPath: a.id),
                           .todayKeepingNextLesson)
            XCTAssertEqual(store.plan?.pathID, b.id)
            XCTAssertEqual(store.pathID, a.id)
            XCTAssertTrue(try store.isNextLessonScheduled(path: a, lesson: chosen))
            now = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: 1, to: now))
            let unchanged = store.replica.entries
            XCTAssertNil(store.changeStudyPath(b.id, timing: .today, from: staged, expectedPath: a.id))
            XCTAssertEqual(store.replica.entries, unchanged)
            try store.ensureDay()
            XCTAssertEqual(store.plan?.lesson.id, chosen.id)
            let staleProfile = store.nextLessonContext
            try store.activate("different-offline-profile")
            let other = store.replica.entries
            XCTAssertNil(store.changeStudyPath(b.id, timing: .today, from: staleProfile, expectedPath: store.pathID))
            XCTAssertEqual(store.replica.entries, other)
        }
    }

    @MainActor func testSharedSpecificLessonTakesPriorityOverExplicitPathTiming() throws {
        try withProfile { directory, defaults in
            var now = Date(timeIntervalSince1970: 1_800_000_000)
            let store = StudyStore(directory: directory, defaults: defaults, now: { now })
            try store.activate("offline-apple-profile")
            try store.mergeAppleCourses(Replica(), expectedGeneration: store.generation)
            let original = try XCTUnwrap(store.plan)
            let a = try XCTUnwrap(store.availablePaths.first { $0.id == official })
            let b = try XCTUnwrap(store.availablePaths.first { $0.label.en == "B1 Starter" })
            let lesson = try XCTUnwrap(a.lessons.last)
            XCTAssertTrue(store.start(path: a, at: lesson, today: false))
            let before = try XCTUnwrap(store.appleNextChoices())
            XCTAssertEqual(store.changeStudyPath(b.id, timing: .nextStudyDay, from: store.nextLessonContext,
                                                 expectedPath: store.pathID), .nextStudyDay)
            XCTAssertEqual(store.plan, original)
            XCTAssertEqual(try store.appleNextChoices()?.observed, before.observed)
            XCTAssertEqual(store.changeStudyPath(b.id, timing: .today, from: store.nextLessonContext,
                                                 expectedPath: store.pathID), .today)
            XCTAssertEqual(store.plan?.pathID, b.id)
            XCTAssertEqual(try store.appleNextChoices()?.observed, before.observed)
            now = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: 1, to: now))
            try store.ensureDay()
            XCTAssertEqual(store.plan?.lesson.id, lesson)
        }
    }

    @MainActor func testUsingCompanionTomorrowAndStartingItTodayKeepAnExplicitCompanionLesson() throws {
        try withProfile { directory, defaults in
            var now = Date(timeIntervalSince1970: 1_800_000_000)
            let store = StudyStore(directory: directory, defaults: defaults, now: { now })
            let original = try XCTUnwrap(store.plan)
            store.review(original.words[0])
            for number in 1...2 {
                let record = CompanionRecord(volume: 1, lesson: "\(number)", title: "Test \(number)", pages: "",
                                             notes: "", audioURL: "", words: original.words)
                XCTAssertTrue(store.set("companion/\(record.id)", record))
            }
            let path = try XCTUnwrap(store.availablePaths.first { $0.id == "companion" })
            XCTAssertEqual(store.changeStudyPath(path.id, timing: .nextStudyDay, from: store.nextLessonContext,
                                                 expectedPath: store.pathID), .nextStudyDay)
            XCTAssertEqual(store.plan, original)
            let chosen = try XCTUnwrap(path.lessons.last)
            XCTAssertTrue(store.start(path: path, at: chosen, today: false))
            XCTAssertEqual(store.changeStudyPath(path.id, timing: .today, from: store.nextLessonContext,
                                                 expectedPath: store.pathID), .todayKeepingNextLesson)
            XCTAssertEqual(store.plan?.lesson.id, path.lessons.first)
            XCTAssertEqual(try store.scheduledLocalLesson()?.id, chosen)
            store.selectTodayPlan(store.todayChoice(for: original))
            XCTAssertTrue(store.isReviewed(original.words[0]))
            now = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: 1, to: now))
            try store.ensureDay()
            XCTAssertEqual(store.plan?.lesson.id, chosen)
        }
    }

    @MainActor func testEightWordDayCanResumeExtraPracticeWithoutChangingTodayOrTheNextPath() throws {
        try withProfile { directory, defaults in
            var now = Date(timeIntervalSince1970: 1_800_000_000)
            let store = StudyStore(directory: directory, defaults: defaults, now: { now })
            let firstDay = try XCTUnwrap(store.plan)
            let firstAssignment = try XCTUnwrap(store.assignment)
            XCTAssertFalse(firstDay.remainingWords.isEmpty)
            XCTAssertNil(store.laterWordPractice(in: firstAssignment))

            now = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: 1, to: now))
            try store.ensureDay()
            let market = try XCTUnwrap(store.plan)
            let assignment = try XCTUnwrap(store.assignment)
            XCTAssertEqual(market.lesson.title, "Au marché")
            XCTAssertEqual(market.words.count, 8)
            XCTAssertTrue(market.remainingWords.isEmpty)
            store.review(market.words[0])
            XCTAssertEqual(try store.saveGoals(vocabulary: 100, conjugation: nil), .nextStudyDay)
            XCTAssertEqual(store.plan, market)
            let b1 = try XCTUnwrap(store.availablePaths.first { $0.label.en == "B1 Starter" })
            XCTAssertTrue(store.selectPath(b1.id))
            XCTAssertFalse(store.selectPath("unsupported"))
            XCTAssertEqual(store.pathID, b1.id)
            store.error = nil

            let deck = try XCTUnwrap(store.laterWordPractice(in: assignment))
            let first = try XCTUnwrap(deck.next)
            XCTAssertEqual(first.lessonTitle, "Au café", "Practice follows Today's path, not the saved next path")
            let before = store.replica.entries
            store.reviewLaterWord(first.word.id, in: assignment)
            XCTAssertNil(store.error)
            XCTAssertEqual(store.replica.entries, before, "Local practice must not trigger a replica change or sync")
            XCTAssertEqual(store.plan, market)
            XCTAssertEqual(store.goal(.vocabulary), 100)
            XCTAssertEqual(store.nextWordIndex(in: market), 1)

            let restored = StudyStore(directory: directory, defaults: defaults, now: { now })
            let restoredAssignment = try XCTUnwrap(restored.assignment)
            let restoredDeck = try XCTUnwrap(restored.laterWordPractice(in: restoredAssignment))
            XCTAssertEqual(restoredDeck.cards, deck.cards)
            XCTAssertEqual(restoredDeck.reviewedCount, 1)
            XCTAssertEqual(restoredDeck.next, deck.cards[1])
            XCTAssertEqual(restored.pathID, b1.id)
            market.words.dropFirst().forEach { restored.review($0) }
            XCTAssertTrue(restored.completed(.vocab))
            XCTAssertEqual(restored.laterWordPractice(in: restoredAssignment)?.next, deck.cards[1])
            now = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: 1, to: now))
            try restored.ensureDay()
            XCTAssertEqual(restored.plan?.lesson.id, b1.lessons.first)
            XCTAssertEqual(restored.plan?.vocabGoal, 100)
            XCTAssertNil(restored.laterWordPractice(in: restoredAssignment))
        }
    }

    @MainActor func testLearnMoreConfirmsWordsOnTheLastLessonWithoutOfferingAnExtraDeck() throws {
        try withProfile { directory, defaults in
            let store = StudyStore(directory: directory, defaults: defaults)
            let initial = try XCTUnwrap(store.plan)
            let path = try XCTUnwrap(store.availablePaths.first { $0.id == initial.pathID })
            let last = try XCTUnwrap(path.lessons.last)
            XCTAssertTrue(store.start(path: path, at: last, today: true))
            XCTAssertEqual(try store.saveGoals(vocabulary: 1, conjugation: nil), .today)
            let assignment = try XCTUnwrap(store.assignment)
            let plan = try XCTUnwrap(store.plan)
            XCTAssertEqual(plan.lesson.id, last)
            XCTAssertGreaterThan(plan.remainingWords.count, 0)
            XCTAssertEqual(store.learnMoreToday(in: assignment), plan.remainingWords.count)
            XCTAssertEqual(store.assignment, assignment)
            XCTAssertNil(store.laterWordPractice(in: assignment)?.next)
        }
    }

    @MainActor func testLaterPracticeStaysLocalAtGoal100AndDoesNotCrossProfiles() throws {
        try withProfile { directory, defaults in
            let store = StudyStore(directory: directory, defaults: defaults)
            let path = try XCTUnwrap(store.availablePaths.first { $0.id == official })
            XCTAssertTrue(store.start(path: path, at: path.lessons[1], today: true))
            XCTAssertEqual(try store.saveGoals(vocabulary: 100, conjugation: nil), .today)
            let plan = try XCTUnwrap(store.plan)
            let assignment = try XCTUnwrap(store.assignment)
            XCTAssertEqual(plan.vocabGoal, 100)
            XCTAssertEqual(plan.words.count, 8)
            let card = try XCTUnwrap(store.laterWordPractice(in: assignment)?.next)
            store.reviewLaterWord(card.word.id, in: assignment)
            XCTAssertFalse(store.hasWork)
            XCTAssertEqual(store.nextWordIndex(in: plan), 0)
            try store.activate("other-offline-profile")
            XCTAssertNil(store.laterWordPractice(in: assignment))
            let unrelated = store.replica.entries
            store.reviewLaterWord(card.word.id, in: assignment)
            XCTAssertNotNil(store.error)
            XCTAssertEqual(store.replica.entries, unrelated)
            try store.activate("guest")
            let restoredAssignment = try XCTUnwrap(store.assignment)
            XCTAssertEqual(store.laterWordPractice(in: restoredAssignment)?.reviewedCount, 1)
        }
    }

    @MainActor func testExtraPracticeBrowsesCheckedCardsAndKeepsTheSameDayReviewAfterCompletion() throws {
        try withProfile { directory, defaults in
            var now = Date(timeIntervalSince1970: 1_800_000_000)
            let store = StudyStore(directory: directory, defaults: defaults, now: { now })
            let path = try XCTUnwrap(store.availablePaths.first { $0.id == "original/a2" })
            XCTAssertTrue(store.start(path: path, at: path.lessons[1], today: true))
            XCTAssertEqual(try store.saveGoals(vocabulary: 100, conjugation: nil), .today)
            let assignment = try XCTUnwrap(store.assignment)
            let today = try XCTUnwrap(store.plan)
            XCTAssertEqual(today.lesson.id, "original/a2-02")
            XCTAssertEqual(today.vocabGoal, 100)
            XCTAssertEqual(today.words.count, 9)
            for word in today.words { XCTAssertTrue(store.review(word)) }
            let before = store.replica.entries
            let fresh = try XCTUnwrap(store.laterWordPractice(in: assignment))
            XCTAssertEqual(fresh.cards.count, 10)
            XCTAssertEqual(fresh.entry, .start)
            XCTAssertNil(fresh.position()?.previous)
            XCTAssertNil(fresh.position()?.next)
            XCTAssertFalse(try XCTUnwrap(fresh.position()).reviewed)
            XCTAssertEqual(fresh.position(reviewing: fresh.cards[8].word.id)?.card, fresh.cards[0])

            for card in fresh.cards.prefix(6) { store.reviewLaterWord(card.word.id, in: assignment) }
            let practice = try XCTUnwrap(store.laterWordPractice(in: assignment))
            XCTAssertEqual(practice.entry, .resume)
            XCTAssertEqual(practice.reviewedCount, 6)
            let current = try XCTUnwrap(practice.position())
            XCTAssertEqual(current.card.word.fr, "lumineux")
            XCTAssertFalse(current.reviewed)
            XCTAssertNil(current.next)
            let previous = try XCTUnwrap(practice.position(reviewing: current.previous?.word.id))
            XCTAssertEqual(previous.card.word.fr, "calme")
            XCTAssertEqual(previous.number, 6)
            XCTAssertTrue(previous.reviewed)
            XCTAssertEqual(previous.next, current.card)
            XCTAssertEqual(store.replica.entries, before, "Read-only navigation must not touch the replica")

            let reopened = StudyStore(directory: directory, defaults: defaults, now: { now })
            let reopenedAssignment = try XCTUnwrap(reopened.assignment)
            XCTAssertEqual(reopened.laterWordPractice(in: reopenedAssignment)?.position()?.card, current.card)
            let reviewsFile = directory.appendingPathComponent("\(StudyStore.digest("guest"))-word-practice.json")
            let saved = try Data(contentsOf: reviewsFile)
            reopened.reviewLaterWord(previous.card.word.id, in: reopenedAssignment)
            reopened.reviewLaterWord(fresh.cards[9].word.id, in: reopenedAssignment)
            XCTAssertEqual(try Data(contentsOf: reviewsFile), saved, "Reviewing an earlier or not-yet-reachable card cannot write")
            for card in fresh.cards.dropFirst(6) { reopened.reviewLaterWord(card.word.id, in: reopenedAssignment) }
            let complete = try XCTUnwrap(reopened.laterWordPractice(in: reopenedAssignment))
            XCTAssertEqual(complete.entry, .review)
            XCTAssertEqual(complete.reviewedCount, 10)
            XCTAssertEqual(complete.position()?.card, fresh.cards.first, "Re-enter a finished deck at its first card")
            XCTAssertNil(complete.position()?.previous)
            let last = try XCTUnwrap(complete.position(reviewing: fresh.cards.last?.word.id))
            XCTAssertEqual(last.number, 10)
            XCTAssertTrue(last.reviewed)
            XCTAssertEqual(last.previous, fresh.cards[8])
            XCTAssertNil(last.next)
            XCTAssertEqual(reopened.replica.entries, before)
            XCTAssertEqual(reopened.plan, today)
            XCTAssertTrue(reopened.completed(.vocab))

            let again = StudyStore(directory: directory, defaults: defaults, now: { now })
            let completedAssignment = try XCTUnwrap(again.assignment)
            XCTAssertEqual(again.laterWordPractice(in: completedAssignment)?.position()?.card, fresh.cards.first)
            XCTAssertEqual(again.laterWordPractice(in: completedAssignment)?.reviewedCount, 10)
            now = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: 1, to: now))
            try again.ensureDay()
            XCTAssertNil(again.laterWordPractice(in: completedAssignment))
            XCTAssertNil(again.laterWordPractice(in: try XCTUnwrap(again.assignment))?.entry, "The final lesson has no later deck")
        }
    }

    @MainActor func testUnreadableExtraPracticeDoesNotLookEmptyOrOverwriteProgress() throws {
        try withProfile { directory, defaults in
            let store = StudyStore(directory: directory, defaults: defaults)
            let path = try XCTUnwrap(store.availablePaths.first { $0.id == official })
            XCTAssertTrue(store.start(path: path, at: path.lessons[1], today: true))
            let assignment = try XCTUnwrap(store.assignment)
            let first = try XCTUnwrap(store.laterWordPractice(in: assignment)?.next)
            store.reviewLaterWord(first.word.id, in: assignment)
            let next = try XCTUnwrap(store.laterWordPractice(in: assignment)?.next)
            let url = directory.appendingPathComponent("\(StudyStore.digest("guest"))-word-practice.json")
            let corrupt = Data("modified and unreadable".utf8)
            try corrupt.write(to: url, options: .atomic)

            store.reviewLaterWord(next.word.id, in: assignment)
            XCTAssertNotNil(store.laterPracticeUnavailable)
            XCTAssertNil(store.laterWordPractice(in: assignment))
            XCTAssertEqual(try Data(contentsOf: url), corrupt)

            let reopened = StudyStore(directory: directory, defaults: defaults)
            XCTAssertNotNil(reopened.laterPracticeUnavailable)
            let reopenedAssignment = try XCTUnwrap(reopened.assignment)
            XCTAssertNil(reopened.laterWordPractice(in: reopenedAssignment))
            reopened.reviewLaterWord(first.word.id, in: reopenedAssignment)
            XCTAssertEqual(try Data(contentsOf: url), corrupt)
            XCTAssertEqual(reopened.plan, store.plan, "Only extra practice is unavailable")
        }
    }

    @MainActor func testLaterPracticeDeduplicatesAcrossLessonsInPathOrderAndEnds() throws {
        try withProfile { directory, defaults in
            let store = StudyStore(directory: directory, defaults: defaults)
            var plan = try XCTUnwrap(store.plan)
            var path = try XCTUnwrap(store.availablePaths.first { $0.id == plan.pathID })
            var second = try XCTUnwrap(store.availableLessons.first { $0.id == path.lessons[1] })
            var third = try XCTUnwrap(store.availableLessons.first { $0.id == path.lessons[2] })
            let old = try XCTUnwrap(plan.lesson.words.first)
            let unique = try XCTUnwrap(second.words.first { word in !plan.lesson.words.contains { $0.id == word.id || $0.prompt == word.prompt } })
            var cloneWithDifferentID = unique
            cloneWithDifferentID.id += "-duplicate"
            second.words = [old, unique]
            third.words = [cloneWithDifferentID, unique]
            path.lessons = Array(path.lessons.prefix(3))
            let cards = LaterWordPractice.cards(after: plan, in: path, lessons: [third, second, plan.lesson])
            XCTAssertEqual(cards, [.init(word: unique, lessonTitle: second.title)])
            XCTAssertNil(LaterWordPractice(cards: cards, reviewed: [unique.id]).next)
            plan.lesson = third
            XCTAssertTrue(LaterWordPractice.cards(after: plan, in: path, lessons: [second, third]).isEmpty)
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
