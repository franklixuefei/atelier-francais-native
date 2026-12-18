import XCTest
@testable import AtelierCore

final class WelcomeCatRevealTests: XCTestCase {
    @MainActor func testLaunchClaimIsSharedAcrossWindowsAndResetsForANewProcess() {
        let currentProcess = LaunchIntroClaim()
        XCTAssertTrue(currentProcess.claim())
        XCTAssertFalse(currentProcess.claim(), "A second window or repeat appearance must not replay the intro")
        XCTAssertTrue(LaunchIntroClaim().claim(), "A fresh process gets its own intro")
    }

    func testDelayedFirstActiveFrameDoesNotConsumeAnyAnimation() throws {
        var presentation = LaunchIntroPresentation()
        let appearance = ContinuousClock.now
        let start = appearance.advanced(by: .seconds(5))
        XCTAssertTrue(presentation.isWaitingForFrame)
        XCTAssertNil(presentation.deadline)
        XCTAssertFalse(presentation.complete(at: start))
        XCTAssertEqual(presentation.frame(at: start, animated: true).pose(for: .f).opacity, 0)
        XCTAssertFalse(presentation.activeFramePassed(at: start, animated: true))
        let deadline = try XCTUnwrap(presentation.deadline)
        XCTAssertEqual(presentation.frame(at: start, animated: true).pose(for: .f).opacity, 0)
        let middle = start.advanced(by: .milliseconds(160))
        XCTAssertFalse(presentation.activeFramePassed(at: middle, animated: true))
        XCTAssertEqual(presentation.deadline, deadline)
        let opacity = presentation.frame(at: middle, animated: true).pose(for: .f).opacity
        XCTAssertGreaterThan(opacity, 0)
        XCTAssertLessThan(opacity, 1)
        XCTAssertEqual(deadline, start.advanced(by: .milliseconds(2630)))
        XCTAssertFalse(presentation.complete(at: deadline.advanced(by: .nanoseconds(-1))))
        XCTAssertTrue(presentation.complete(at: deadline))
        XCTAssertFalse(presentation.complete(at: deadline))
        XCTAssertFalse(presentation.activeFramePassed(at: deadline, animated: true))
    }

    func testStaticIntroWaitsForTheFrameRatherThanAClockDelay() {
        var presentation = LaunchIntroPresentation()
        let frame = ContinuousClock.now.advanced(by: .seconds(5))
        XCTAssertEqual(presentation.frame(at: frame, animated: false).pose(for: .ears), .init(opacity: 1))
        XCTAssertTrue(presentation.isWaitingForFrame)
        XCTAssertFalse(presentation.complete(at: frame))
        XCTAssertTrue(presentation.activeFramePassed(at: frame, animated: false))
        XCTAssertFalse(presentation.activeFramePassed(at: frame, animated: false))
        XCTAssertNil(presentation.deadline)
    }

    func testEachNonEarLetterHasVisibleIntermediateFramesInOrder() {
        let letters: [WelcomeCatReveal.Phase] = [.f, .r, .n, .cedilla, .i, .s]
        for (index, letter) in letters.enumerated() {
            let start = 90 + 180 * index
            XCTAssertEqual(frame(start).pose(for: letter), .init(opacity: 0))
            let early = frame(start + 40).pose(for: letter)
            let late = frame(start + 100).pose(for: letter)
            XCTAssertGreaterThan(early.opacity, 0)
            XCTAssertLessThan(early.opacity, late.opacity)
            XCTAssertLessThan(late.opacity, 1)
            XCTAssertEqual(late.scale, 1, "Letters fade without moving")
            XCTAssertEqual(frame(start + 145).pose(for: letter), .init(opacity: 1))
        }
        XCTAssertEqual(frame(1135).pose(for: .s).opacity, 1)
        XCTAssertEqual(frame(1410).pose(for: .ears).opacity, 0, "Leave 275 ms on the completed lowercase wordmark")
    }

    func testBothEarsShareTheOvershootAndSettleForSixHundredMilliseconds() {
        XCTAssertEqual(WelcomeCatReveal.Phase.ears.assets, ["WelcomeCatLeftEar", "WelcomeCatRightEar"])
        let emerging = frame(1510).pose(for: .ears)
        XCTAssertGreaterThan(emerging.opacity, 0)
        XCTAssertLessThan(emerging.opacity, 1)
        XCTAssertLessThan(emerging.scale, 1)
        let peak = frame(1680).pose(for: .ears)
        XCTAssertEqual(peak.opacity, 1)
        XCTAssertEqual(peak.scale, 1.12, accuracy: 0.001)
        let settling = frame(1780).pose(for: .ears)
        XCTAssertGreaterThan(settling.scale, 1)
        XCTAssertLessThan(settling.scale, peak.scale)
        for elapsed in [1880, 2100, 2480] {
            let held = frame(elapsed)
            XCTAssertEqual(held.artworkOpacity, 1)
            XCTAssertTrue(WelcomeCatReveal.Phase.allCases.allSatisfy { held.pose(for: $0) == .init(opacity: 1) })
        }
        XCTAssertEqual(frame(2555).artworkOpacity, 0.5, accuracy: 0.001)
        XCTAssertEqual(frame(2630).artworkOpacity, 0)
    }

    func testSkipDuringPopHoldOrFadeCannotEmitAnotherHandoff() throws {
        let start = ContinuousClock.now
        for elapsed in [0, 1650, 2110, 2555] {
            var presentation = LaunchIntroPresentation()
            XCTAssertFalse(presentation.activeFramePassed(at: start, animated: true))
            let deadline = try XCTUnwrap(presentation.deadline)
            let now = start.advanced(by: .milliseconds(elapsed))
            XCTAssertFalse(presentation.complete(at: now))
            XCTAssertTrue(presentation.finish())
            XCTAssertEqual(presentation.frame(at: now, animated: true).artworkOpacity, 0)
            XCTAssertFalse(presentation.finish())
            XCTAssertFalse(presentation.complete(at: deadline))
            XCTAssertFalse(presentation.activeFramePassed(at: deadline, animated: true))
        }
    }

    func testFinishingBeforeActivationCannotStartOrDismissAgain() {
        var presentation = LaunchIntroPresentation()
        let now = ContinuousClock.now
        XCTAssertTrue(presentation.finish())
        XCTAssertFalse(presentation.activeFramePassed(at: now, animated: true))
        XCTAssertNil(presentation.deadline)
        XCTAssertFalse(presentation.complete(at: now.advanced(by: .seconds(3))))
        XCTAssertFalse(presentation.finish())
    }

    private func frame(_ milliseconds: Int) -> WelcomeCatReveal.Frame {
        .init(elapsed: .milliseconds(milliseconds))
    }
}
