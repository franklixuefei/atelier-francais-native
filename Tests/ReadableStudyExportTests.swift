import XCTest
@testable import AtelierCore

final class ReadableStudyExportTests: XCTestCase {
    @MainActor
    func testPrettyUTF8IncludesSelectedStudyAndLeavesPrivateStateAndBackupUnchanged() throws {
        try withStore { store, _ in
            let plan = try XCTUnwrap(store.plan)
            let context = try XCTUnwrap(store.assignment)
            let reviewed = try XCTUnwrap(plan.words.first)
            XCTAssertTrue(store.set("pref/language", "zh"))
            XCTAssertTrue(store.set("pref/theme", "dark"))
            XCTAssertTrue(store.review(reviewed))
            store.toggleRead(.text)
            let saved = Word(id: "private-word-storage-key", fr: "étoile", pos: "noun", article: "une", gender: "f",
                feminine: nil, verb: nil, meaning: Translation(en: "star", zh: "星星"),
                example: Example(fr: "excluded full example", en: "", zh: ""), tags: nil)
            store.save(saved)
            var deleted = saved
            deleted.id = "deleted-word-key"
            deleted.fr = "deleted word sentinel"
            store.save(deleted)
            store.save(deleted)
            store.rememberSearch("private search 学习", generation: store.generation)
            XCTAssertEqual(store.recentSearches, ["private search 学习"])
            XCTAssertTrue(store.set("apple-sync/relaunch-profile", UUID()))
            XCTAssertTrue(store.set("apple-sync/test-fence", "private sync sentinel"))
            let companion = CompanionRecord(volume: 1, lesson: "1", title: "Private companion title", pages: "",
                notes: "private notes sentinel", audioURL: "", words: [])
            XCTAssertTrue(store.set("companion/\(companion.id)", companion))

            let prompt = try XCTUnwrap(plan.prompts.first)
            let verb = try XCTUnwrap(store.curriculum?.verbs.first { $0.id == prompt.verbID })
            XCTAssertTrue(store.answer(prompt, given: "J’ai dit déjà", verb: verb))
            let other = try XCTUnwrap(plan.prompts.dropFirst().first)
            store.draftVerbAnswer("private draft sentinel", for: other, in: context)
            let recall = context.drillPrefix + "recall"
            store.prepareDrill(try XCTUnwrap(store.drillSession(key: recall, in: context)), mode: "recall")
            store.checkDrillAnswer(reviewed, given: "练习 déjà", sessionKey: recall, index: 0, in: context)

            let sprint = context.drillPrefix + WordSprintRound.mode
            store.prepareDrill(try XCTUnwrap(store.drillSession(key: sprint, in: context)), mode: WordSprintRound.mode)
            let session = try XCTUnwrap(store.drillSession(key: sprint, in: context))
            let question = try XCTUnwrap(store.drillWords(session).first)
            let choices = store.sprintChoices(for: question, in: session)
            XCTAssertGreaterThan(choices.count, 1)
            store.checkSprintChoice(question.id, for: question, index: 0, in: session)

            let backupBefore = try JSONEncoder().encode(store.backupReplica(store.replica))
            let stateBefore = store.replica.entries
            let data = try prepared(in: store).contents()
            let text = try XCTUnwrap(String(data: data, encoding: .utf8))
            XCTAssertTrue(text.contains("\n  \"assignments\""))
            for value in ["une étoile", "星星", "J’ai dit déjà", "练习 déjà"] {
                XCTAssertTrue(text.contains(value), "Missing UTF-8 content: \(value)")
            }
            for value in [plan.id, saved.id, store.device, "private search 学习", "excluded full example", "deleted word sentinel",
                          "private sync sentinel", "private draft sentinel", "private notes sentinel", companion.title,
                          "apple-sync", "\"stamp\"", "\"entries\"", "\"value\"", "\"parents\""] {
                XCTAssertFalse(text.contains(value), "Unexpected private or internal field: \(value)")
            }
            let report = try object(data)
            XCTAssertEqual(Set(report.keys), ["format", "formatVersion", "exportedAt", "preferences", "savedWords",
                                               "assignments", "vocabularyMistakes"])
            XCTAssertEqual(report["format"] as? String, "atelier-readable-study")
            XCTAssertEqual(report["formatVersion"] as? Int, 1)
            let preferences = try XCTUnwrap(report["preferences"] as? [String: Any])
            XCTAssertEqual(preferences["interfaceLanguage"] as? String, "zh")
            XCTAssertEqual(preferences["appearance"] as? String, "dark")
            let assignment = try XCTUnwrap((report["assignments"] as? [[String: Any]])?.first)
            XCTAssertEqual(assignment["date"] as? String, plan.date)
            XCTAssertEqual(assignment["lesson"] as? String, plan.lesson.title)
            XCTAssertEqual(assignment["lessonTextOutcomes"] as? [String], ["markedRead"])
            XCTAssertEqual((assignment["reviewedWords"] as? [[String: Any]])?.first?["french"] as? String, reviewed.prompt)
            let form = try XCTUnwrap((assignment["checkedVerbForms"] as? [[String: Any]])?.first)
            XCTAssertEqual(form["verb"] as? String, verb.infinitive)
            XCTAssertEqual(form["enteredAnswer"] as? String, "J’ai dit déjà")
            let drills = try XCTUnwrap(assignment["vocabularyDrills"] as? [[String: Any]])
            let wordSprint = try XCTUnwrap(drills.first { $0["activity"] as? String == "Word sprint" })
            XCTAssertEqual(wordSprint["checkedCount"] as? Int, 1)
            XCTAssertEqual(wordSprint["correctCount"] as? Int, 1)
            let sprintAnswer = try XCTUnwrap((wordSprint["checkedAnswers"] as? [[String: Any]])?.first)
            XCTAssertEqual((sprintAnswer["chosenMeaning"] as? [String: String])?["zh"], question.meaning.zh)
            XCTAssertEqual((report["vocabularyMistakes"] as? [[String: Any]])?.first?["enteredAnswer"] as? String, "练习 déjà")
            XCTAssertEqual(store.replica.entries, stateBefore)

            let backupAfter = try JSONEncoder().encode(store.backupReplica(store.replica))
            let legacy = try JSONDecoder().decode(Replica.self, from: backupAfter)
            XCTAssertEqual(legacy.entries, try JSONDecoder().decode(Replica.self, from: backupBefore).entries)
            let encodedEntries = try XCTUnwrap(try object(backupAfter)["entries"] as? [String: [String: Any]])
            let value = try XCTUnwrap(encodedEntries["saved/\(saved.id)"]?["value"] as? String)
            XCTAssertEqual(try JSONDecoder().decode(Word.self, from: XCTUnwrap(Data(base64Encoded: value))), saved)
            XCTAssertNil(encodedEntries["apple-sync/relaunch-profile"])
        }
    }

    @MainActor
    func testProfileSwitchAndResetFencePreparedExportsAndNeverIncludeOtherProgress() throws {
        try withStore { store, _ in
            let guestGeneration = store.generation
            let guestPlan = try XCTUnwrap(store.plan)
            let guestWord = try XCTUnwrap(guestPlan.words.first)
            store.save(guestWord)
            let awaiting = try store.readableStudyExport(expectedGeneration: guestGeneration)
            let preparedGuest = try awaiting.prepare()
            try store.activate("other-profile-private")
            XCTAssertThrowsError(try awaiting.prepare()) { XCTAssertTrue($0 is CancellationError) }
            XCTAssertThrowsError(try preparedGuest.contents()) { XCTAssertTrue($0 is CancellationError) }
            XCTAssertThrowsError(try store.readableStudyExport(expectedGeneration: guestGeneration))
            let newProfile = try object(prepared(in: store).contents())
            XCTAssertTrue(try XCTUnwrap(newProfile["savedWords"] as? [[String: Any]]).isEmpty)

            let plan = try XCTUnwrap(store.plan)
            let word = try XCTUnwrap(plan.words.first)
            let assignment = try XCTUnwrap(store.assignment)
            XCTAssertTrue(store.review(word))
            store.checkDrillAnswer(word, given: "before reset sentinel", sessionKey: assignment.drillPrefix + "recall",
                                   index: 0, in: assignment)
            let previous = try prepared(in: store)
            store.resetProgress(expectedGeneration: store.generation)
            XCTAssertThrowsError(try previous.contents()) { XCTAssertTrue($0 is CancellationError) }
            let data = try prepared(in: store).contents()
            let text = try XCTUnwrap(String(data: data, encoding: .utf8))
            XCTAssertFalse(text.contains("other-profile-private"))
            XCTAssertFalse(text.contains("before reset sentinel"))
            XCTAssertFalse(text.contains(store.epoch))
            let current = try object(data)
            XCTAssertTrue(try XCTUnwrap(current["vocabularyMistakes"] as? [[String: Any]]).isEmpty)
            let row = try XCTUnwrap((current["assignments"] as? [[String: Any]])?.first)
            XCTAssertTrue(try XCTUnwrap(row["reviewedWords"] as? [[String: Any]]).isEmpty)
        }
    }

    @MainActor
    func testMalformedIncludedAnswersAbortWithoutChangingStudyAndCanBeRetried() throws {
        try withStore { store, directory in
            let assignment = try XCTUnwrap(store.assignment)
            let key = assignment.drillPrefix + "recall/answer/0"
            XCTAssertTrue(store.set(key, "not a checked answer"))
            let file = directory.appendingPathComponent(StudyStore.digest("guest") + ".json")
            let persisted = try Data(contentsOf: file)
            let original = store.replica.entries
            XCTAssertThrowsError(try prepared(in: store))
            XCTAssertEqual(try Data(contentsOf: file), persisted)
            XCTAssertEqual(store.replica.entries, original)
            let word = try XCTUnwrap(store.plan?.words.first)
            XCTAssertTrue(store.set(key, DrillAnswer(given: word.prompt, expected: word.prompt, correct: true, word: word)))
            let report = try object(prepared(in: store).contents())
            let row = try XCTUnwrap((report["assignments"] as? [[String: Any]])?.first)
            let drill = try XCTUnwrap((row["vocabularyDrills"] as? [[String: Any]])?.first)
            XCTAssertEqual(drill["correctCount"] as? Int, 1)
        }
    }

    @MainActor
    func testSharedOutcomesExportWithoutInventingTypedAnswersOrRevealingActivityIDs() throws {
        try withStore { store, _ in
            let plan = try XCTUnwrap(store.plan)
            let form = try XCTUnwrap(plan.prompts.first)
            let first = UUID().uuidString
            let second = UUID().uuidString
            let key = "\(store.prefix)/apple-activity/\(plan.id)/"
            XCTAssertTrue(store.set(key + first, CloudProjection.AppleActivity(item: .verb(form.id), positive: true, parents: [])))
            XCTAssertTrue(store.set(key + second, CloudProjection.AppleActivity(item: .verb(form.id), positive: false, parents: [])))
            let data = try prepared(in: store).contents()
            let row = try XCTUnwrap((try object(data)["assignments"] as? [[String: Any]])?.first)
            let check = try XCTUnwrap((row["checkedVerbForms"] as? [[String: Any]])?.first)
            XCTAssertEqual(check["recordedOutcomes"] as? [String], ["correct", "incorrect"])
            XCTAssertNil(check["enteredAnswer"])
            XCTAssertNil(check["enteredAnswerCorrect"])
            let text = try XCTUnwrap(String(data: data, encoding: .utf8))
            XCTAssertFalse(text.contains(first) || text.contains(second) || text.contains(form.id))
        }
    }

    @MainActor
    private func prepared(in store: StudyStore) throws -> ReadableStudyExport.Prepared {
        try store.readableStudyExport(expectedGeneration: store.generation).prepare()
    }

    private func object(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @MainActor
    private func withStore(_ verify: (StudyStore, URL) throws -> Void) throws {
        let suite = "AtelierReadableExport-\(UUID().uuidString)"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set("private-device-sentinel", forKey: "replicaDevice")
        defer {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suite)
        }
        try verify(StudyStore(directory: directory, defaults: defaults, now: { Date(timeIntervalSince1970: 1_800_000_000) }),
                   directory)
    }
}
