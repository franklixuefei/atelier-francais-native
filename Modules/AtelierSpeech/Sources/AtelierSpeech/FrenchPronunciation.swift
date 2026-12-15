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

    public static let recordingCredits = """
    Human recordings: Nicolas Vion (2006–2007), Base Audio Libre de Mots Français \
    (fra-balm-voc), Shtooka Project. Source: http://shtooka.net/audio-base/fra/
    Licensed under CC BY 2.0 FR: https://creativecommons.org/licenses/by/2.0/fr/
    Edits: FLAC converted to 64 kb/s mono MP3; leading and trailing silence trimmed; \
    level normalized. No endorsement implied.
    """

    public let preferredLocale: String
    @ObservationIgnored private let automaticVoicePolicy: AutomaticVoicePolicy
    @ObservationIgnored private let driver: any SpeechDriver
    @ObservationIgnored private let recordingDriver: any RecordingDriver
    private var userVoiceID: String?
    @ObservationIgnored private var activeRequestID: UUID?
    @ObservationIgnored private var deviceSpeedAwaitingEnqueue: PronunciationSpeedChoice?
    @ObservationIgnored private var utteranceOffset = 0
    @ObservationIgnored private var utteranceLength = 0

    public convenience init(preferredLocale: String = "fr-FR", automaticVoicePolicy: AutomaticVoicePolicy = .catalogOrder) {
        self.init(preferredLocale: preferredLocale, automaticVoicePolicy: automaticVoicePolicy, driver: NativeSpeechDriver())
    }

    init(
        preferredLocale: String = "fr-FR",
        automaticVoicePolicy: AutomaticVoicePolicy = .catalogOrder,
        driver: any SpeechDriver,
        recordingDriver: any RecordingDriver = NativeRecordingDriver()
    ) {
        self.preferredLocale = preferredLocale
        self.automaticVoicePolicy = automaticVoicePolicy
        self.driver = driver
        self.recordingDriver = recordingDriver
        driver.onEvent = { [weak self] id, event in
            self?.receive(event, requestID: id)
        }
        recordingDriver.onEvent = { [weak self] id, event in
            self?.receive(event, requestID: id)
        }
        refreshVoices()
    }

    /// Re-read the installed catalog after returning from device voice settings.
    /// An explicit selection is never silently replaced by another voice.
    public func refreshVoices() {
        availableVoices = FrenchVoiceSelection.installed(
            driver.installedVoices(), preferredLocale: preferredLocale
        )
    }

    /// Exact written-prompt routing; articles, accents, case, and spacing are significant.
    public func source(for text: String) -> PronunciationSource {
        Recording.matching(text) == nil ? .deviceVoice : .humanRecording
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
        playbackSource = source(for: text)
        let spokenText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spokenText.isEmpty else {
            fail(.emptyText)
            return
        }
        let recording = Recording.matching(text)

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
        playbackState = .preparing
        if let recording {
            recordingDriver.play(recording, speedChoice: speedChoice, requestID: requestID)
        } else if case .ready(let voiceID) = voiceAvailability {
            deviceSpeedAwaitingEnqueue = speedChoice
            recordingDriver.afterStopping { [weak self] in
                guard let self, activeRequestID == requestID, let choice = deviceSpeedAwaitingEnqueue else { return }
                deviceSpeedAwaitingEnqueue = nil
                lastSpeed = choice.value
                do throws(PronunciationError) {
                    try driver.speak(text: spokenText, voiceID: voiceID, speed: choice.value, requestID: requestID)
                } catch {
                    fail(error)
                }
            }
        }
    }

    /// Applies an explicit local choice to an eligible preparing request, or retimes a playing recording.
    public func updateRequestedPlaybackSpeed(_ speed: PronunciationSpeed) {
        guard let requestID = activeRequestID else { return }
        if deviceSpeedAwaitingEnqueue != nil {
            deviceSpeedAwaitingEnqueue?.updateRequested(speed)
        } else if playbackSource == .humanRecording, playbackState == .preparing {
            recordingDriver.updatePreparingSpeed(speed, requestID: requestID)
        } else {
            updateRecordingSpeed(speed)
        }
    }

    /// Requests a rate change on the playing human recording. Does not start playback or change device speech.
    public func updateRecordingSpeed(_ speed: PronunciationSpeed) {
        guard playbackSource == .humanRecording, playbackState == .speaking,
              let requestID = activeRequestID else { return }
        recordingDriver.updateSpeed(speed, requestID: requestID)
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
        deviceSpeedAwaitingEnqueue = nil
        spokenRange = nil
        driver.stop()
        recordingDriver.stop()
        playbackState = .idle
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
