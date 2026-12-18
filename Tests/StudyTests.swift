import XCTest
@testable import AtelierCore

final class StudyTests: XCTestCase {
    func testExtraVocabularyNeverRepeatsOrInventsWordsForAShortOrEmptyLesson() throws {
        var lesson = try XCTUnwrap(Curriculum.load().lessons.first)
        let word = try XCTUnwrap(lesson.words.first)
        let reading = Reading(sceneID: "test", title: "", level: "A1", sentences: [], learnerCount: 0)
        lesson.words = [word, word]
        var plan = DayPlan(id: "test", date: "2026-01-01", pathID: "test", lesson: lesson, words: [word],
                           prompts: [], vocabGoal: 100, verbGoal: 1, reading: reading)
        XCTAssertEqual(plan.extendingVocabulary(), plan)
        plan.lesson.words = []
        plan.words = []
        XCTAssertTrue(plan.remainingWords.isEmpty)
        XCTAssertEqual(plan.extendingVocabulary(), plan)
    }

    func testBundledIPAIncludesEachExactPromptAndOlderWordSnapshots() throws {
        let course = try Curriculum.load()
        XCTAssertEqual(course.words.count, 87)
        for word in course.words {
            let ipa = try XCTUnwrap(course.ipa(for: word), word.id)
            XCTAssertFalse(ipa.isEmpty)
        }
        let ami = try XCTUnwrap(course.words.first { $0.id == "original/a1-01:ami" })
        let snapshot = try JSONDecoder().decode(Word.self, from: JSONEncoder().encode(ami))
        XCTAssertEqual(snapshot.prompt, "l'ami")
        XCTAssertEqual(course.ipa(for: snapshot), "/lami/")

        let pain = try XCTUnwrap(course.words.first { $0.id == "original/a1-02:pain" })
        let nasalIPA = try XCTUnwrap(course.ipa(for: pain))
        XCTAssertEqual(nasalIPA, "/lə pɛ\u{0303}/")
        XCTAssertTrue(nasalIPA.unicodeScalars.contains("\u{0303}"))

        let expression = try XCTUnwrap(course.words.first { $0.id == "b1-starter/b1-01:cest-pourquoi" })
        XCTAssertEqual(expression.prompt, "c’est pourquoi")
        XCTAssertEqual(course.ipa(for: expression), "/sɛ puʁkwa/")
        var renamed = expression
        renamed.fr = "c'est pourquoi"
        XCTAssertNil(course.ipa(for: renamed))
        var imported = ami
        imported.id = "imported/lesson:ami"
        XCTAssertNil(course.ipa(for: imported))
    }

    func testStaleDuplicateOrMalformedPronunciationsDoNotHideValidEntries() throws {
        let course = try Curriculum.load()
        let ami = try XCTUnwrap(course.words.first { $0.id == "original/a1-01:ami" })
        let pain = try XCTUnwrap(course.words.first { $0.id == "original/a1-02:pain" })
        let bonjour = try XCTUnwrap(course.words.first { $0.id == "original/a1-01:bonjour" })
        let valid = VocabularyPronunciation(id: ami.id, prompt: ami.prompt, ipa: "/lami/")
        let stale = VocabularyPronunciation(id: pain.id, prompt: "un pain", ipa: "/œ̃ pɛ̃/")
        let malformed = VocabularyPronunciation(id: bonjour.id, prompt: bonjour.prompt, ipa: "/bɔ̃ʒuʁ/ · //")
        let unknown = VocabularyPronunciation(id: "imported:ami", prompt: ami.prompt, ipa: "/lami/")
        let index = VocabularyPronunciation.index([valid, stale, malformed, unknown], words: course.words)
        XCTAssertEqual(index.keys.sorted(), [ami.id])
        XCTAssertTrue(VocabularyPronunciation.index([valid, valid], words: course.words).isEmpty)
    }

    func testDailyGoalInputDistinguishesInvalidFromOverflowingText() {
        XCTAssertEqual(DailyGoal.parse(" 45 "), .success(45))
        XCTAssertEqual(DailyGoal.parse("００４５"), .success(45))
        XCTAssertEqual(DailyGoal.parse(String(Int.max)), .success(Int.max))
        let overflow = String(UInt(Int.max) + 1)
        XCTAssertEqual(DailyGoal.parse(overflow), .failure(.tooLarge))
        XCTAssertEqual(DailyGoal.parse(String(Int.max) + "0"), .failure(.tooLarge))
        for input in ["", "0", "-1", "2.5", "1e3", "1,000", "１２ab", overflow + "x"] {
            XCTAssertEqual(DailyGoal.parse(input), .failure(.notPositiveInteger), input)
        }
    }

    func testAssignmentDoesNotRepeatWordsOrVerbFormsWhenTheRequestedGoalIsLarge() throws {
        var lesson = try XCTUnwrap(Curriculum.load().lessons.first)
        let originalWords = lesson.words.map(\.id)
        let originalVerbs = lesson.verbs
        lesson.words.insert(try XCTUnwrap(lesson.words.first), at: 1)
        lesson.verbs.insert(try XCTUnwrap(lesson.verbs.first), at: 1)
        XCTAssertEqual(StudyPlanner.words(lesson, count: Int.max).map(\.id), originalWords)
        let prompts = StudyPlanner.prompts(lesson, count: Int.max)
        XCTAssertEqual(prompts.count, originalVerbs.count * 6)
        XCTAssertEqual(Set(prompts).count, prompts.count)
        XCTAssertEqual(prompts.prefix(originalVerbs.count).map(\.verbID), originalVerbs)
    }

    func testReadingRangesMoveBetweenEqualExcerptsWithoutMatchingText() throws {
        let passage = ReadingPassage(paragraphs: [
            ["\n🗼 [[l’e\u{301}cole|ecole]]", "[[l’e\u{301}cole|ecole]]"],
            ["\n🗼 [[l’e\u{301}cole|ecole]]", "[[l’e\u{301}cole|ecole]]"]
        ], separator: "\n\n")
        let first = try XCTUnwrap(passage.excerpts.first)
        XCTAssertEqual(first.plain, "\n🗼 l’e\u{301}cole l’e\u{301}cole")
        XCTAssertEqual(first.links.map(\.wordID), ["ecole", "ecole"])
        let linkRange = try XCTUnwrap(first.links.first?.range)
        XCTAssertEqual((first.plain as NSString).substring(with: linkRange), "l’e\u{301}cole")
        let secondOffset = first.plain.utf16.count + 2
        let secondRange = NSRange(location: secondOffset + linkRange.location, length: linkRange.length)
        XCTAssertEqual(passage.highlight(for: linkRange, excerpt: nil), .init(excerpt: 0, range: linkRange))
        XCTAssertEqual(passage.highlight(for: secondRange, excerpt: nil), .init(excerpt: 1, range: linkRange))
        XCTAssertEqual(passage.highlight(for: linkRange, excerpt: 1), .init(excerpt: 1, range: linkRange))
        XCTAssertNil(passage.highlight(for: NSRange(location: secondOffset - 2, length: 2), excerpt: nil))
    }

    func testReadingHighlightClampsToGraphemesAndRejectsInvalidUTF16Ranges() throws {
        let passage = ReadingPassage(paragraphs: [["[[cafe\u{301}|cafe]] 🗼"], ["encore"]], separator: " ")
        let combiningAccent = NSRange(location: 4, length: 1)
        let surrogate = NSRange(location: 7, length: 1)
        XCTAssertEqual(passage.highlight(for: combiningAccent, excerpt: 0)?.range, NSRange(location: 3, length: 2))
        XCTAssertEqual(passage.highlight(for: surrogate, excerpt: 0)?.range, NSRange(location: 6, length: 2))
        XCTAssertNil(passage.highlight(for: NSRange(location: NSNotFound, length: 1), excerpt: nil))
        XCTAssertNil(passage.highlight(for: NSRange(location: 0, length: Int.max), excerpt: nil))
        XCTAssertNil(passage.highlight(for: NSRange(location: 0, length: 1), excerpt: 2))
        XCTAssertNil(passage.highlight(for: NSRange(location: 0, length: 0), excerpt: 1))
    }

    func testResumeUsesLastUnfinishedActivityAndExactQueue() throws {
        let course = try Curriculum.load()
        let lesson = course.lessons.first { $0.id == "original/a1-01" }!
        let reading = try ReadingEngine.generate(curriculum: course, level: "A1", candidates: [], seed: 0)
        let plan = DayPlan(id: "day", date: "2026-12-06", pathID: "original/a1", lesson: lesson,
                           words: Array(lesson.words.prefix(2)), prompts: StudyPlanner.prompts(lesson, count: 3),
                           vocabGoal: 2, verbGoal: 3, reading: reading)
        XCTAssertEqual(StudyPlanner.resume(plan: plan, reviewed: [plan.words[0].id], answered: [],
                                          textDone: false, readingDone: false, last: .reading), .reading)
        XCTAssertEqual(StudyPlanner.resume(plan: plan, reviewed: Set(plan.words.map(\.id)),
                                          answered: Set(plan.prompts.map(\.id)), textDone: true, readingDone: true, last: .verbs), nil)
        XCTAssertEqual(plan.words.first { !Set([plan.words[0].id]).contains($0.id) }?.id, plan.words[1].id)
    }
    func testMissedDatesAdvanceOnlyOneLessonAndPathEndDoesNotWrap() throws {
        let path = LearningPath(id: "a1", label: Translation(en: "", zh: ""), lessons: ["one", "two"])
        XCTAssertEqual(try StudyPlanner.nextLesson(path: path, position: PathPosition(lessonID: "one", date: "2026-01-01"), date: "2026-12-06"), "two")
        XCTAssertNil(try StudyPlanner.nextLesson(path: path, position: PathPosition(lessonID: "two", date: "2026-01-01"), date: "2026-12-06"))
        XCTAssertEqual(try StudyPlanner.nextLesson(path: path, position: PathPosition(lessonID: "two", date: nil), date: "2026-12-06"), "two")
        XCTAssertThrowsError(try StudyPlanner.nextLesson(path: path, position: PathPosition(lessonID: "removed", date: nil), date: "2026-12-06"))
    }
    func testOfflineFieldsMergeCommutativelyAndIdempotently() throws {
        var a = Replica(), b = Replica()
        let time = Date(timeIntervalSince1970: 10)
        try a.set("word/bonjour", true, device: "A", now: time)
        try b.set("verb/etre:0", "suis", device: "B", now: time)
        var left = a, right = b
        left.merge(b); right.merge(a)
        XCTAssertEqual(left.entries, right.entries)
        left.merge(left)
        XCTAssertEqual(left.entries, right.entries)
        XCTAssertEqual(try left.get("word/bonjour", as: Bool.self), true)
        XCTAssertEqual(try left.get("verb/etre:0", as: String.self), "suis")
    }
    func testUndoAndSavedWordTombstonesSurviveStaleDevice() throws {
        var a = Replica()
        try a.set("read/day", true, device: "A", now: Date(timeIntervalSince1970: 10))
        try a.set("saved/word", "bonjour", device: "A", now: Date(timeIntervalSince1970: 10))
        let stale = a
        try a.set("read/day", false, device: "A", now: Date(timeIntervalSince1970: 11))
        a.delete("saved/word", device: "A", now: Date(timeIntervalSince1970: 11))
        a.merge(stale)
        XCTAssertEqual(try a.get("read/day", as: Bool.self), false)
        XCTAssertNil(try a.get("saved/word", as: String.self))
        XCTAssertNotNil(a.entries["saved/word"])
    }
    func testLogicalClockHandlesRollbackAndObservedRemoteTime() throws {
        var a = Replica(), remote = Replica()
        try remote.set("remote", true, device: "B", now: Date(timeIntervalSince1970: 1000))
        a.merge(remote)
        try a.set("mine", true, device: "A", now: Date(timeIntervalSince1970: 1))
        XCTAssertGreaterThan(a.entries["mine"]!.stamp, remote.entries["remote"]!.stamp)
        try a.set("mine", false, device: "A", now: Date(timeIntervalSince1970: 0))
        XCTAssertEqual(try a.get("mine", as: Bool.self), false)
    }
    func testResetEpochDoesNotResurrectProgressFromOfflineReplica() throws {
        var state = Replica()
        try state.set("study/initial/review/bonjour", true, device: "A")
        let offline = state
        try state.set("progress/epoch", "new", device: "A")
        state.merge(offline)
        let epoch = try XCTUnwrap(state.get("progress/epoch", as: String.self))
        XCTAssertNil(try state.get("study/\(epoch)/review/bonjour", as: Bool.self))
        XCTAssertEqual(try state.get("study/initial/review/bonjour", as: Bool.self), true)
    }
    func testCheckedDrillSurvivesSerializationWithoutDuplicateMistake() throws {
        var state = Replica()
        let result = DrillAnswer(given: "cafe", expected: "le café", correct: false, word: nil)
        try state.set("drill/answer/0", result, device: "A")
        try state.set("mistake/attempt-0", result, device: "A")
        let restored = try JSONDecoder().decode(Replica.self, from: JSONEncoder().encode(state))
        XCTAssertFalse(try XCTUnwrap(restored.get("drill/answer/0", as: DrillAnswer.self)).correct)
        var merged = restored
        merged.merge(state)
        XCTAssertEqual(merged.entries.keys.filter { $0.hasPrefix("mistake/") }.count, 1)
    }
    func testAnswerNormalizationKeepsAccentsAndRequiredElision() throws {
        XCTAssertEqual(French.normalize(" L ’ ami ! "), French.normalize("l'ami"))
        XCTAssertNotEqual(French.normalize("le café"), French.normalize("le cafe"))
        let verbs = try Curriculum.load().verbs
        let aimer = try XCTUnwrap(verbs.first { $0.id == "aimer" })
        XCTAssertTrue(aimer.accepts("j'aime", person: 0))
        XCTAssertTrue(aimer.accepts("aime", person: 0))
        XCTAssertFalse(aimer.accepts("je aime", person: 0))
        let etre = try XCTUnwrap(verbs.first { $0.id == "etre" })
        XCTAssertTrue(etre.accepts("elle est", person: 2))
        XCTAssertFalse(etre.accepts("etes", person: 4))
    }
    func testReadingsAreActualScenesWithNoUnfilledTokensAndDifferentSwitch() throws {
        let course = try Curriculum.load()
        for level in ["A1", "A2", "B1"] {
            let initial = try ReadingEngine.generate(curriculum: course, level: level, candidates: course.words, seed: 0)
            let next = try ReadingEngine.generate(curriculum: course, level: level, candidates: course.words, seed: 1,
                                                  excluding: French.normalize(initial.plain))
            XCTAssertFalse(initial.plain.contains("{"))
            XCTAssertFalse(next.plain.contains("{"))
            XCTAssertNotEqual(French.normalize(initial.plain), French.normalize(next.plain))
            XCTAssertEqual(initial.level, level == "B1" ? "A2" : level)
            XCTAssertNotNil(ReadingEngine.translations(for: initial, curriculum: course))
            XCTAssertNotNil(ReadingEngine.translations(for: next, curriculum: course))
        }
    }

    func testDailyTranslationCatalogCoversAllBundledSceneFallbacks() throws {
        var course = try Curriculum.load()
        let scenes = course.scenes
        XCTAssertEqual(scenes.count, 6)
        XCTAssertEqual(scenes.reduce(0) { $0 + $1.sentences.count }, 47)
        for scene in scenes {
            course.scenes = [scene]
            let reading = try ReadingEngine.generate(curriculum: course, level: scene.level, candidates: [], seed: 0)
            let translation = try XCTUnwrap(ReadingEngine.translations(for: reading, curriculum: course), scene.id)
            XCTAssertEqual(reading.translationSnapshot, .translated(translation))
            XCTAssertEqual(translation.count, scene.sentences.count)
            XCTAssertTrue(translation.allSatisfy { !$0.en.isEmpty && !$0.zh.isEmpty })
            var legacy = reading
            legacy.translationSnapshot = nil
            XCTAssertEqual(ReadingEngine.translations(for: legacy, curriculum: course), translation, scene.id)
        }
    }

    func testDailyTranslationFollowsTheExactSelectedFrenchFillsAndContext() throws {
        var course = try Curriculum.load()
        let scenes = course.scenes
        let words = Dictionary(uniqueKeysWithValues: course.words.map { ($0.id, $0) })
        course.scenes = [try XCTUnwrap(scenes.first { $0.id == "petit-dejeuner" })]
        let candidates = try ["original/a1-03:the", "original/a1-02:pomme", "original/a1-03:eau"].map { try XCTUnwrap(words[$0]) }
        let starter = try ReadingEngine.generate(curriculum: course, level: "A1", candidates: candidates, seed: 0)
        XCTAssertEqual(starter.learnerCount, 3)
        XCTAssertEqual(starter.sentences[1], "Dans la cuisine, elle prépare [[du thé|original/a1-03:the]] et elle mange [[une pomme|original/a1-02:pomme]].")
        XCTAssertEqual(starter.sentences[5], "« Non merci, je préfère [[l’eau|original/a1-03:eau]]. »")
        let translations = try XCTUnwrap(ReadingEngine.translations(for: starter, curriculum: course))
        XCTAssertEqual(translations[1], Translation(en: "In the kitchen, she makes some tea and eats an apple.", zh: "她在厨房准备茶，还吃了一个苹果。"))
        XCTAssertEqual(translations[5], Translation(en: "“No, thanks. I prefer water.”", zh: "“不了，谢谢。我更喜欢喝水。”"))
        let roundTrip = try JSONDecoder().decode(Reading.self, from: JSONEncoder().encode(starter))
        XCTAssertEqual(roundTrip, starter)

        course.scenes = [try XCTUnwrap(scenes.first { $0.id == "rendez-vous" })]
        let meetingWords = try ["original/a1-03:cafe", "original/a2-03:cle"].map { try XCTUnwrap(words[$0]) }
        let meeting = try ReadingEngine.generate(curriculum: course, level: "B1", candidates: meetingWords, seed: 0)
        XCTAssertEqual(meeting.level, "A2")
        XCTAssertTrue(meeting.sentences[2].contains("[[le café|original/a1-03:cafe]]"))
        XCTAssertTrue(meeting.sentences[4].contains("[[sa clé|original/a2-03:cle]]"))
        let meetingTranslations = try XCTUnwrap(ReadingEngine.translations(for: meeting, curriculum: course))
        XCTAssertTrue(meetingTranslations[2].en.contains("in front of the café"))
        XCTAssertTrue(meetingTranslations[2].zh.contains("咖啡馆前面"))
        XCTAssertTrue(meetingTranslations[4].en.contains("her key"))
        XCTAssertTrue(meetingTranslations[4].zh.contains("自己的钥匙"))
    }

    func testDailyTranslationLegacyMatchingRefusesChangedFrenchOrUnknownFills() throws {
        var course = try Curriculum.load()
        course.scenes = [try XCTUnwrap(course.scenes.first { $0.id == "petit-dejeuner" })]
        let tea = try XCTUnwrap(course.words.first { $0.id == "original/a1-03:the" })
        let exact = try ReadingEngine.generate(curriculum: course, level: "A1", candidates: [tea], seed: 0)
        var frenchOnly = exact
        frenchOnly.translationSnapshot = nil
        let originalJSON = try JSONEncoder().encode(frenchOnly)
        XCTAssertNil((try JSONSerialization.jsonObject(with: originalJSON) as? [String: Any])?["translationSnapshot"])
        let legacy = try JSONDecoder().decode(Reading.self, from: originalJSON)
        XCTAssertEqual(ReadingEngine.translations(for: legacy, curriculum: course),
                       try XCTUnwrap(ReadingEngine.translations(for: exact, curriculum: course)))

        var changed = legacy
        changed.sentences[0] = "Ce matin, Marie se lève tard."
        XCTAssertNil(ReadingEngine.translations(for: changed, curriculum: course))
        changed = legacy
        changed.sentences[4] = changed.sentences[4].replacingOccurrences(of: "du thé|original/a1-03:the", with: "du café|original/a1-03:cafe")
        XCTAssertNotEqual(changed.sentences, legacy.sentences)
        XCTAssertNil(ReadingEngine.translations(for: changed, curriculum: course))
        changed = exact
        changed.translationSnapshot = .translated([Translation(en: "Only one sentence", zh: "只有一句")])
        XCTAssertNil(ReadingEngine.translations(for: changed, curriculum: course))

        var imported = tea
        imported.id = "learner-pack/lesson:tea"
        let custom = try ReadingEngine.generate(curriculum: course, level: "A1", candidates: [imported], seed: 0)
        XCTAssertTrue(custom.sentences[1].contains("[[du thé|learner-pack/lesson:tea]]"))
        XCTAssertEqual(custom.plain, exact.plain)
        XCTAssertEqual(custom.translationSnapshot, .unavailable)
        XCTAssertNil(ReadingEngine.translations(for: custom, curriculum: course))
        var legacyCustom = custom
        legacyCustom.translationSnapshot = nil
        XCTAssertNil(ReadingEngine.translations(for: legacyCustom, curriculum: course))

        var alteredSnapshot = tea
        alteredSnapshot.meaning.en = "uncurated sense"
        let unavailable = try ReadingEngine.generate(curriculum: course, level: "A1", candidates: [alteredSnapshot], seed: 0)
        XCTAssertEqual(unavailable.sentences, exact.sentences)
        XCTAssertEqual(unavailable.translationSnapshot, .unavailable)
        XCTAssertNil(ReadingEngine.translations(for: unavailable, curriculum: course))
    }

    func testCurriculumHasResolvableGrammarAndVerbReferences() throws {
        let course = try Curriculum.load()
        for lesson in course.lessons {
            for id in lesson.verbs { XCTAssertTrue(course.verbs.contains { $0.id == id }, id) }
            for id in lesson.grammar { XCTAssertTrue(course.grammar.contains { $0.id == id }, id) }
            XCTAssertFalse(lesson.text.plain.contains("[["))
        }
    }

    func testBundledVerbTranslationsCoverEachPersonAndLegacyVerbsStillDecode() throws {
        var course = try Curriculum.load()
        XCTAssertEqual(course.verbs.count, 34)
        XCTAssertEqual(course.verbs.compactMap(\.presentTranslations).flatMap { $0 }.count, 204)
        let faire = try XCTUnwrap(course.verbs.first { $0.infinitive == "faire" })
        XCTAssertEqual(faire.spoken(1), "tu fais")
        XCTAssertEqual(faire.presentTranslation(1)?.en, "You do / You make")
        XCTAssertEqual(faire.presentTranslation(1)?.zh, "你做／你制作")
        XCTAssertEqual(faire.spoken(2), "il fait")
        XCTAssertEqual(faire.presentTranslation(2)?.en, "He does / He makes")

        var legacyJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(faire)) as? [String: Any])
        legacyJSON.removeValue(forKey: "presentTranslations")
        let legacy = try JSONDecoder().decode(Verb.self, from: JSONSerialization.data(withJSONObject: legacyJSON))
        XCTAssertEqual(legacy.spoken(2), faire.spoken(2))
        XCTAssertNil(legacy.presentTranslation(2))
        course.verbs[0] = legacy
        XCTAssertNoThrow(try course.validate())
        XCTAssertThrowsError(try course.validate(requirePresentTranslations: true))
        course.verbs[0].presentTranslations = [Translation(en: "Incomplete", zh: "不完整")]
        XCTAssertThrowsError(try course.validate())
    }

    func testEnglishConjugationDisambiguatesBothSecondPersonsWithAuthoredSenses() throws {
        let course = try Curriculum.load()
        let informal = Verb.Person.secondSingular.rawValue
        let pluralOrFormal = Verb.Person.secondPlural.rawValue
        for verb in course.verbs {
            let one = try XCTUnwrap(course.presentTranslation(for: verb, person: informal, language: "en"))
            let many = try XCTUnwrap(course.presentTranslation(for: verb, person: pluralOrFormal, language: "en"))
            XCTAssertNotEqual(one, many, verb.infinitive)
            XCTAssertTrue(one.hasPrefix("You (informal singular) "), verb.infinitive)
            XCTAssertTrue(many.hasPrefix("You (plural or formal singular) "), verb.infinitive)
            for person in Verb.Person.allCases {
                let i = person.rawValue
                XCTAssertEqual(course.presentTranslation(for: verb, person: i, language: "zh"), verb.presentTranslation(i)?.zh)
                if i != informal && i != pluralOrFormal {
                    XCTAssertEqual(course.presentTranslation(for: verb, person: i, language: "en"), verb.presentTranslation(i)?.en)
                }
            }
        }
        let succeed = try XCTUnwrap(course.verbs.first { $0.infinitive == "réussir" })
        XCTAssertEqual(course.presentTranslation(for: succeed, person: informal, language: "en"), "You (informal singular) succeed")
        XCTAssertEqual(course.presentTranslation(for: succeed, person: pluralOrFormal, language: "en"), "You (plural or formal singular) succeed")
        XCTAssertEqual(succeed.spoken(pluralOrFormal), "vous réussissez")
        let prendre = try XCTUnwrap(course.verbs.first { $0.infinitive == "prendre" })
        XCTAssertEqual(course.presentTranslation(for: prendre, person: pluralOrFormal, language: "en"),
                       "You (plural or formal singular) take / have (food or drink)")
        var newVerb = prendre
        newVerb.id = "new-tutoring-verb"
        newVerb.infinitive = "enseigner"
        newVerb.presentEnglishAddress = ["teach", "give instruction"]
        XCTAssertEqual(course.presentTranslation(for: newVerb, person: informal, language: "en"),
                       "You (informal singular) teach / give instruction")
        newVerb.presentEnglishAddress = nil
        XCTAssertEqual(course.presentTranslation(for: newVerb, person: informal, language: "en"), prendre.presentTranslation(informal)?.en)
    }

    func testEnglishGrammarGenderLabelsFollowOnlyExplicitGlossaryAnnotations() throws {
        var course = try Curriculum.load()
        let index = try XCTUnwrap(course.grammar.firstIndex { $0.id == "gender" })
        let note = course.grammar[index]
        XCTAssertEqual(note.examples[0].plain, "le marché, la gare")
        XCTAssertEqual(course.grammarExampleTranslation(in: note, index: 0, language: "en"), "the market (m), the station (f)")
        XCTAssertEqual(course.grammarExampleTranslation(in: note, index: 0, language: "zh"), "市场（阳），火车站（阴）")
        XCTAssertEqual(course.grammarExampleTranslation(in: note, index: 1, language: "en"), "a friend (m), a friend (f)")

        course.grammar[index].englishGenderExamples = [
            EnglishGenderExample(example: 0, terms: [.init(wordID: "original/a2-01:gare", meaning: "the train station")])
        ]
        XCTAssertEqual(course.grammarExampleTranslation(in: course.grammar[index], index: 0, language: "en"), "the train station (f)")
        course.grammar[index].englishGenderExamples = [
            EnglishGenderExample(example: 0, terms: [.init(wordID: "missing-reference", meaning: "unknown")])
        ]
        XCTAssertThrowsError(try course.validate())
    }

    func testSprintDistractorsAvoidOverlappingMeaningsInBothLanguages() throws {
        let target = try XCTUnwrap(try Curriculum.load().words.first)
        var en = target, zh = target, distinct = target
        en.id = "same-english"; en.meaning.zh = "另一个释义"
        zh.id = "same-chinese"; zh.meaning.en = "unrelated meaning"
        distinct.id = "distinct"; distinct.meaning = Translation(en: "an entirely different expression", zh: "特别的表达")
        var generator = SystemRandomNumberGenerator()
        let round = WordSprintRound(words: [target], pool: [en, zh, distinct].map(WordSprintRound.Choice.init),
                                    using: &generator)
        XCTAssertEqual(Set(try XCTUnwrap(round.questions[target.id]).map(\.id)), [target.id, distinct.id])
        XCTAssertEqual(round.questions.count, 1, "Distractors never become targets")
        let noAlternative = WordSprintRound(words: [target], pool: [en, zh].map(WordSprintRound.Choice.init),
                                            using: &generator)
        XCTAssertEqual(noAlternative.questions[target.id]?.map(\.id), [target.id])
    }
}
