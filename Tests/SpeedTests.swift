import XCTest
@testable import AtelierSpeech
@testable import AtelierCore

final class SpeedTests: XCTestCase {
    @MainActor func testSelectingMinimumSpeedLeavesNoSlowerShortcut() throws {
        let suite = "AtelierMinimumSpeed-\(UUID().uuidString)"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suite)
        }
        let store = StudyStore(directory: directory, defaults: defaults)
        XCTAssertTrue(store.setRequestedSpeed(.verySlow))

        XCTAssertEqual(store.requestedSpeed, .verySlow)
        XCTAssertNil(store.requestedSpeed.nextSlower)
        XCTAssertEqual(StudyStore(directory: directory, defaults: defaults).requestedSpeed, .verySlow)
    }

    @MainActor func testUnwritableSpeedSelectionDoesNotReportSuccess() throws {
        let suite = "AtelierUnwritableSpeed-\(UUID().uuidString)"
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: file)
            defaults.removePersistentDomain(forName: suite)
        }
        try Data().write(to: file)
        let store = StudyStore(directory: file, defaults: defaults)

        XCTAssertFalse(store.setRequestedSpeed(.normal))
        XCTAssertEqual(store.requestedSpeed, .normal)
        XCTAssertNotNil(store.error)
    }

    @MainActor func testSpeedPersistsThroughRelaunchResetAndMinimalCloudRoundTrip() throws {
        let suite = "AtelierSpeedTest-\(UUID().uuidString)"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suite)
        }
        let store = StudyStore(directory: directory, defaults: defaults)
        XCTAssertEqual(store.rate, 1)
        for speed in PronunciationSpeed.allCases {
            store.set("pref/rate", speed.rawValue)
            XCTAssertEqual(store.requestedSpeed, speed)
        }
        let reloaded = StudyStore(directory: directory, defaults: defaults)
        XCTAssertEqual(reloaded.rate, 2)
        reloaded.resetProgress(expectedGeneration: reloaded.generation)
        XCTAssertEqual(reloaded.rate, 2)
        let curriculum = try XCTUnwrap(store.curriculum)
        let wire = try CloudProjection.export(reloaded.replica, curriculum: curriculum)
        let received = try CloudProjection.receive(wire, curriculum: curriculum, local: Replica())
        XCTAssertEqual(try received.get("pref/rate", as: Double.self), 2)
    }
    @MainActor func testInvalidSpeedIsRejectedLocallyAndOnReceive() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierSpeedInvalid-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = StudyStore(directory: directory)
        XCTAssertThrowsError(try store.commit { try $0.set("pref/rate", 1.1, device: "test") })
        XCTAssertEqual(store.rate, 1)
        var invalid = Replica()
        try invalid.set("pref/rate", 1.1, device: "test")
        XCTAssertThrowsError(try CloudProjection.receive(invalid, curriculum: XCTUnwrap(store.curriculum), local: Replica()))
    }
    @MainActor func testVoiceSelectionStaysLocalAndPreviewUsesDeviceVoice() throws {
        let name = "AtelierVoiceTest-\(UUID().uuidString)"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: name)
        }
        let store = StudyStore(directory: directory, defaults: defaults)
        store.setVoicePreference("installed-fr-voice")
        let reloaded = StudyStore(directory: directory, defaults: defaults)
        XCTAssertEqual(reloaded.localVoiceID, "installed-fr-voice")
        XCTAssertFalse(try CloudProjection.export(reloaded.replica, curriculum: XCTUnwrap(reloaded.curriculum))
            .entries.keys.contains { $0.contains("voice") })
        try reloaded.activate("other-account")
        XCTAssertEqual(reloaded.localVoiceID, "")
        try reloaded.activate("guest")
        XCTAssertEqual(reloaded.localVoiceID, "installed-fr-voice")
        reloaded.setVoicePreference("")
        XCTAssertEqual(StudyStore(directory: directory, defaults: defaults).localVoiceID, "")
        let speech = FrenchPronunciation(driver: PickerDevice())
        XCTAssertEqual(speech.source(for: StudyStore.deviceVoicePreview), .deviceVoice)
        XCTAssertEqual(speech.source(for: "bonjour"), .deviceVoice)
    }
}
