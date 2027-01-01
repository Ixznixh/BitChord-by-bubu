import XCTest
@testable import Playback

final class StreamingBufferPolicyTests: XCTestCase {
    func testFastStartupAndFullyBufferedTailKeepTheirThresholds() {
        var policy = StreamingBufferPolicy()
        XCTAssertEqual(policy.pressure, .normal)
        XCTAssertEqual(policy.threshold(start: 0.5, resume: 4, rebuffering: false, rate: 1), 0.5)
        XCTAssertEqual(policy.threshold(start: 0.5, resume: 4, rebuffering: true, rate: 1), 4)

        policy.stalled(at: 10)
        XCTAssertEqual(policy.pressure, .low)
        policy.observe(at: 12, position: 10, ahead: 2, rate: 1, complete: true)
        XCTAssertEqual(policy.pressure, .normal)
        XCTAssertTrue(policy.permitsPreloadRetry(ahead: 2, rate: 1, complete: true))
    }

    func testLowDeliveryOverTwoWindowsProtectsCurrentTrackUntilRecovery() {
        var policy = StreamingBufferPolicy()
        policy.observe(at: 0, position: 0, ahead: 4, rate: 1, complete: false)
        policy.observe(at: 2, position: 2, ahead: 3, rate: 1, complete: false)
        XCTAssertEqual(policy.pressure, .low)
        XCTAssertEqual(policy.threshold(start: 0.5, resume: 4, rebuffering: true, rate: 1), 6)

        policy.observe(at: 4, position: 4, ahead: 2, rate: 1, complete: false)
        XCTAssertEqual(policy.pressure, .sustained)
        XCTAssertEqual(policy.threshold(start: 0.5, resume: 4, rebuffering: true, rate: 1), 8)

        policy.observe(at: 6, position: 4, ahead: 5, rate: 1, complete: false)
        XCTAssertEqual(policy.pressure, .sustained, "a burst into a shallow buffer is not recovery")

        policy.observe(at: 8, position: 4, ahead: 8, rate: 1, complete: false)
        XCTAssertEqual(policy.pressure, .normal)
    }

    func testPreloadRetryWaitsForRecoveryEvenWithSixSecondsInHand() {
        var policy = StreamingBufferPolicy()
        XCTAssertTrue(policy.permitsPreloadRetry(ahead: 6, rate: 1, complete: false))
        XCTAssertFalse(policy.permitsPreloadRetry(ahead: 5.9, rate: 1, complete: false))
        XCTAssertFalse(policy.permitsPreloadRetry(ahead: 0, rate: 1, complete: false))

        policy.stalled(at: 5)
        XCTAssertEqual(policy.pressure, .low)
        XCTAssertFalse(policy.permitsPreloadRetry(ahead: 6, rate: 1, complete: false))
        XCTAssertFalse(policy.permitsPreloadRetry(ahead: 10, rate: 1, complete: false))

        policy.observe(at: 7, position: 5, ahead: 12, rate: 1, complete: false)
        XCTAssertEqual(policy.pressure, .normal)
        XCTAssertTrue(policy.permitsPreloadRetry(ahead: 12, rate: 1, complete: false))
    }

    func testDuplicateStallNotificationsAndMissingRangesDoNotEscalate() {
        var policy = StreamingBufferPolicy()
        policy.stalled(at: 10)
        policy.stalled(at: 10.5)
        XCTAssertEqual(policy.pressure, .low, "duplicate stall within 1s must not escalate")

        var telemetry = StreamingBufferPolicy()
        telemetry.observe(at: 0, position: 0, ahead: 0, rate: 1, complete: false)
        telemetry.observe(at: 3, position: 3, ahead: 0, rate: 1, complete: false)
        XCTAssertEqual(telemetry.pressure, .normal, "missing loaded ranges are not slow delivery")

        telemetry.observe(at: 6, position: 6, ahead: 3, rate: 1, complete: false)
        telemetry.observe(at: 8, position: 8, ahead: 3, rate: 1, complete: false)
        XCTAssertEqual(telemetry.pressure, .normal, "a steady shallow buffer is not draining")
    }

    func testPlaybackSpeedIsPartOfTheDeliveryBudget() {
        var policy = StreamingBufferPolicy()
        policy.observe(at: 0, position: 0, ahead: 8, rate: 2, complete: false)
        policy.observe(at: 2, position: 4, ahead: 7, rate: 2, complete: false)
        XCTAssertEqual(policy.pressure, .low, "1.5s delivered per wall second drains a 2x stream")
        XCTAssertEqual(policy.threshold(start: 0.5, resume: 4, rebuffering: true, rate: 2), 10)
        XCTAssertFalse(policy.permitsPreloadRetry(ahead: 10, rate: 2, complete: false))
    }
}
