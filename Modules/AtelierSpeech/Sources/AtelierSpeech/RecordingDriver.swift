import AVFoundation
import Dispatch
import Foundation
import os

@MainActor
protocol RecordingDriver: AnyObject {
    var onEvent: (@MainActor (UUID, SpeechEvent) -> Void)? { get set }
    func play(_ recording: Recording, speed: PronunciationSpeed, requestID: UUID)
    func updateSpeed(_ speed: PronunciationSpeed, requestID: UUID)
    func stop()
    func afterStopping(_ action: @escaping @MainActor () -> Void)
}

protocol RecordingPlayer: AnyObject {
    var isPlaying: Bool { get }
    var rate: Float { get set }
    func prepareToPlay() -> Bool
    func play() -> Bool
    func stop()
}

@MainActor
final class NativeRecordingDriver: RecordingDriver {
    typealias PlayerFactory = @Sendable (Recording, PronunciationSpeed, @escaping @Sendable (Bool) -> Void)
        throws(PronunciationError) -> any RecordingPlayer

    var onEvent: (@MainActor (UUID, SpeechEvent) -> Void)?
    private let requested = OSAllocatedUnfairLock<UUID?>(initialState: nil)
    private let commands: AsyncStream<RecordingCommand>.Continuation
    private var stopping: UUID?
    private var onStopped: (@MainActor () -> Void)?

    convenience init() {
        self.init { recording, speed, complete throws(PronunciationError) in
            NativeRecordingPlayer(player: try Self.makePlayer(recording: recording, speed: speed), complete: complete)
        }
    }

    init(makePlayer: @escaping PlayerFactory) {
        let (stream, commands) = AsyncStream.makeStream(of: RecordingCommand.self)
        self.commands = commands
        let worker = RecordingWorker(requested: requested, makePlayer: makePlayer, commands: commands)
        let emit: @MainActor @Sendable (RecordingUpdate) -> Void = { [weak self] event in
            self?.receive(event)
        }
        Task { await worker.run(stream, emit: emit) }
    }

    deinit {
        requested.withLock { $0 = nil }
        commands.finish()
    }

    func play(_ recording: Recording, speed: PronunciationSpeed, requestID: UUID) {
        onStopped = nil
        requested.withLock { $0 = requestID }
        commands.yield(.start(recording, speed, requestID))
    }

    func updateSpeed(_ speed: PronunciationSpeed, requestID: UUID) {
        guard requested.withLock({ $0 == requestID }) else { return }
        commands.yield(.retime(speed, requestID))
    }

    func stop() {
        onStopped = nil
        let hadRequest = requested.withLock { id in
            let pending = id != nil
            id = nil
            return pending
        }
        guard hadRequest else { return }
        let token = UUID()
        stopping = token
        commands.yield(.stop(token))
    }

    func afterStopping(_ action: @escaping @MainActor () -> Void) {
        if stopping == nil { action() }
        else { onStopped = action }
    }

    private func receive(_ update: RecordingUpdate) {
        switch update {
        case .stopped(let token):
            guard stopping == token else { return }
            stopping = nil
            let action = onStopped
            onStopped = nil
            action?()
        case .playback(let id, let event):
            let current = requested.withLock { requested in
                guard requested == id else { return false }
                switch event {
                case .finished, .cancelled, .recordingFailed: requested = nil
                default: break
                }
                return true
            }
            if current { onEvent?(id, event) }
        }
    }

    nonisolated static func makePlayer(
        recording: Recording, speed: PronunciationSpeed
    ) throws(PronunciationError) -> AVAudioPlayer {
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
}

private enum RecordingCommand: Sendable {
    case start(Recording, PronunciationSpeed, UUID)
    case retime(PronunciationSpeed, UUID)
    case stop(UUID)
    case completed(UUID, Bool)
}

private enum RecordingUpdate: Sendable {
    case playback(UUID, SpeechEvent)
    case stopped(UUID)
}

private actor RecordingWorker {
    private nonisolated let queue = DispatchSerialQueue(label: "AtelierSpeech.recording", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let requested: OSAllocatedUnfairLock<UUID?>
    private let makePlayer: NativeRecordingDriver.PlayerFactory
    private let commands: AsyncStream<RecordingCommand>.Continuation
    private var active: (id: UUID, player: any RecordingPlayer)?

    init(requested: OSAllocatedUnfairLock<UUID?>, makePlayer: @escaping NativeRecordingDriver.PlayerFactory,
         commands: AsyncStream<RecordingCommand>.Continuation) {
        self.requested = requested
        self.makePlayer = makePlayer
        self.commands = commands
    }

    func run(_ stream: AsyncStream<RecordingCommand>, emit: @escaping @MainActor @Sendable (RecordingUpdate) -> Void) async {
        for await command in stream {
            switch command {
            case .start(let recording, let speed, let id):
                if let event = start(recording, speed: speed, id: id) {
                    await emit(.playback(id, event))
                }
            case .retime(let speed, let id):
                guard isCurrent(id), let active, active.id == id, active.player.isPlaying else { continue }
                let rate = Float(speed.rawValue)
                guard active.player.rate != rate else { continue }
                active.player.rate = rate
                await emit(.playback(id, .recordingSpeedChanged(speed)))
            case .stop(let token):
                releasePlayer()
                await emit(.stopped(token))
            case .completed(let id, let succeeded):
                guard active?.id == id else { continue }
                if succeeded { active = nil }
                else { releasePlayer() }
                await emit(.playback(id, succeeded ? .finished : .cancelled))
            }
        }
        releasePlayer()
    }

    private func isCurrent(_ id: UUID) -> Bool { requested.withLock { $0 == id } }

    private func start(_ recording: Recording, speed: PronunciationSpeed, id: UUID) -> SpeechEvent? {
        releasePlayer()
        guard isCurrent(id) else { return nil }
        let player: any RecordingPlayer
        do {
            player = try makePlayer(recording, speed) { [commands] succeeded in
                commands.yield(.completed(id, succeeded))
            }
        } catch {
            return .recordingFailed(error)
        }
        guard isCurrent(id) else { return nil }
        let prepared = player.prepareToPlay()
        // Stop can invalidate a request during hardware calls without holding the UI on the queue.
        guard isCurrent(id), prepared else {
            player.stop()
            return .recordingFailed(.recordingUnavailable(prompt: recording.prompt))
        }
        let playing = player.play()
        guard isCurrent(id), playing else {
            player.stop()
            return .recordingFailed(.recordingUnavailable(prompt: recording.prompt))
        }
        active = (id, player)
        return .started
    }

    private func releasePlayer() {
        active?.player.stop()
        active = nil
    }
}

private final class NativeRecordingPlayer: RecordingPlayer {
    private let player: AVAudioPlayer
    private let completion: NativeRecordingCompletion

    init(player: AVAudioPlayer, complete: @escaping @Sendable (Bool) -> Void) {
        self.player = player
        completion = NativeRecordingCompletion(complete: complete)
        player.delegate = completion
    }

    var isPlaying: Bool { player.isPlaying }
    var rate: Float {
        get { player.rate }
        set { player.rate = newValue }
    }
    func prepareToPlay() -> Bool { player.prepareToPlay() }
    func play() -> Bool { player.play() }
    func stop() { player.stop() }
}

private final class NativeRecordingCompletion: NSObject, Sendable {
    private let complete: @Sendable (Bool) -> Void
    init(complete: @escaping @Sendable (Bool) -> Void) { self.complete = complete }
}

extension NativeRecordingCompletion: AVAudioPlayerDelegate {
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) { complete(flag) }
    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: (any Error)?) { complete(false) }
}
