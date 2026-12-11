import AVFoundation
import Dispatch
import Foundation
import os
import Testing
@testable import AtelierSpeech

@Suite @MainActor
struct HybridPronunciationTests {
    @Test func recordingHighlightsOnlyTheWholePromptWhilePlaying() throws {
        let recording = FakeRecordingDriver()
        let speech = FrenchPronunciation(driver: HybridSpeechDriver(), recordingDriver: recording)
        speech.pronounce("le café", target: PronunciationTarget(scope: UUID(), excerpt: 0))
        let request = try #require(recording.requests.last)
        #expect(speech.spokenRange == nil)
        recording.emit(.started, id: request.id)
        #expect(speech.spokenRange == NSRange(location: 0, length: "le café".utf16.count))
        recording.emit(.willSpeak(NSRange(location: 0, length: 2)), id: request.id)
        #expect(speech.spokenRange == NSRange(location: 0, length: "le café".utf16.count))
        recording.emit(.finished, id: request.id)
        #expect(speech.spokenRange == nil)
    }

    @Test func recordingSpeedChangesStayOnTheSameRequestAndKeepItsHighlight() throws {
        let recording = FakeRecordingDriver()
        let speech = FrenchPronunciation(driver: HybridSpeechDriver(), recordingDriver: recording)
        let target = PronunciationTarget(scope: UUID())
        speech.pronounce("le café", target: target)
        let id = try #require(recording.requests.last?.id)
        recording.emit(.started, id: id)
        speech.updateRecordingSpeed(.verySlow)
        speech.updateRecordingSpeed(.veryFast)
        speech.updateRecordingSpeed(.veryFast)
        #expect(recording.requests.map(\.id) == [id])
        #expect(recording.speedChanges.map(\.id) == [id, id])
        #expect(recording.speedChanges.map(\.speed) == [.verySlow, .veryFast])
        #expect(recording.active)
        #expect(speech.lastTarget == target && speech.lastSpeed == .veryFast)
        #expect(speech.playbackState == .speaking)
        #expect(speech.spokenRange == NSRange(location: 0, length: 7))

        recording.emit(.finished, id: id)
        speech.updateRecordingSpeed(.slow)
        #expect(speech.playbackState == .idle && speech.spokenRange == nil)
        #expect(recording.speedChanges.count == 2)
        speech.replay()
        #expect(recording.requests.count == 2)
        #expect(recording.requests.last?.id != id)
        #expect(recording.requests.last?.speed == .veryFast)
    }

    @Test func recordingSpeedUpdateCannotAlterDeviceSpeechOrInactiveRecording() throws {
        let device = HybridSpeechDriver(withFrenchVoice: true)
        let recording = FakeRecordingDriver()
        let speech = FrenchPronunciation(driver: device, recordingDriver: recording)
        speech.pronounce("bonjour")
        let id = try #require(recording.requests.last?.id)
        speech.updateRecordingSpeed(.fast)
        recording.emit(.started, id: id)
        recording.active = false
        speech.updateRecordingSpeed(.fast)
        #expect(speech.lastSpeed == .normal)
        speech.stop()
        speech.updateRecordingSpeed(.fast)
        speech.pronounce("Une phrase.")
        let deviceID = try #require(device.requests.last?.id)
        device.emit(.started, id: deviceID)
        device.emit(.willSpeak(NSRange(location: 0, length: 3)), id: deviceID)
        speech.updateRecordingSpeed(.veryFast)
        #expect(recording.speedChanges.isEmpty)
        #expect(device.requests.map(\.id) == [deviceID])
        #expect(speech.lastSpeed == .normal)
        #expect(speech.spokenRange == NSRange(location: 0, length: 3))
        speech.replay(speed: .veryFast)
        #expect(device.requests.last?.speed == .veryFast)
    }

    @Test(arguments: [
        (PronunciationSpeed.veryFast, PronunciationSpeed.fast),
        (.fast, .moderatelyFast),
        (.moderatelyFast, .normal),
        (.normal, .slow),
        (.slow, .verySlow)
    ])
    func nextSlowerPresetReachesBothDrivers(selected: PronunciationSpeed, expected: PronunciationSpeed) throws {
        let device = HybridSpeechDriver(withFrenchVoice: true)
        let recording = FakeRecordingDriver()
        let speech = FrenchPronunciation(driver: device, recordingDriver: recording)
        let slower = try #require(selected.nextSlower)

        speech.pronounce("bonjour", speed: slower)
        #expect(recording.requests.last?.speed == expected)
        speech.replay(speed: selected)
        #expect(recording.requests.last?.speed == selected)

        speech.pronounce("Une phrase.", speed: slower)
        #expect(device.requests.last?.speed == expected)
        speech.replay(speed: selected)
        #expect(device.requests.last?.speed == selected)
    }

    @Test func matchesOnlyExactWrittenPromptsWithCanonicalUnicodeAndApostrophes() {
        let speech = FrenchPronunciation(driver: HybridSpeechDriver(), recordingDriver: FakeRecordingDriver())
        for prompt in ["bonjour", "le café", "le cafe\u{301}", "l’eau", "l'eau", "c’est pourquoi", "c'est pourquoi"] {
            #expect(speech.source(for: prompt) == .humanRecording)
        }
        for prompt in ["Bonjour", " bonjour", "bonjour ", "bonjour !", "café", "la café", "le cafe", "eau", "la langue française", "un frais", "fraise"] {
            #expect(speech.source(for: prompt) == .deviceVoice)
        }
        #expect(speech.source(for: "frais") == .humanRecording)
        #expect(speech.source(for: "la correspondance") == .humanRecording)
        #expect(speech.source(for: "correspondance") == .deviceVoice)
    }

    @Test(arguments: PronunciationSpeed.allCases)
    func selectedPresetReachesRecordingDriverWithoutFrenchVoices(speed: PronunciationSpeed) {
        let device = HybridSpeechDriver()
        let recording = FakeRecordingDriver()
        let speech = FrenchPronunciation(driver: device, recordingDriver: recording)
        #expect(speech.voiceAvailability == .noFrenchVoices)
        #expect(!speech.canPronounce("Une phrase."))
        #expect(speech.canPronounce("l'eau"))
        speech.pronounce("l'eau", speed: speed)
        #expect(recording.requests.last?.recording.prompt == "l’eau")
        #expect(recording.requests.last?.speed == speed)
        #expect(speech.playbackSource == .humanRecording)
        #expect(speech.playbackState == .preparing)
        #expect(device.requests.isEmpty)
        speech.refreshVoices()
        #expect(speech.playbackState == .preparing)
        speech.replay(speed: .veryFast)
        #expect(recording.requests.last?.speed == .veryFast)
        speech.replay()
        #expect(recording.requests.last?.speed == .veryFast)
    }

    @Test func nonmatchNeedsDeviceVoiceAndWhitespaceDoesNotChangeSourceOnReplay() {
        let device = HybridSpeechDriver()
        let recording = FakeRecordingDriver()
        let speech = FrenchPronunciation(driver: device, recordingDriver: recording)
        speech.pronounce("eau")
        #expect(speech.playbackSource == .deviceVoice)
        #expect(speech.playbackState == .failed(.missingFrenchVoices))
        #expect(recording.requests.isEmpty)

        device.voices = [FrenchVoice(id: "fr", name: "French", language: "fr-FR", quality: .premium)]
        speech.pronounce(" bonjour ", speed: .verySlow)
        #expect(device.requests.last?.text == "bonjour")
        #expect(device.requests.last?.speed == .verySlow)
        speech.replay(speed: .veryFast)
        #expect(device.requests.last?.speed == .veryFast)
        #expect(speech.playbackSource == .deviceVoice)
        #expect(recording.requests.isEmpty)
    }

    @Test func recordingErrorsNeverFallbackOrChangeDisplayedSource() throws {
        let device = HybridSpeechDriver(withFrenchVoice: true)
        let recording = FakeRecordingDriver()
        recording.error = .recordingUnavailable(prompt: "bonjour")
        let speech = FrenchPronunciation(driver: device, recordingDriver: recording)
        speech.pronounce("bonjour")
        #expect(speech.playbackState == .failed(.recordingUnavailable(prompt: "bonjour")))
        #expect(speech.playbackSource == .humanRecording)
        #expect(device.requests.isEmpty)
        recording.error = nil
        speech.replay()
        let id = try #require(recording.requests.last?.id)
        recording.emit(.cancelled, id: id)
        #expect(speech.playbackState == .failed(.recordingUnavailable(prompt: "bonjour")))
        recording.emit(.finished, id: id)
        #expect(speech.playbackState == .failed(.recordingUnavailable(prompt: "bonjour")))
        #expect(device.requests.isEmpty)
    }

    @Test func backendReplacementAndStopIgnoreBothKindsOfStaleCallback() throws {
        let device = HybridSpeechDriver(withFrenchVoice: true)
        let recording = FakeRecordingDriver()
        let speech = FrenchPronunciation(driver: device, recordingDriver: recording)
        speech.pronounce("Une phrase.")
        let voiceID = try #require(device.requests.last?.id)
        #expect(device.active)
        speech.pronounce("bonjour")
        let recordingID = try #require(recording.requests.last?.id)
        #expect(!device.active)
        #expect(recording.active)
        for event: SpeechEvent in [.started, .finished, .cancelled] {
            device.emit(event, id: voiceID)
            #expect(speech.playbackState == .preparing)
            #expect(speech.playbackSource == .humanRecording)
        }
        recording.emit(.started, id: recordingID)
        #expect(speech.playbackState == .speaking)
        speech.pronounce("Une autre phrase.")
        let nextVoiceID = try #require(device.requests.last?.id)
        #expect(!recording.active)
        #expect(device.active)
        for event: SpeechEvent in [.started, .finished, .cancelled] {
            recording.emit(event, id: recordingID)
            #expect(speech.playbackState == .preparing)
            #expect(speech.playbackSource == .deviceVoice)
        }
        speech.stop()
        #expect(!device.active && !recording.active)
        device.emit(.started, id: nextVoiceID)
        #expect(speech.playbackState == .idle)
        speech.pronounce("le café")
        let lastID = try #require(recording.requests.last?.id)
        speech.stop()
        recording.emit(.started, id: lastID)
        recording.emit(.finished, id: lastID)
        #expect(speech.playbackState == .idle)
    }

    @Test func recordingCompletionAndCatalogRefreshLeavePlaybackCoherent() throws {
        let device = HybridSpeechDriver()
        let recording = FakeRecordingDriver()
        let speech = FrenchPronunciation(driver: device, recordingDriver: recording)
        speech.pronounce("le café")
        let id = try #require(recording.requests.last?.id)
        recording.emit(.started, id: id)
        speech.refreshVoices()
        #expect(speech.playbackState == .speaking)
        recording.emit(.finished, id: id)
        #expect(speech.playbackState == .idle)
        #expect(speech.playbackSource == .humanRecording)
        recording.emit(.cancelled, id: id)
        #expect(speech.playbackState == .idle)
    }

    @Test(arguments: PronunciationSpeed.allCases)
    func nativePlayerReceivesEveryRateWithoutMutatingEarlierPlayer(speed: PronunciationSpeed) throws {
        let recording = try #require(Recording.matching("bonjour"))
        let player = try NativeRecordingDriver.makePlayer(recording: recording, speed: speed)
        #expect(player.enableRate)
        #expect(player.rate == Float(speed.rawValue))
        #expect(player.duration > 0)
        let next = try NativeRecordingDriver.makePlayer(recording: recording, speed: .normal)
        #expect(next !== player)
        #expect(next.rate == 1)
        #expect(player.rate == Float(speed.rawValue))
    }

    @Test func nativeMutedPlayerCanStartAndStopLocally() throws {
        let recording = try #require(Recording.matching("bonjour"))
        let player = try NativeRecordingDriver.makePlayer(recording: recording, speed: .normal)
        player.volume = 0
        #expect(player.prepareToPlay())
        #expect(player.play())
        #expect(player.isPlaying)
        player.stop()
        #expect(!player.isPlaying)
    }

    @Test func inventoryAndAttributionMatchOnlyVerifiedRecordedWordEntries() throws {
        let url = try #require(Bundle.module.url(forResource: "provenance", withExtension: "json", subdirectory: "Recordings"))
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: url))
        #expect(manifest.packs.map { $0.clips.count } == [38, 9])
        let clips = manifest.packs.flatMap(\.clips)
        #expect(clips.count == RecordingIndex.entries.count)
        #expect(Set(clips.map(\.file)).count == 47)
        #expect(Set(clips.map(\.utterance)).count == 47)
        let files = try FileManager.default.contentsOfDirectory(at: url.deletingLastPathComponent(), includingPropertiesForKeys: nil)
        #expect(Set(files.map(\.lastPathComponent)) == Set(clips.map(\.file) + ["provenance.json"]))
        for pack in manifest.packs {
            #expect(Set(pack.sources.keys) == ["recording"])
            let source = try #require(pack.sources["recording"])
            #expect(source.creator == "Nicolas Vion")
            #expect(source.license == "CC BY 2.0 FR")
            #expect(source.licenseUrl == "https://creativecommons.org/licenses/by/2.0/fr/")
            #expect(!source.edits.isEmpty && !source.url.isEmpty)
            for clip in pack.clips {
                #expect(clip.kind == "recording" && clip.use == "word")
                let entry = try #require(Recording.matching(clip.utterance))
                #expect(entry.file == clip.file && entry.bytes == clip.bytes && entry.sha256 == clip.sha256)
                let data = try entry.verifiedData()
                _ = try NativeRecordingDriver.makePlayer(recording: entry, speed: .normal)
                #expect(!entry.validates(data + Data([0])))
                var corrupted = data
                corrupted[0] ^= 1
                #expect(!entry.validates(corrupted))
            }
        }
        let missing = Recording(prompt: "missing", file: "missing.mp3", bytes: 1, sha256: "")
        #expect(throws: PronunciationError.recordingUnavailable(prompt: "missing")) {
            try missing.verifiedData()
        }
        let known = try #require(Recording.matching("bonjour"))
        let mismatchedHash = Recording(prompt: known.prompt, file: known.file, bytes: known.bytes, sha256: String(repeating: "0", count: 64))
        #expect(throws: PronunciationError.recordingUnavailable(prompt: known.prompt)) {
            try NativeRecordingDriver.makePlayer(recording: mismatchedHash, speed: .normal)
        }
        #expect(FrenchPronunciation.recordingCredits.contains("Nicolas Vion"))
        #expect(FrenchPronunciation.recordingCredits.contains("CC BY 2.0 FR"))
        #expect(FrenchPronunciation.recordingCredits.contains("trimmed"))
    }
}

@Suite @MainActor
struct QueuedRecordingTests {
    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func stopDuringNativeWorkDiscardsStartAndSerializesReplacement(blockDuringPlay: Bool) async throws {
        let fixture = RecordingFixture(block: blockDuringPlay ? .play(1) : .prepare(1))
        let driver = NativeRecordingDriver(makePlayer: fixture.make)
        let (events, sink) = AsyncStream.makeStream(of: UUID.self)
        driver.onEvent = { id, event in
            if case .started = event { sink.yield(id) }
            else { Issue.record("No obsolete start or failure may reach the controller.") }
        }
        var event = events.makeAsyncIterator()
        var call = fixture.calls.makeAsyncIterator()
        let first = UUID(), next = UUID()
        let recording = try #require(Recording.matching("bonjour"))
        driver.play(recording, speed: .normal, requestID: first)
        #expect(await call.next() == .create(1))
        #expect(await call.next() == .prepare(1))
        if blockDuringPlay { #expect(await call.next() == .play(1)) }
        driver.stop()
        driver.play(recording, speed: .slow, requestID: next)
        fixture.release.signal()
        #expect(await event.next() == next)
        let firstCalls: [RecordingFixture.Call] = blockDuringPlay ? [.create(1), .prepare(1), .play(1)] : [.create(1), .prepare(1)]
        #expect(fixture.history == firstCalls + [.stop(1), .create(2), .prepare(2), .play(2)])
        driver.stop()
        await withCheckedContinuation { done in
            driver.afterStopping { done.resume() }
        }
        #expect(fixture.history.last == .stop(2))
    }

    @Test(.timeLimit(.minutes(1)))
    func rateChangesAcknowledgeBothDirectionsOnOnePlayer() async throws {
        let fixture = RecordingFixture()
        let driver = NativeRecordingDriver(makePlayer: fixture.make)
        let speech = FrenchPronunciation(driver: HybridSpeechDriver(), recordingDriver: driver)
        var events = observe(driver).makeAsyncIterator()

        speech.pronounce("bonjour")
        guard case .started? = await events.next() else { Issue.record("Recording did not start."); return }
        let firstRange = try #require(speech.spokenRange)
        speech.updateRecordingSpeed(.verySlow)
        speech.updateRecordingSpeed(.normal)
        speech.updateRecordingSpeed(.normal)
        guard case .recordingSpeedChanged(.verySlow)? = await events.next(),
              case .recordingSpeedChanged(.normal)? = await events.next() else {
            Issue.record("Rate changes must arrive in order, including a return to the last acknowledged rate.")
            return
        }
        #expect(speech.lastSpeed == .normal)
        #expect(speech.spokenRange == firstRange && speech.playbackState == .speaking)
        fixture.complete(1)
        guard case .finished? = await events.next() else { Issue.record("Missing natural terminal event."); return }
        #expect(speech.playbackState == .idle && speech.spokenRange == nil)
        #expect(fixture.history == [.create(1), .prepare(1), .play(1), .rate(1, 0.5), .rate(1, 1)])
    }

    @Test(.timeLimit(.minutes(1)))
    func onlyLatestDeviceRequestWaitsForRecordingRelease() async throws {
        let fixture = RecordingFixture(block: .stop(1))
        let driver = NativeRecordingDriver(makePlayer: fixture.make)
        let device = HybridSpeechDriver(withFrenchVoice: true)
        let speech = FrenchPronunciation(driver: device, recordingDriver: driver)
        var events = observe(driver).makeAsyncIterator()
        let (texts, sink) = AsyncStream.makeStream(of: String.self)
        device.didSpeak = { sink.yield($0) }
        var text = texts.makeAsyncIterator()

        speech.pronounce("bonjour")
        guard case .started? = await events.next() else { Issue.record("Recording did not start."); return }
        speech.pronounce("Une phrase.")
        #expect(device.requests.isEmpty && speech.spokenRange == nil && speech.playbackState == .preparing)
        fixture.complete(1) // A late old-player delegate result must not clear the new request.
        speech.pronounce("Une autre phrase.")
        #expect(device.requests.isEmpty)
        fixture.release.signal()
        #expect(await text.next() == "Une autre phrase.")
        #expect(device.requests.map(\.text) == ["Une autre phrase."])
        #expect(fixture.history.last == .stop(1))
        #expect(speech.playbackState == .preparing)
    }

    @Test(.timeLimit(.minutes(1)))
    func prepareFailureReportsPublicErrorWithoutFallback() async {
        let fixture = RecordingFixture(prepareSucceeds: false)
        let driver = NativeRecordingDriver(makePlayer: fixture.make)
        let device = HybridSpeechDriver(withFrenchVoice: true)
        let speech = FrenchPronunciation(driver: device, recordingDriver: driver)
        var events = observe(driver).makeAsyncIterator()

        speech.pronounce("bonjour")
        guard case .recordingFailed(.recordingUnavailable(prompt: "bonjour"))? = await events.next() else {
            Issue.record("Expected the current recording's public error."); return
        }
        #expect(speech.playbackState == .failed(.recordingUnavailable(prompt: "bonjour")))
        #expect(speech.playbackSource == .humanRecording && device.requests.isEmpty)
        #expect(fixture.history == [.create(1), .prepare(1), .stop(1)])
    }

    private func observe(_ driver: NativeRecordingDriver) -> AsyncStream<SpeechEvent> {
        let downstream = driver.onEvent
        let (events, sink) = AsyncStream.makeStream(of: SpeechEvent.self)
        driver.onEvent = { id, event in
            downstream?(id, event)
            sink.yield(event)
        }
        return events
    }
}

private final class RecordingFixture: Sendable {
    enum Call: Equatable, Sendable {
        case create(Int), prepare(Int), play(Int), stop(Int), rate(Int, Float)
    }

    let calls: AsyncStream<Call>
    let release = DispatchSemaphore(value: 0)
    private let sink: AsyncStream<Call>.Continuation
    private let entries = OSAllocatedUnfairLock(initialState: [Call]())
    private let completions = OSAllocatedUnfairLock(initialState: [@Sendable (Bool) -> Void]())
    private let block: Call?
    let prepareSucceeds: Bool

    init(block: Call? = nil, prepareSucceeds: Bool = true) {
        (calls, sink) = AsyncStream.makeStream()
        self.block = block
        self.prepareSucceeds = prepareSucceeds
    }

    var history: [Call] { entries.withLock { $0 } }

    func make(_ recording: Recording, _ speed: PronunciationSpeed, _ complete: @escaping @Sendable (Bool) -> Void)
        throws(PronunciationError) -> any RecordingPlayer {
        let id = completions.withLock { callbacks in
            callbacks.append(complete)
            return callbacks.count
        }
        record(.create(id))
        return FixturePlayer(fixture: self, id: id, rate: Float(speed.rawValue))
    }

    func complete(_ id: Int) {
        let callback = completions.withLock { $0[id - 1] }
        callback(true)
    }

    func record(_ call: Call) {
        #expect(!Thread.isMainThread)
        entries.withLock { $0.append(call) }
        sink.yield(call)
        if block == call {
            #expect(release.wait(timeout: .now() + 5) == .success)
        }
    }
}

private final class FixturePlayer: RecordingPlayer {
    let fixture: RecordingFixture
    let id: Int
    private(set) var isPlaying = false
    var rate: Float { didSet { fixture.record(.rate(id, rate)) } }

    init(fixture: RecordingFixture, id: Int, rate: Float) {
        self.fixture = fixture
        self.id = id
        self.rate = rate
    }

    func prepareToPlay() -> Bool {
        fixture.record(.prepare(id))
        return fixture.prepareSucceeds
    }
    func play() -> Bool {
        fixture.record(.play(id))
        isPlaying = true
        return true
    }
    func stop() {
        fixture.record(.stop(id))
        isPlaying = false
    }
}

private struct Manifest: Decodable {
    let packs: [Pack]
    struct Pack: Decodable {
        let sources: [String: Source]
        let clips: [Clip]
    }
    struct Source: Decodable {
        let creator: String
        let license: String
        let licenseUrl: String
        let url: String
        let edits: String
    }
    struct Clip: Decodable {
        let utterance: String
        let file: String
        let kind: String
        let use: String
        let bytes: Int
        let sha256: String
    }
}

@MainActor
private final class HybridSpeechDriver: SpeechDriver {
    struct Request {
        let id: UUID
        let text: String
        let speed: PronunciationSpeed
    }
    var onEvent: (@MainActor (UUID, SpeechEvent) -> Void)?
    var voices: [FrenchVoice]
    var requests: [Request] = []
    var active = false
    var didSpeak: ((String) -> Void)?
    init(withFrenchVoice: Bool = false) {
        voices = withFrenchVoice ? [FrenchVoice(id: "fr", name: "French", language: "fr-FR", quality: .premium)] : []
    }
    func installedVoices() -> [FrenchVoice] { voices }
    func speak(text: String, voiceID: String, speed: PronunciationSpeed, requestID: UUID) throws(PronunciationError) {
        requests.append(Request(id: requestID, text: text, speed: speed))
        active = true
        didSpeak?(text)
    }
    func stop() {
        active = false
        if let id = requests.last?.id { onEvent?(id, .cancelled) }
    }
    func emit(_ event: SpeechEvent, id: UUID) { onEvent?(id, event) }
}

@MainActor
private final class FakeRecordingDriver: RecordingDriver {
    struct Request {
        let id: UUID
        let recording: Recording
        let speed: PronunciationSpeed
    }
    var onEvent: (@MainActor (UUID, SpeechEvent) -> Void)?
    var requests: [Request] = []
    var speedChanges: [(id: UUID, speed: PronunciationSpeed)] = []
    var error: PronunciationError?
    var active = false
    private var rate: PronunciationSpeed = .normal
    func play(_ recording: Recording, speed: PronunciationSpeed, requestID: UUID) {
        if let error {
            onEvent?(requestID, .recordingFailed(error))
            return
        }
        requests.append(Request(id: requestID, recording: recording, speed: speed))
        active = true
        rate = speed
    }
    func updateSpeed(_ speed: PronunciationSpeed, requestID: UUID) {
        guard active, requests.last?.id == requestID, rate != speed else { return }
        rate = speed
        speedChanges.append((requestID, speed))
        onEvent?(requestID, .recordingSpeedChanged(speed))
    }
    func afterStopping(_ action: @escaping @MainActor () -> Void) { action() }
    func stop() {
        active = false
        if let id = requests.last?.id { onEvent?(id, .cancelled) }
    }
    func emit(_ event: SpeechEvent, id: UUID) { onEvent?(id, event) }
}
