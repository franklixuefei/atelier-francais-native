import AVFoundation
import Foundation

enum SpeechEvent: Sendable {
    case started
    case recordingStarted(PronunciationSpeed)
    case willSpeak(NSRange)
    case recordingSpeedChanged(PronunciationSpeed)
    case recordingFailed(PronunciationError)
    case finished
    case cancelled
}

@MainActor
protocol SpeechDriver: AnyObject {
    var onEvent: (@MainActor (UUID, SpeechEvent) -> Void)? { get set }
    func installedVoices() -> [FrenchVoice]
    func speak(text: String, voiceID: String, speed: PronunciationSpeed, requestID: UUID) throws(PronunciationError)
    func stop()
}

@MainActor
final class NativeSpeechDriver: SpeechDriver {
    var onEvent: (@MainActor (UUID, SpeechEvent) -> Void)?
    private var session: NativeSpeechSession?

    func installedVoices() -> [FrenchVoice] {
        AVSpeechSynthesisVoice.speechVoices().map { voice in
            let quality: FrenchVoice.Quality
            switch voice.quality {
            case .enhanced: quality = .enhanced
            case .premium: quality = .premium
            default: quality = .standard
            }
            return FrenchVoice(
                id: voice.identifier,
                name: voice.name,
                language: voice.language,
                quality: quality
            )
        }
    }

    func speak(text: String, voiceID: String, speed: PronunciationSpeed, requestID: UUID) throws(PronunciationError) {
        guard let voice = AVSpeechSynthesisVoice(identifier: voiceID),
              FrenchVoiceSelection.isFrench(voice.language) else {
            throw PronunciationError.voiceUnavailable(identifier: voiceID)
        }
        stop()
        let session = NativeSpeechSession(requestID: requestID) { [weak self] id, event in
            self?.onEvent?(id, event)
        }
        self.session = session
        session.speak(text: text, voice: voice, speed: speed)
    }

    func stop() {
        session?.stop()
        session = nil
    }

    static func rate(for speed: PronunciationSpeed) -> Float {
        let rate = AVSpeechUtteranceDefaultSpeechRate * Float(speed.rawValue)
        return min(AVSpeechUtteranceMaximumSpeechRate, max(AVSpeechUtteranceMinimumSpeechRate, rate))
    }

    static func makeUtterance(text: String, speed: PronunciationSpeed) -> AVSpeechUtterance {
        let utterance = AVSpeechUtterance(string: text)
        utterance.rate = rate(for: speed)
        return utterance
    }

    static func applyPlaybackVolume(to utterance: AVSpeechUtterance, resolvedVoiceID: String) {
        #if os(macOS)
        if resolvedVoiceID == "com.apple.voice.compact.fr-FR.Thomas" {
            utterance.volume = 0.70
        }
        #endif
    }
}

// A fresh session gives each utterance its own callback identity. Replaced sessions
// cannot attribute a delayed cancellation/finish to their replacement.
@MainActor
private final class NativeSpeechSession: NSObject, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    private let requestID: UUID
    private let onEvent: @MainActor (UUID, SpeechEvent) -> Void

    init(requestID: UUID, onEvent: @escaping @MainActor (UUID, SpeechEvent) -> Void) {
        self.requestID = requestID
        self.onEvent = onEvent
        super.init()
        synthesizer.delegate = self
    }

    func speak(text: String, voice: AVSpeechSynthesisVoice, speed: PronunciationSpeed) {
        let utterance = NativeSpeechDriver.makeUtterance(text: text, speed: speed)
        utterance.voice = voice
        NativeSpeechDriver.applyPlaybackVolume(to: utterance, resolvedVoiceID: voice.identifier)
        synthesizer.speak(utterance)
    }

    func stop() {
        synthesizer.stopSpeaking(at: .immediate)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        send(.started)
    }

    nonisolated func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer, willSpeakRangeOfSpeechString characterRange: NSRange, utterance: AVSpeechUtterance
    ) {
        send(.willSpeak(characterRange))
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        send(.finished)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        send(.cancelled)
    }

    private nonisolated func send(_ event: SpeechEvent) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            onEvent(requestID, event)
        }
    }
}
