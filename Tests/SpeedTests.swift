import XCTest
@testable import AtelierCore

final class SpeedTests: XCTestCase {
    @MainActor func testSpeedPersistsThroughRelaunchResetAndMinimalCloudRoundTrip() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AtelierSpeedTest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = StudyStore(directory: directory)
        XCTAssertEqual(store.rate, 1)
        for rate in [0.5, 0.75, 1, 1.25, 1.5, 2] {
            store.set("pref/rate", rate)
            XCTAssertEqual(store.rate, rate)
        }
        let reloaded = StudyStore(directory: directory)
        XCTAssertEqual(reloaded.rate, 2)
        reloaded.resetProgress()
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
}
