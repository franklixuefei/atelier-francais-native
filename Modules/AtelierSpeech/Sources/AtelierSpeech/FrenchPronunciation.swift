import Foundation
import Observation

/// On-device French speech for a word, example sentence, or complete passage.
@MainActor
@Observable
public final class FrenchPronunciation {
    public private(set) var availableVoices: [FrenchVoice] = []
    /// The voice that Automatic would use, regardless of the current explicit selection.
    public var automaticVoice: FrenchVoice? {
        guard FrenchVoiceSelection.isFrench(preferredLocale) else { return nil }
        return FrenchVoiceSelection.automatic(in: availableVoices, policy: automaticVoicePolicy)
    }
    public var selectedVoiceID: String? {
        if case .ready(let id) = voiceAvailability { return id }
        return userVoiceID
    }
    /// Whether device speech can be requested, independent of playback state and recordings.
    public var voiceAvailability: DeviceVoiceAvailability {
        guard FrenchVoiceSelection.isFrench(preferredLocale) else { return .invalidPreferredLocale(preferredLocale) }
        if let userVoiceID {
            return availableVoices.contains { $0.id == userVoiceID }
                ? .ready(voiceID: userVoiceID)
                : .selectedVoiceUnavailable(identifier: userVoiceID)
        }
        if case .unavailable = automaticVoicePolicy.rule { return .automaticVoicePolicyUnavailable }
        guard !availableVoices.isEmpty else { return .noFrenchVoices }
        guard let automaticVoice else { return .noAutomaticFranceVoice }
        return .ready(voiceID: automaticVoice.id)
    }
    public private(set) var playbackState: PronunciationState = .idle
    public private(set) var lastText: String?
    public private(set) var lastSpeed: PronunciationSpeed = .normal
    public private(set) var lastTarget: PronunciationTarget?
    public private(set) var playbackSource: PronunciationSource?
    /// UTF-16 range in `lastText`, not in the internally trimmed utterance.
    public private(set) var spokenRange: NSRange?

    /// False from Device Voice handoff until that request ends. Recordings never lock speed selection.
    public var canChangePlaybackSpeed: Bool {
        guard playbackSource == .deviceVoice else { return true }
        switch playbackState {
        case .preparing: return deviceSpeedAwaitingEnqueue != nil
        case .speaking: return false
        case .idle, .failed: return true
        }
    }

    /// Attribution for the recordings supplied by the release catalog, if any.
    public var recordingCredits: (english: String, simplifiedChinese: String)? {
        guard let recordingPlayback, !recordingPlayback.catalog.isEmpty else { return nil }
        return recordingPlayback.credits
    }

    public let preferredLocale: String
    @ObservationIgnored private let automaticVoicePolicy: AutomaticVoicePolicy
    @ObservationIgnored private let driver: any SpeechDriver
    @ObservationIgnored private let recordingPlayback: RecordingPlayback?
    private var userVoiceID: String?
    @ObservationIgnored private var activeRequestID: UUID?
    private var deviceSpeedAwaitingEnqueue: PronunciationSpeedChoice?
    @ObservationIgnored private var utteranceOffset = 0
    @ObservationIgnored private var utteranceLength = 0

    public convenience init(preferredLocale: String = "fr-FR", automaticVoicePolicy: AutomaticVoicePolicy = .catalogOrder) {
        self.init(preferredLocale: preferredLocale, automaticVoicePolicy: automaticVoicePolicy, driver: NativeSpeechDriver())
    }

    // Keep absent until specific clips and their attribution are verified for both Stores.
    private static let verifiedShippingRecordings: RecordingPlayback? = nil

    convenience init(
        preferredLocale: String = "fr-FR",
        automaticVoicePolicy: AutomaticVoicePolicy = .catalogOrder,
        driver: any SpeechDriver
    ) {
        self.init(preferredLocale: preferredLocale, automaticVoicePolicy: automaticVoicePolicy, driver: driver,
                  recordingPlayback: Self.verifiedShippingRecordings)
    }

    init(
        preferredLocale: String = "fr-FR",
        automaticVoicePolicy: AutomaticVoicePolicy = .catalogOrder,
        driver: any SpeechDriver,
        recordingPlayback: RecordingPlayback?
    ) {
        self.preferredLocale = preferredLocale
        self.automaticVoicePolicy = automaticVoicePolicy
        self.driver = driver
        self.recordingPlayback = recordingPlayback
        driver.onEvent = { [weak self] id, event in
            self?.receive(event, requestID: id)
        }
        recordingPlayback?.driver.onEvent = { [weak self] id, event in
            self?.receive(event, requestID: id)
        }
        refreshVoices()
    }

    /// Re-read the installed catalog after returning from device voice settings.
    /// An explicit selection is never silently replaced by another voice.
    public enum VoiceRefreshResult: Equatable {
        case noneInstalled, unchanged, updated(count: Int)
    }

    @discardableResult
    public func refreshVoices() -> VoiceRefreshResult {
        let updated = FrenchVoiceSelection.installed(
            driver.installedVoices(), preferredLocale: preferredLocale
        )
        let changed = availableVoices != updated
        if changed { availableVoices = updated }
        if updated.isEmpty { return .noneInstalled }
        return changed ? .updated(count: updated.count) : .unchanged
    }

    /// Defaults to Device Voice. Only an explicitly supplied recording catalog can match a prompt.
    public func source(for text: String) -> PronunciationSource {
        recordingPlayback?.matching(text) == nil ? .deviceVoice : .humanRecording
    }

    public func canPronounce(_ text: String) -> Bool {
        if source(for: text) == .humanRecording { return true }
        if case .ready = voiceAvailability { return true }
        return false
    }

    /// Pass nil to resume selection under the host's Automatic policy.
    /// The host may persist the chosen identifier and restore it with this method.
    public func selectVoice(identifier: String?) {
        stop()
        userVoiceID = identifier
        refreshVoices()
    }

    /// Replaces any active pronunciation; errors are observable in playbackState.
    public func pronounce(_ text: String, speed: PronunciationSpeed = .normal, target: PronunciationTarget? = nil) {
        pronounce(text, speedChoice: .oneShot(speed), target: target)
    }

    /// Replaces playback and preserves the request's speed policy until it is handed off.
    public func pronounce(_ text: String, speedChoice: PronunciationSpeedChoice, target: PronunciationTarget? = nil) {
        stop()
        let recording = recordingPlayback?.matching(text)
        playbackSource = recording == nil ? .deviceVoice : .humanRecording
        let spokenText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spokenText.isEmpty else {
            fail(.emptyText)
            return
        }
        if recording == nil {
            refreshVoices()
            if let error = voiceAvailability.error {
                fail(error)
                return
            }
        }
        lastText = text
        lastSpeed = speedChoice.value
        lastTarget = target
        if recording == nil {
            utteranceOffset = (text as NSString).rangeOfCharacter(from: .whitespacesAndNewlines.inverted).location
            utteranceLength = spokenText.utf16.count
        }
        let requestID = UUID()
        activeRequestID = requestID
        deviceSpeedAwaitingEnqueue = recording == nil ? speedChoice : nil
        playbackState = .preparing
        if let recordingPlayback, let recording {
            recordingPlayback.driver.play(recording, speedChoice: speedChoice, requestID: requestID)
        } else if case .ready(let voiceID) = voiceAvailability {
            let enqueue: @MainActor () -> Void = { [weak self] in
                guard let self, activeRequestID == requestID, let choice = deviceSpeedAwaitingEnqueue else { return }
                lastSpeed = choice.value
                deviceSpeedAwaitingEnqueue = nil
                do throws(PronunciationError) {
                    try driver.speak(text: spokenText, voiceID: voiceID, speed: choice.value, requestID: requestID)
                } catch {
                    fail(error)
                }
            }
                if let recordingPlayback { recordingPlayback.driver.afterStopping(enqueue) }
                else { enqueue() }
        }
    }

    /// Applies an explicit local choice to an eligible preparing request, or retimes a playing recording.
    public func updateRequestedPlaybackSpeed(_ speed: PronunciationSpeed) {
        guard let requestID = activeRequestID else { return }
        if deviceSpeedAwaitingEnqueue != nil {
            deviceSpeedAwaitingEnqueue?.updateRequested(speed)
        } else if playbackSource == .humanRecording, playbackState == .preparing {
            recordingPlayback?.driver.updatePreparingSpeed(speed, requestID: requestID)
        } else {
            updateRecordingSpeed(speed)
        }
    }

    /// Requests a rate change on the playing human recording. Does not start playback or change device speech.
    public func updateRecordingSpeed(_ speed: PronunciationSpeed) {
        guard playbackSource == .humanRecording, playbackState == .speaking,
              let requestID = activeRequestID else { return }
        recordingPlayback?.driver.updateSpeed(speed, requestID: requestID)
    }

    /// Uses the last accepted text/speed and the currently selected voice.
    public func replay() {
        replay(speed: lastSpeed)
    }

    /// Starts a new replay at the requested speed; does not modify an existing utterance.
    public func replay(speed: PronunciationSpeed) {
        replay(speedChoice: .oneShot(speed))
    }

    public func replay(speedChoice: PronunciationSpeedChoice) {
        guard let lastText else {
            fail(.nothingToReplay)
            return
        }
        pronounce(lastText, speedChoice: speedChoice, target: lastTarget)
    }

    public func stop() {
        activeRequestID = nil
        spokenRange = nil
        driver.stop()
        recordingPlayback?.driver.stop()
        playbackState = .idle
        deviceSpeedAwaitingEnqueue = nil
    }

    /// Stops playback and discards replay history when the host changes profiles.
    public func stopAndClearHistory() {
        stop()
        lastText = nil
        lastTarget = nil
        lastSpeed = .normal
        playbackSource = nil
        utteranceOffset = 0
        utteranceLength = 0
    }

    private func receive(_ event: SpeechEvent, requestID: UUID) {
        guard activeRequestID == requestID else { return }
        switch event {
        case .started:
            if playbackState == .preparing { playbackState = .speaking }
        case .recordingStarted(let speed):
            guard playbackSource == .humanRecording, playbackState == .preparing, let lastText else { return }
            lastSpeed = speed
            spokenRange = NSRange(location: 0, length: lastText.utf16.count)
            playbackState = .speaking
        case .willSpeak(let range):
            guard playbackSource == .deviceVoice, range.location >= 0, range.location < utteranceLength,
                  range.length > 0, range.length <= utteranceLength - range.location else { return }
            let sourceRange = NSRange(location: utteranceOffset + range.location, length: range.length)
            guard sourceRange.location >= (spokenRange?.location ?? 0) else { return }
            spokenRange = sourceRange
            if playbackState == .preparing { playbackState = .speaking }
        case .recordingSpeedChanged(let speed):
            if playbackSource == .humanRecording, playbackState == .speaking { lastSpeed = speed }
        case .recordingFailed(let error):
            if playbackSource == .humanRecording { fail(error) }
        case .finished:
            activeRequestID = nil
            spokenRange = nil
            playbackState = .idle
        case .cancelled:
            if playbackSource == .humanRecording, let lastText {
                fail(.recordingUnavailable(prompt: lastText))
            } else {
                fail(.interrupted)
            }
        }
    }

    private func fail(_ error: PronunciationError) {
        stop()
        playbackState = .failed(error)
    }
}
