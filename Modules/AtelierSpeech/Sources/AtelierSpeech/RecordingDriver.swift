import AVFoundation
import Foundation

@MainActor
protocol RecordingDriver: AnyObject {
    var onEvent: (@MainActor (UUID, SpeechEvent) -> Void)? { get set }
    func play(_ recording: Recording, speed: PronunciationSpeed, requestID: UUID) throws(PronunciationError)
    func updateSpeed(_ speed: PronunciationSpeed, requestID: UUID) -> Bool
    func stop()
}

@MainActor
final class NativeRecordingDriver: RecordingDriver {
    var onEvent: (@MainActor (UUID, SpeechEvent) -> Void)?
    private var session: NativeRecordingSession?

    func play(_ recording: Recording, speed: PronunciationSpeed, requestID: UUID) throws(PronunciationError) {
        stop()
        let player = try Self.makePlayer(recording: recording, speed: speed)
        let session = NativeRecordingSession(player: player, requestID: requestID) { [weak self] id, event in
            self?.onEvent?(id, event)
        }
        self.session = session
        guard player.prepareToPlay(), player.play() else {
            stop()
            throw .recordingUnavailable(prompt: recording.prompt)
        }
        onEvent?(requestID, .started)
    }

    func updateSpeed(_ speed: PronunciationSpeed, requestID: UUID) -> Bool {
        session?.updateSpeed(speed, requestID: requestID) ?? false
    }

    static func makePlayer(recording: Recording, speed: PronunciationSpeed) throws(PronunciationError) -> AVAudioPlayer {
        let data = try recording.verifiedData()
        let player: AVAudioPlayer
        do {
            player = try AVAudioPlayer(data: data, fileTypeHint: AVFileType.mp3.rawValue)
        } catch {
            throw .recordingUnavailable(prompt: recording.prompt)
        }
        player.enableRate = true
        player.rate = Float(speed.rawValue)
        return player
    }

    func stop() {
        session?.stop()
        session = nil
    }
}

@MainActor
private final class NativeRecordingSession: NSObject, AVAudioPlayerDelegate {
    private let player: AVAudioPlayer
    private let requestID: UUID
    private let onEvent: @MainActor (UUID, SpeechEvent) -> Void

    init(player: AVAudioPlayer, requestID: UUID, onEvent: @escaping @MainActor (UUID, SpeechEvent) -> Void) {
        self.player = player
        self.requestID = requestID
        self.onEvent = onEvent
        super.init()
        player.delegate = self
    }

    func updateSpeed(_ speed: PronunciationSpeed, requestID: UUID) -> Bool {
        guard requestID == self.requestID, player.isPlaying else { return false }
        player.rate = Float(speed.rawValue)
        return true
    }

    func stop() {
        player.stop()
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        send(flag ? .finished : .cancelled)
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: (any Error)?) {
        send(.cancelled)
    }

    private nonisolated func send(_ event: SpeechEvent) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            onEvent(requestID, event)
        }
    }
}
