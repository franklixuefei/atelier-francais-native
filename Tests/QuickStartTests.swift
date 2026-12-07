import XCTest
@testable import AtelierCore

final class QuickStartTests: XCTestCase {
    @MainActor func testFreshWelcomeCanBeClaimedOnlyOnceAndDoesNotChangeAssignment() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierQuickStart-\(UUID().uuidString)")
        let suite = "AtelierQuickStart-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }
        let firstLaunch = StudyStore(directory: directory, defaults: defaults)
        let original = try XCTUnwrap(firstLaunch.plan)
        let originalEntries = firstLaunch.replica.entries
        XCTAssertTrue(firstLaunch.offersQuickStart)
        XCTAssertFalse(firstLaunch.hasWork)

        XCTAssertTrue(firstLaunch.claimFirstLaunchWelcome())
        XCTAssertFalse(firstLaunch.claimFirstLaunchWelcome(), "A second window cannot present it again")
        XCTAssertEqual(firstLaunch.replica.entries, originalEntries)
        let skipped = StudyStore(directory: directory, defaults: defaults)
        XCTAssertFalse(skipped.claimFirstLaunchWelcome())
        XCTAssertEqual(skipped.plan, original)
        XCTAssertFalse(skipped.hasWork)
    }

    @MainActor func testPriorInlineOfferDoesNotBecomeAnAutomaticWelcomeOnUpdate() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierQuickStart-\(UUID().uuidString)")
        let suite = "AtelierQuickStart-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "quickStartOffered")
        defaults.set("previous-install", forKey: "replicaDevice")
        let updated = StudyStore(directory: directory, defaults: defaults)
        XCTAssertFalse(updated.claimFirstLaunchWelcome())
        XCTAssertEqual(defaults.object(forKey: "quickStartOffered") as? Bool, true)
        XCTAssertFalse(updated.hasWork)
    }

    @MainActor func testReplayingTheSampleWithOrWithoutMotionCannotChangeRealProgress() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierQuickStart-\(UUID().uuidString)")
        let suite = "AtelierQuickStart-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }
        let store = StudyStore(directory: directory, defaults: defaults)
        let plan = try XCTUnwrap(store.plan)
        let assignment = try XCTUnwrap(store.assignment)
        let realWords = Array(plan.words.prefix(2))
        XCTAssertEqual(realWords.map(\.prompt), ["bonjour", "le prénom"])
        store.review(realWords[0], in: assignment)
        let priorEntries = store.replica.entries

        for reduceMotion in [false, true] {
            var replay = QuickStartSample.first
            XCTAssertEqual(replay.prompt, realWords[0].prompt)
            XCTAssertEqual(replay.reviewed, 0)
            XCTAssertEqual(replay.review(reduceMotion: reduceMotion), reduceMotion ? .immediate : .crossfade)
            XCTAssertEqual(replay.prompt, realWords[1].prompt)
            XCTAssertEqual(replay.reviewed, 1)
            XCTAssertEqual(replay.cardNumber, 2)
            XCTAssertNil(replay.review(reduceMotion: reduceMotion))
        }
        XCTAssertEqual(store.replica.entries, priorEntries)
        XCTAssertEqual(store.assignment, assignment)
        XCTAssertEqual(store.nextWordIndex(in: plan), 1)
    }

    @MainActor func testGuestBrowsingDoesNotDismissTheGuideButCompletingARealCardDoes() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierQuickStart-\(UUID().uuidString)")
        let suite = "AtelierQuickStart-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }
        let store = StudyStore(directory: directory, defaults: defaults)
        let plan = try XCTUnwrap(store.plan)
        let assignment = try XCTUnwrap(store.assignment)
        store.touch(.vocab, in: assignment)
        XCTAssertTrue(store.offersQuickStart)
        XCTAssertFalse(store.hasWork)
        store.review(try XCTUnwrap(plan.words.first), in: assignment)

        let resumed = StudyStore(directory: directory, defaults: defaults)
        XCTAssertFalse(resumed.offersQuickStart)
        XCTAssertEqual(resumed.plan?.id, plan.id)
        XCTAssertEqual(resumed.nextWordIndex(in: plan), 1)
    }

    @MainActor func testAnExistingProfileWithoutTheGuidePreferenceDoesNotGetPrompted() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierQuickStart-\(UUID().uuidString)")
        let existingSuite = "AtelierQuickStart-\(UUID().uuidString)"
        let newSuite = "AtelierQuickStart-\(UUID().uuidString)"
        let existing = try XCTUnwrap(UserDefaults(suiteName: existingSuite))
        let fresh = try XCTUnwrap(UserDefaults(suiteName: newSuite))
        defer {
            try? FileManager.default.removeItem(at: directory)
            existing.removePersistentDomain(forName: existingSuite)
            fresh.removePersistentDomain(forName: newSuite)
        }
        let installed = StudyStore(directory: directory, defaults: existing)
        let updated = StudyStore(directory: directory, defaults: fresh)
        XCTAssertEqual(updated.plan, installed.plan)
        XCTAssertFalse(updated.offersQuickStart)
    }

    @MainActor func testVoiceInvitationClearsWhenTheCatalogHasAnInstalledFrenchVoice() async {
        XCTAssertTrue(StudyStore.needsQuickStartVoiceSetup(.noFrenchVoices))
        XCTAssertTrue(StudyStore.needsQuickStartVoiceSetup(.noAutomaticFranceVoice))
        XCTAssertFalse(StudyStore.needsQuickStartVoiceSetup(.ready(voiceID: "french")))
        XCTAssertFalse(StudyStore.needsQuickStartVoiceSetup(.selectedVoiceUnavailable(identifier: "old-voice")))
        XCTAssertFalse(StudyStore.needsQuickStartVoiceSetup(.invalidPreferredLocale("en")))
    }
}
