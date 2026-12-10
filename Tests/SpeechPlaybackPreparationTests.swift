import Foundation
import XCTest
@testable import AtelierCore

final class SpeechPlaybackPreparationTests: XCTestCase {
    @MainActor func testRapidReplacementSerializesPreparationAndOnlyStartsLatestRequest() async {
        let gate = PreparationGate()
        var starts = gate.starts.makeAsyncIterator()
        let preparation = SpeechPlaybackPreparation(prepare: gate.prepare)
        var events: [String] = []
        let owner = makeOwner()
        let drain = preparation.submit(owner: owner) {
            events.append("obsolete start")
        } failed: { _ in
            events.append("obsolete error")
        }
        _ = await starts.next()

        preparation.submit(owner: makeOwner()) {
            events.append("intermediate start")
        } failed: { _ in
            events.append("intermediate error")
        }
        preparation.submit(owner: owner) {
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
            let drain = preparation.submit(owner: owner) {
                XCTFail("Cancelled preparation must not start playback")
            } failed: { _ in
                XCTFail("Cancelled preparation must not present an error")
            }
            _ = await starts.next()
            preparation.cancel(control: UUID())
            preparation.cancel(scope: UUID())
            XCTAssertNotNil(preparation.pendingOwner)
            cancel()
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
        let failed = preparation.submit(owner: owner) {
            XCTFail("Failed preparation must not start playback")
        } failed: {
            error = $0 as? TestError
        }
        _ = await starts.next()
        gate.complete(.failure(TestError.activation))
        await failed.value
        XCTAssertEqual(error, .activation)
        XCTAssertNil(preparation.pendingOwner)

        var played = false
        let retry = preparation.submit(owner: owner) {
            played = true
        } failed: { _ in
            XCTFail("Successful preparation must not present an error")
        }
        _ = await starts.next()
        XCTAssertFalse(played)
        gate.complete(.success(()))
        await retry.value
        XCTAssertTrue(played)
    }

    private func makeOwner() -> SpeechPlaybackPreparation.Owner {
        .init(control: UUID(), scope: UUID())
    }

    private enum TestError: Error {
        case activation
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
