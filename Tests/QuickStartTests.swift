import XCTest
@testable import AtelierCore

final class QuickStartTests: XCTestCase {
    @MainActor func testQuickStartCanBeSkippedAcrossLaunchesWithoutChangingTheAssignment() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierQuickStart-\(UUID().uuidString)")
        let suite = "AtelierQuickStart-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { try? FileManager.default.removeItem(at: directory); defaults.removePersistentDomain(forName: suite) }
        let firstLaunch = StudyStore(directory: directory, defaults: defaults)
        let original = try XCTUnwrap(firstLaunch.plan)
        XCTAssertTrue(firstLaunch.offersQuickStart)
        XCTAssertFalse(firstLaunch.hasWork)

        let secondLaunch = StudyStore(directory: directory, defaults: defaults)
        XCTAssertTrue(secondLaunch.offersQuickStart)
        secondLaunch.dismissQuickStart()
        let skipped = StudyStore(directory: directory, defaults: defaults)
        XCTAssertFalse(skipped.offersQuickStart)
        XCTAssertEqual(skipped.plan, original)
        XCTAssertFalse(skipped.hasWork)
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
