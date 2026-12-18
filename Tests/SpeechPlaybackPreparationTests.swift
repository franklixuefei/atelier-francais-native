@testable import AtelierSpeech
import Foundation
import Observation
import XCTest
import os
@testable import AtelierCore

private let testRecording = Recording(prompt: "le café", file: "fixture.mp3", bytes: 0, sha256: "")
private let testCredits = (english: "Synthetic fixture credit", simplifiedChinese: "合成测试鸣谢")

final class SpeechPlaybackPreparationTests: XCTestCase {
    @MainActor func testHeldListenCannotStartAfterSameScopeActivation() async throws {
        let fixture = try PlaybackFixture()
        defer { fixture.cleanUp() }
        var starts = fixture.gate.starts.makeAsyncIterator()
        let command = fixture.command(.listen)
        let drain = try XCTUnwrap(fixture.play(command, waitsForActivation: true))
        _ = await starts.next()
        try fixture.store.activate(fixture.store.scope)
        XCTAssertNotEqual(fixture.store.generation, command.profile)
        fixture.gate.complete(.success(()))
        await drain.value
        fixture.play(command)
        XCTAssertTrue(fixture.device.requests.isEmpty)
        XCTAssertNil(fixture.speech.lastText)
    }

    @MainActor func testReplayAvailabilityAndHistoryAreScopedEvenWithMatchingTextAndTarget() throws {
        let fixture = try PlaybackFixture()
        defer { fixture.cleanUp() }
        fixture.play(fixture.command(.listen))
        fixture.preparation.stop(fixture.speech)
        let oldReplay = fixture.command(.replay)
        XCTAssertTrue(fixture.canReplay(oldReplay))
        fixture.play(oldReplay)
        XCTAssertEqual(fixture.device.requests.count, 2)

        try fixture.store.activate(fixture.store.scope)
        let newReplay = fixture.command(.replay)
        XCTAssertFalse(fixture.canReplay(newReplay))
        fixture.play(oldReplay)
        XCTAssertEqual(fixture.device.requests.count, 2)
        XCTAssertNil(fixture.speech.lastText)
        XCTAssertNil(fixture.speech.playbackSource)

        fixture.play(fixture.command(.listen))
        XCTAssertTrue(fixture.canReplay(newReplay))
        fixture.play(oldReplay)
        XCTAssertEqual(fixture.device.requests.count, 3, "Old button cannot replay even identical current history")
    }

    @MainActor func testSwitchCancelsHeldReplayAndRefusesLateDeviceEvents() async throws {
        let fixture = try PlaybackFixture()
        defer { fixture.cleanUp() }
        var starts = fixture.gate.starts.makeAsyncIterator()
        let target = PronunciationTarget(scope: UUID(), excerpt: 1)
        fixture.play(fixture.command(.listen, target: target))
        let oldID = try XCTUnwrap(fixture.device.requests.last?.id)
        fixture.device.onEvent?(oldID, .willSpeak(NSRange(location: 0, length: 2)))
        XCTAssertNotNil(fixture.speech.spokenRange)
        let oldReplay = fixture.command(.replay, target: target)
        let drain = try XCTUnwrap(fixture.play(oldReplay, waitsForActivation: true))
        _ = await starts.next()

        try fixture.store.activate("test-private-profile")
        XCTAssertNil(fixture.preparation.pendingOwner)
        XCTAssertNil(fixture.speech.lastTarget)
        XCTAssertNil(fixture.speech.spokenRange)
        XCTAssertEqual(fixture.speech.playbackState, .idle)
        fixture.gate.complete(.failure(TestError.activation))
        await drain.value
        XCTAssertNil(fixture.store.error)
        XCTAssertEqual(fixture.device.requests.count, 1)

        let newText = "La suite du test."
        fixture.play(fixture.command(.listen, text: newText, target: target), speed: .requested(.fast))
        let newID = try XCTUnwrap(fixture.device.requests.last?.id)
        XCTAssertNotEqual(newID, oldID)
        XCTAssertEqual(fixture.device.requests.last?.voice, "fr")
        fixture.device.onEvent?(oldID, .willSpeak(NSRange(location: 0, length: 2)))
        fixture.device.onEvent?(oldID, .finished)
        XCTAssertNil(fixture.speech.spokenRange)
        XCTAssertEqual(fixture.speech.playbackState, .preparing)
        XCTAssertEqual(fixture.speech.lastText, newText)
        fixture.device.onEvent?(newID, .willSpeak(NSRange(location: 3, length: 5)))
        XCTAssertEqual(fixture.speech.spokenRange, NSRange(location: 3, length: 5))

        var remote = fixture.store.replica
        try remote.set("pref/rate", PronunciationSpeed.slow.rawValue, device: "test-remote",
                       now: Date().addingTimeInterval(60))
        try fixture.store.merge(remote, expectedGeneration: fixture.store.generation)
        XCTAssertEqual(fixture.store.requestedSpeed, .slow)
        XCTAssertEqual(fixture.speech.lastSpeed, .fast)
        XCTAssertEqual(fixture.device.requests.count, 2)
        XCTAssertEqual(fixture.speech.playbackState, .speaking)
    }

    @MainActor func testSwitchFencesRecordingCallbacksAndHeldDeviceHandoff() throws {
        let fixture = try PlaybackFixture(withRecording: true)
        defer { fixture.cleanUp() }
        fixture.play(fixture.command(.listen, text: "le café"), speed: .requested(.slow))
        let oldRecording = try XCTUnwrap(fixture.recordings.requests.last)
        XCTAssertEqual(fixture.speech.playbackSource, .humanRecording)
        fixture.recordings.onEvent?(oldRecording, .recordingStarted(.slow))
        XCTAssertEqual(fixture.speech.playbackState, .speaking)
        XCTAssertTrue(fixture.store.setRequestedSpeed(.fast))
        fixture.speech.updateRequestedPlaybackSpeed(.fast)
        XCTAssertEqual(fixture.recordings.speedUpdates, [.fast])
        XCTAssertEqual(fixture.speech.lastSpeed, .fast)

        fixture.recordings.holdRelease = true
        fixture.play(fixture.command(.listen), speed: .requested(.fast))
        XCTAssertEqual(fixture.speech.playbackState, .preparing)
        XCTAssertEqual(fixture.recordings.held.count, 1)
        try fixture.store.activate("new-profile")
        fixture.recordings.release()
        fixture.recordings.onEvent?(oldRecording, .recordingStarted(.slow))
        fixture.recordings.onEvent?(oldRecording, .recordingSpeedChanged(.fast))
        XCTAssertTrue(fixture.device.requests.isEmpty)
        XCTAssertNil(fixture.speech.lastText)
        XCTAssertNil(fixture.speech.spokenRange)
        XCTAssertEqual(fixture.speech.lastSpeed, .normal)
        XCTAssertEqual(fixture.speech.playbackState, .idle)
    }

    @MainActor func testDeviceSpeedSelectionLocksObservablyAtHandoffAndRejectsAnOpenMenu() async throws {
        let fixture = try PickerFixture()
        defer { fixture.cleanUp() }
        let speech = fixture.speech
        let preparation = fixture.preparation
        var activation = fixture.gate.starts.makeAsyncIterator()
        let preview = StudyStore.deviceVoicePreview
        fixture.recording.holdRelease = true
        let select = fixture.select
        let task = preparation.submit(owner: makeOwner(), speed: .requested(.normal)) {
            speech.pronounce(preview, speedChoice: $0)
        } failed: { _ in XCTFail("Unexpected activation failure") }
        _ = await activation.next()

        XCTAssertTrue(speech.canChangePlaybackSpeed)
        XCTAssertTrue(select(.slow))
        fixture.gate.complete(.success(()))
        await task.value
        XCTAssertEqual(speech.playbackState, .preparing)
        XCTAssertTrue(speech.canChangePlaybackSpeed, "The old recording has not released the speech request yet")
        XCTAssertTrue(fixture.device.requests.isEmpty)
        XCTAssertTrue(select(.fast))

        let changed = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            XCTAssertTrue(speech.canChangePlaybackSpeed)
        } onChange: {
            changed.withLock { $0 = true }
        }
        fixture.recording.release()
        let request = try XCTUnwrap(fixture.device.requests.last)
        XCTAssertEqual(request.speed, .fast)
        XCTAssertEqual(speech.playbackState, .preparing, "The driver has not reported that speech started")
        XCTAssertFalse(speech.canChangePlaybackSpeed)
        XCTAssertTrue(changed.withLock { $0 }, "Handoff must invalidate a view observing the enabled state")

        let persisted = fixture.store.replica.entries["pref/rate"]
        XCTAssertNotNil(persisted)
        XCTAssertFalse(select(.verySlow), "The action captured before handoff must not persist a new choice")
        XCTAssertEqual(fixture.store.replica.entries["pref/rate"], persisted)
        fixture.device.onEvent?(request.id, .willSpeak(NSRange(location: 0, length: 7)))
        XCTAssertEqual(speech.playbackState, .speaking)
        XCTAssertEqual(speech.spokenRange, NSRange(location: 0, length: 7))
        XCTAssertFalse(speech.canChangePlaybackSpeed)
        XCTAssertFalse(select(.veryFast))
        XCTAssertEqual(fixture.store.requestedSpeed, .fast)
        XCTAssertEqual(speech.lastSpeed, .fast)

        let restored = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            XCTAssertFalse(speech.canChangePlaybackSpeed)
        } onChange: {
            restored.withLock { $0 = true }
        }
        fixture.device.onEvent?(request.id, .finished)
        XCTAssertTrue(speech.canChangePlaybackSpeed)
        XCTAssertTrue(restored.withLock { $0 })
        XCTAssertNil(speech.spokenRange)
        XCTAssertTrue(select(.slow))
        speech.replay(speedChoice: .requested(fixture.store.requestedSpeed))
        XCTAssertEqual(fixture.device.requests.last?.speed, .slow)
        XCTAssertFalse(speech.canChangePlaybackSpeed)
    }

    @MainActor func testDefaultFormerRecordingAndPreviewShareTheDeviceVoiceSpeedLock() throws {
        let fixture = try PlaybackFixture()
        defer { fixture.cleanUp() }
        XCTAssertNil(fixture.speech.recordingCredits)
        for text in ["le café", StudyStore.deviceVoicePreview] {
            XCTAssertTrue(fixture.preparation.selectRequestedSpeed(.fast, in: fixture.store, speech: fixture.speech))
            fixture.play(fixture.command(.listen, text: text), speed: .requested(fixture.store.requestedSpeed))
            XCTAssertEqual(fixture.device.requests.last?.text, text)
            XCTAssertEqual(fixture.device.requests.last?.speed, .fast)
            XCTAssertEqual(fixture.speech.playbackSource, .deviceVoice)
            XCTAssertFalse(fixture.speech.canChangePlaybackSpeed)
            XCTAssertFalse(fixture.preparation.selectRequestedSpeed(.slow, in: fixture.store, speech: fixture.speech))
            XCTAssertEqual(fixture.store.requestedSpeed, .fast)
            fixture.preparation.stop(fixture.speech)
            XCTAssertTrue(fixture.speech.canChangePlaybackSpeed)
        }
        XCTAssertTrue(fixture.recordings.requests.isEmpty)
    }

    @MainActor func testOneCatalogMatchKeepsLiveRateWhileUnlistedPromptLocksAtSpeechHandoff() throws {
        let fixture = try PlaybackFixture(withRecording: true)
        defer { fixture.cleanUp() }
        let speech = fixture.speech
        let permitted = testRecording.prompt
        let unlisted = "bonjour"

        fixture.device.voices = []
        speech.refreshVoices()
        XCTAssertEqual(speech.recordingCredits?.english, testCredits.english)
        XCTAssertEqual(speech.recordingCredits?.simplifiedChinese, testCredits.simplifiedChinese)
        XCTAssertEqual(speech.source(for: permitted), .humanRecording)
        XCTAssertTrue(speech.canPronounce(permitted))
        XCTAssertEqual(speech.source(for: unlisted), .deviceVoice)
        XCTAssertEqual(speech.source(for: "Le café"), .deviceVoice)
        XCTAssertFalse(speech.canPronounce(unlisted))

        fixture.play(fixture.command(.listen, text: permitted))
        let recording = try XCTUnwrap(fixture.recordings.requests.first)
        XCTAssertTrue(fixture.device.requests.isEmpty)
        fixture.recordings.onEvent?(recording, .recordingStarted(.normal))
        XCTAssertTrue(speech.canChangePlaybackSpeed)
        XCTAssertTrue(fixture.preparation.selectRequestedSpeed(.fast, in: fixture.store, speech: speech))
        XCTAssertEqual(fixture.recordings.speedUpdates, [.fast])
        XCTAssertEqual(speech.lastSpeed, .fast)
        XCTAssertEqual(speech.playbackState, .speaking)

        fixture.device.voices = [.init(id: "fr", name: "Fixture", language: "fr-FR", quality: .premium)]
        speech.refreshVoices()
        XCTAssertTrue(speech.canPronounce(unlisted))
        fixture.play(fixture.command(.listen, text: unlisted), speed: .requested(fixture.store.requestedSpeed))
        XCTAssertEqual(fixture.device.requests.last?.text, unlisted)
        XCTAssertEqual(fixture.device.requests.last?.speed, .fast)
        XCTAssertEqual(fixture.recordings.requests, [recording])
        XCTAssertFalse(speech.canChangePlaybackSpeed)
        XCTAssertFalse(fixture.preparation.selectRequestedSpeed(.slow, in: fixture.store, speech: speech))
        XCTAssertEqual(fixture.store.requestedSpeed, .fast)
    }

    @MainActor func testDeviceSpeedSelectionRestoresOnTerminationAndSurvivesReplacements() throws {
        let fixture = try PickerFixture()
        defer { fixture.cleanUp() }
        let speech = fixture.speech
        let phrase = " Un passage fluide. "
        speech.pronounce(phrase, speedChoice: .requested(.normal))
        let old = try XCTUnwrap(fixture.device.requests.last?.id)
        XCTAssertFalse(speech.canChangePlaybackSpeed)
        fixture.preparation.stop(speech)
        XCTAssertTrue(speech.canChangePlaybackSpeed)
        XCTAssertEqual(speech.lastText, phrase)

        speech.replay(speedChoice: .oneShot(.slow))
        let replay = try XCTUnwrap(fixture.device.requests.last?.id)
        XCTAssertNotEqual(replay, old)
        fixture.device.onEvent?(old, .finished)
        fixture.device.onEvent?(old, .cancelled)
        XCTAssertFalse(speech.canChangePlaybackSpeed, "A stale utterance cannot unlock its replacement")
        XCTAssertEqual(speech.lastSpeed, .slow)
        XCTAssertEqual(fixture.store.requestedSpeed, .normal)
        fixture.device.onEvent?(replay, .cancelled)
        XCTAssertEqual(speech.playbackState, .failed(.interrupted))
        XCTAssertTrue(speech.canChangePlaybackSpeed)

        fixture.device.failNext = true
        speech.replay()
        XCTAssertEqual(speech.playbackState, .failed(.voiceUnavailable(identifier: "fixture-fr")))
        XCTAssertTrue(speech.canChangePlaybackSpeed)
        XCTAssertTrue(fixture.select(.fast))
        speech.replay(speedChoice: .requested(fixture.store.requestedSpeed))
        let replaced = try XCTUnwrap(fixture.device.requests.last?.id)
        XCTAssertFalse(speech.canChangePlaybackSpeed)

        speech.pronounce("le café", speedChoice: .requested(.fast))
        let recording = try XCTUnwrap(fixture.recording.requestID)
        XCTAssertEqual(speech.playbackSource, .humanRecording)
        XCTAssertEqual(speech.playbackState, .preparing)
        XCTAssertTrue(speech.canChangePlaybackSpeed)
        XCTAssertTrue(fixture.select(.moderatelyFast))
        XCTAssertEqual(fixture.recording.preparingSpeed?.value, .moderatelyFast)
        fixture.recording.onEvent?(recording, .recordingStarted(.moderatelyFast))
        fixture.device.onEvent?(replaced, .finished)
        XCTAssertEqual(speech.playbackState, .speaking)
        XCTAssertTrue(speech.canChangePlaybackSpeed)
        XCTAssertTrue(fixture.select(.veryFast))
        XCTAssertEqual(fixture.recording.speedUpdates, [.veryFast])
        XCTAssertEqual(speech.lastSpeed, .veryFast)
        XCTAssertEqual(speech.spokenRange, NSRange(location: 0, length: "le café".utf16.count))
    }

    @MainActor func testHeldListenUsesLatestLocalChoiceAndIgnoresReplicaMerge() async throws {
        let suite = "AtelierPendingSpeed-\(UUID().uuidString)"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suite)
        }
        let store = StudyStore(directory: directory, defaults: defaults)
        let gate = PreparationGate()
        var starts = gate.starts.makeAsyncIterator()
        let preparation = SpeechPlaybackPreparation(prepare: gate.prepare)
        var applied: [PronunciationSpeedChoice] = []
        let drain = preparation.submit(owner: makeOwner(), speed: .requested(store.requestedSpeed)) { choice in
            applied.append(choice)
        } failed: { _ in
            XCTFail("Preparation should succeed")
        }
        _ = await starts.next()
        XCTAssertTrue(preparation.pendingUsesRequestedSpeed)
        XCTAssertTrue(store.setRequestedSpeed(.slow))
        preparation.updatePendingRequestedSpeed(.slow)
        XCTAssertTrue(store.setRequestedSpeed(.fast))
        preparation.updatePendingRequestedSpeed(.fast)
        var remote = store.replica
        XCTAssertNoThrow(try remote.set("pref/rate", PronunciationSpeed.veryFast.rawValue, device: "test-remote",
                                       now: Date().addingTimeInterval(60)))
        XCTAssertNoThrow(try store.merge(remote, expectedGeneration: store.generation))
        XCTAssertEqual(store.requestedSpeed, .veryFast)
        XCTAssertEqual(gate.attempts, 1)
        XCTAssertEqual(applied, [])
        gate.complete(.success(()))
        await drain.value
        XCTAssertEqual(applied, [.requested(.fast)])
        XCTAssertFalse(preparation.pendingUsesRequestedSpeed)
    }

    @MainActor
    private final class PlaybackFixture {
        private let suite: String
        private let directory: URL
        private let defaults: UserDefaults
        let store: StudyStore
        let gate = PreparationGate()
        let preparation: SpeechPlaybackPreparation
        let device = PlaybackDevice()
        let recordings = PlaybackRecordings()
        let speech: FrenchPronunciation

        init(withRecording: Bool = false) throws {
            let name = "AtelierPlaybackProfile-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(name)
            suite = name
            self.defaults = defaults
            self.directory = directory
            let speech = withRecording
                ? FrenchPronunciation(driver: device, recordingPlayback: .init(catalog: [testRecording], driver: recordings,
                                                                               credits: testCredits))
                : FrenchPronunciation(driver: device)
            let preparation = SpeechPlaybackPreparation(prepare: gate.prepare)
            self.speech = speech
            self.preparation = preparation
            store = StudyStore(directory: directory, defaults: defaults, onProfileChange: {
                preparation.profileChanged(speech)
            })
        }

        func cleanUp() {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suite)
        }

        func command(_ action: SpeechPlaybackPreparation.Command.Action, text: String = "Un passage de test.",
                     target: PronunciationTarget? = nil) -> SpeechPlaybackPreparation.Command {
            .init(action: action, text: text, target: target, control: UUID(), profile: store.generation)
        }

        @discardableResult
        func play(_ command: SpeechPlaybackPreparation.Command, waitsForActivation: Bool = false,
                  speed: PronunciationSpeedChoice = .requested(.normal)) -> Task<Void, Never>? {
            if waitsForActivation {
                return preparation.play(command, speed: speed, in: store, using: speech, afterActivationIf: { true })
            }
            return preparation.play(command, speed: speed, in: store, using: speech)
        }

        func canReplay(_ command: SpeechPlaybackPreparation.Command) -> Bool {
            preparation.matchesLast(command, in: store, using: speech)
        }
    }

    @MainActor
    private final class PlaybackDevice: SpeechDriver {
        var onEvent: (@MainActor @Sendable (UUID, SpeechEvent) -> Void)?
        var requests: [(id: UUID, text: String, voice: String, speed: PronunciationSpeed)] = []
        var voices: [FrenchVoice] = [.init(id: "fr", name: "Fixture", language: "fr-FR", quality: .premium)]

        func installedVoices() -> [FrenchVoice] { voices }

        func speak(text: String, voiceID: String, speed: PronunciationSpeed, requestID: UUID) throws(PronunciationError) {
            requests.append((requestID, text, voiceID, speed))
        }

        func stop() {}
    }

    @MainActor
    private final class PlaybackRecordings: RecordingDriver {
        var onEvent: (@MainActor @Sendable (UUID, SpeechEvent) -> Void)?
        var requests: [UUID] = []
        var speedUpdates: [PronunciationSpeed] = []
        var holdRelease = false
        var held: [@MainActor () -> Void] = []

        func play(_ recording: Recording, speedChoice: PronunciationSpeedChoice, requestID: UUID) {
            requests.append(requestID)
        }
        func updatePreparingSpeed(_ speed: PronunciationSpeed, requestID: UUID) {}
        func updateSpeed(_ speed: PronunciationSpeed, requestID: UUID) {
            speedUpdates.append(speed)
            onEvent?(requestID, .recordingSpeedChanged(speed))
        }
        func afterStopping(_ action: @escaping @MainActor () -> Void) {
            if holdRelease { held.append(action) }
            else { action() }
        }
        func stop() {}

        func release() {
            holdRelease = false
            let waiting = held
            held.removeAll()
            for action in waiting { action() }
        }
    }

    @MainActor func testHeldSlowerKeepsOneShotSpeedWhenPickerChanges() async {
        let gate = PreparationGate()
        var starts = gate.starts.makeAsyncIterator()
        let preparation = SpeechPlaybackPreparation(prepare: gate.prepare)
        var applied: [PronunciationSpeedChoice] = []
        let drain = preparation.submit(owner: makeOwner(), speed: .oneShot(.slow)) { choice in
            applied.append(choice)
        } failed: { _ in
            XCTFail("Preparation should succeed")
        }
        _ = await starts.next()
        XCTAssertFalse(preparation.pendingUsesRequestedSpeed)
        preparation.updatePendingRequestedSpeed(.fast)
        gate.complete(.success(()))
        await drain.value
        XCTAssertEqual(applied, [.oneShot(.slow)])
    }

    @MainActor func testSlowerRateFeedbackFollowsTheOwnerFromPreparationThroughStopOrFinish() async throws {
        let fixture = try PlaybackFixture()
        defer { fixture.cleanUp() }
        XCTAssertTrue(fixture.store.setRequestedSpeed(.moderatelyFast))
        let target = PronunciationTarget(scope: UUID())
        let passage = fixture.command(.listen, target: target)
        let other = fixture.command(.listen, target: PronunciationTarget(scope: UUID()))
        let excerpt = fixture.command(.listen, target: PronunciationTarget(scope: target.scope, excerpt: 0))
        let slower = try XCTUnwrap(fixture.store.requestedSpeed.nextSlower)
        func feedback(_ command: SpeechPlaybackPreparation.Command, narrating: PronunciationTarget? = nil)
            -> SpeechPlaybackPreparation.RateFeedback? {
            fixture.preparation.rateFeedback(for: command, narrating: narrating, in: fixture.store, using: fixture.speech)
        }
        let task = try XCTUnwrap(fixture.play(passage, waitsForActivation: true, speed: .oneShot(slower)))
        var starts = fixture.gate.starts.makeAsyncIterator()
        _ = await starts.next()
        XCTAssertEqual(feedback(passage), .preparing(.normal))
        XCTAssertNil(feedback(other))
        XCTAssertNil(fixture.preparation.lockedDeviceRate(using: fixture.speech))
        fixture.preparation.updatePendingRequestedSpeed(.veryFast)
        XCTAssertEqual(feedback(passage), .preparing(.normal), "Slower is for this play only")
        fixture.gate.complete(.success(()))
        await task.value

        let first = try XCTUnwrap(fixture.device.requests.last)
        XCTAssertEqual(first.speed, .normal)
        XCTAssertEqual(fixture.preparation.lockedDeviceRate(using: fixture.speech), .normal)
        XCTAssertEqual(feedback(passage), .preparing(.normal))
        fixture.device.onEvent?(first.id, .started)
        XCTAssertEqual(feedback(passage), .playing(.normal))
        XCTAssertEqual(feedback(excerpt, narrating: target), .playing(.normal))
        XCTAssertNil(feedback(other))
        fixture.preparation.stop(fixture.speech)
        XCTAssertNil(feedback(passage))
        XCTAssertNil(fixture.preparation.lockedDeviceRate(using: fixture.speech))

        let replay = fixture.command(.replay, target: target)
        fixture.play(replay, speed: .requested(fixture.store.requestedSpeed))
        let second = try XCTUnwrap(fixture.device.requests.last)
        XCTAssertEqual(second.speed, .moderatelyFast)
        fixture.device.onEvent?(second.id, .started)
        XCTAssertEqual(feedback(replay), .playing(.moderatelyFast))
        fixture.device.onEvent?(first.id, .finished)
        XCTAssertEqual(feedback(replay), .playing(.moderatelyFast))
        fixture.device.onEvent?(second.id, .finished)
        XCTAssertNil(feedback(replay))
        XCTAssertNil(fixture.preparation.lockedDeviceRate(using: fixture.speech))
        XCTAssertEqual(fixture.store.requestedSpeed, .moderatelyFast)

        fixture.play(passage, speed: .oneShot(.slow))
        let interrupted = try XCTUnwrap(fixture.device.requests.last)
        fixture.device.onEvent?(interrupted.id, .cancelled)
        XCTAssertNil(feedback(passage))
        XCTAssertNil(fixture.preparation.lockedDeviceRate(using: fixture.speech))
    }

    @MainActor func testRapidReplacementSerializesPreparationAndOnlyStartsLatestRequest() async {
        let gate = PreparationGate()
        var starts = gate.starts.makeAsyncIterator()
        let preparation = SpeechPlaybackPreparation(prepare: gate.prepare)
        var events: [String] = []
        var latestSpeed: PronunciationSpeed?
        let owner = makeOwner()
        let drain = preparation.submit(owner: owner, speed: .requested(.normal)) { _ in
            events.append("obsolete start")
        } failed: { _ in
            events.append("obsolete error")
        }
        _ = await starts.next()
        preparation.updatePendingRequestedSpeed(.veryFast)

        preparation.submit(owner: makeOwner(), speed: .requested(.fast)) { _ in
            events.append("intermediate start")
        } failed: { _ in
            events.append("intermediate error")
        }
        preparation.submit(owner: owner, speed: .requested(.slow)) { speed in
            latestSpeed = speed.value
            events.append("latest start")
        } failed: { _ in
            events.append("latest error")
        }
        XCTAssertEqual(gate.attempts, 1)
        gate.complete(.failure(TestError.activation))
        _ = await starts.next()
        XCTAssertEqual(gate.attempts, 2)
        XCTAssertEqual(events, [])

        gate.complete(.success(()))
        await drain.value
        XCTAssertEqual(events, ["latest start"])
        XCTAssertEqual(latestSpeed, .slow)
        XCTAssertNil(preparation.pendingOwner)
    }

    @MainActor func testControlExitScopeChangeAndStopDiscardAnInFlightResult() async {
        let gate = PreparationGate()
        var starts = gate.starts.makeAsyncIterator()
        let preparation = SpeechPlaybackPreparation(prepare: gate.prepare)
        let scope = UUID()
        let owner = SpeechPlaybackPreparation.Owner(control: UUID(), scope: scope)
        let cancellations: [() -> Void] = [
            { preparation.cancel(control: owner.control) },
            { preparation.cancel(scope: scope) },
            { preparation.cancel() },
        ]

        for (index, cancel) in cancellations.enumerated() {
            let drain = preparation.submit(owner: owner, speed: .requested(.normal)) { _ in
                XCTFail("Cancelled preparation must not start playback")
            } failed: { _ in
                XCTFail("Cancelled preparation must not present an error")
            }
            _ = await starts.next()
            preparation.cancel(control: UUID())
            preparation.cancel(scope: UUID())
            XCTAssertNotNil(preparation.pendingOwner)
            preparation.updatePendingRequestedSpeed(.fast)
            cancel()
            preparation.updatePendingRequestedSpeed(.veryFast)
            XCTAssertNil(preparation.pendingOwner)
            gate.complete(index == 1 ? .failure(TestError.activation) : .success(()))
            await drain.value
        }
        XCTAssertEqual(gate.attempts, cancellations.count)
    }

    @MainActor func testCurrentFailureIsReportedAndNextRequestCanRetry() async {
        let gate = PreparationGate()
        var starts = gate.starts.makeAsyncIterator()
        let preparation = SpeechPlaybackPreparation(prepare: gate.prepare)
        let owner = makeOwner()
        var error: TestError?
        let failed = preparation.submit(owner: owner, speed: .requested(.normal)) { _ in
            XCTFail("Failed preparation must not start playback")
        } failed: {
            error = $0 as? TestError
        }
        _ = await starts.next()
        preparation.updatePendingRequestedSpeed(.fast)
        gate.complete(.failure(TestError.activation))
        await failed.value
        XCTAssertEqual(error, .activation)
        XCTAssertNil(preparation.pendingOwner)

        var played: PronunciationSpeed?
        let retry = preparation.submit(owner: owner, speed: .requested(.normal)) { speed in
            played = speed.value
        } failed: { _ in
            XCTFail("Successful preparation must not present an error")
        }
        _ = await starts.next()
        XCTAssertNil(played)
        gate.complete(.success(()))
        await retry.value
        XCTAssertEqual(played, .normal)
    }

    private func makeOwner() -> SpeechPlaybackPreparation.Owner {
        .init(control: UUID(), scope: UUID())
    }

    private enum TestError: Error {
        case activation
    }
}

@MainActor
private final class PickerFixture {
    private let suite = "AtelierPicker-\(UUID().uuidString)"
    private let directory: URL
    private let defaults: UserDefaults
    let store: StudyStore
    let gate = PreparationGate()
    let device = PickerDevice()
    let recording = PickerRecording()
    let speech: FrenchPronunciation
    let preparation: SpeechPlaybackPreparation

    init() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        self.directory = directory
        self.defaults = defaults
        store = StudyStore(directory: directory, defaults: defaults)
        speech = FrenchPronunciation(driver: device, recordingPlayback: .init(catalog: [testRecording], driver: recording,
                                                                               credits: testCredits))
        preparation = SpeechPlaybackPreparation(prepare: gate.prepare)
    }

    func select(_ speed: PronunciationSpeed) -> Bool {
        preparation.selectRequestedSpeed(speed, in: store, speech: speech)
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: directory)
        defaults.removePersistentDomain(forName: suite)
    }
}

@MainActor
final class PickerDevice: SpeechDriver {
    var onEvent: (@MainActor @Sendable (UUID, SpeechEvent) -> Void)?
    var requests: [(id: UUID, speed: PronunciationSpeed)] = []
    var failNext = false
    var voices: [FrenchVoice] = [.init(id: "fixture-fr", name: "Fixture", language: "fr-FR", quality: .premium)]

    func installedVoices() -> [FrenchVoice] { voices }

    func speak(text: String, voiceID: String, speed: PronunciationSpeed, requestID: UUID) throws(PronunciationError) {
        if failNext {
            failNext = false
            throw .voiceUnavailable(identifier: voiceID)
        }
        requests.append((requestID, speed))
    }

    func stop() {}
}

@MainActor
private final class PickerRecording: RecordingDriver {
    var onEvent: (@MainActor @Sendable (UUID, SpeechEvent) -> Void)?
    var requestID: UUID?
    var preparingSpeed: PronunciationSpeedChoice?
    var speedUpdates: [PronunciationSpeed] = []
    var holdRelease = false
    private var waiting: (@MainActor () -> Void)?

    func play(_ recording: Recording, speedChoice: PronunciationSpeedChoice, requestID: UUID) {
        self.requestID = requestID
        preparingSpeed = speedChoice
    }

    func updatePreparingSpeed(_ speed: PronunciationSpeed, requestID: UUID) {
        XCTAssertEqual(requestID, self.requestID)
        preparingSpeed?.updateRequested(speed)
    }

    func updateSpeed(_ speed: PronunciationSpeed, requestID: UUID) {
        XCTAssertEqual(requestID, self.requestID)
        speedUpdates.append(speed)
        onEvent?(requestID, .recordingSpeedChanged(speed))
    }

    func afterStopping(_ action: @escaping @MainActor () -> Void) {
        if holdRelease { waiting = action }
        else { action() }
    }

    func stop() { requestID = nil }

    func release() {
        holdRelease = false
        let action = waiting
        waiting = nil
        action?()
    }
}

@MainActor
private final class PreparationGate {
    let starts: AsyncStream<Void>
    private let started: AsyncStream<Void>.Continuation
    private var inFlight: [CheckedContinuation<Void, Error>] = []
    private(set) var attempts = 0

    init() {
        (starts, started) = AsyncStream.makeStream()
    }

    func prepare() async throws {
        try await withCheckedThrowingContinuation {
            XCTAssertTrue(inFlight.isEmpty, "Audio preparation must not overlap")
            inFlight.append($0)
            attempts += 1
            started.yield(())
        }
    }

    func complete(_ result: Result<Void, Error>) {
        inFlight.removeFirst().resume(with: result)
    }
}
