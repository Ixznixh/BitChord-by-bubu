import XCTest
@testable import Playback

final class StreamingBufferPolicyTests: XCTestCase {
    func testFastStartupAndFullyBufferedTailKeepTheirThresholds() {
        var policy = StreamingBufferPolicy()
        XCTAssertEqual(policy.threshold(start: 0.5, resume: 4, rebuffering: false, rate: 1), 0.5)
        policy.stalled(at: 1)
        XCTAssertEqual(policy.pressure, .low)
        policy.observe(at: 2, position: 95, ahead: 5, rate: 1, complete: true)
        XCTAssertEqual(policy.pressure, .normal)
        XCTAssertEqual(policy.threshold(start: 0.5, resume: 4, rebuffering: true, rate: 1), 4)
    }

    func testLowDeliveryOverTwoWindowsProtectsTheCurrentTrackUntilItRecovers() {
        var policy = StreamingBufferPolicy()
        policy.observe(at: 0, position: 0, ahead: 5, rate: 1, complete: false)
        policy.observe(at: 2, position: 2, ahead: 4, rate: 1, complete: false)
        XCTAssertEqual(policy.pressure, .low)
        policy.observe(at: 4, position: 4, ahead: 3, rate: 1, complete: false)
        XCTAssertEqual(policy.pressure, .sustained)
        XCTAssertEqual(policy.threshold(start: 0.5, resume: 4, rebuffering: true, rate: 1), 8)
        policy.observe(at: 6, position: 6, ahead: 5, rate: 1, complete: false)
        XCTAssertEqual(policy.pressure, .sustained, "one small burst is not a safe cushion")
        policy.observe(at: 8, position: 8, ahead: 10, rate: 1, complete: false)
        XCTAssertEqual(policy.pressure, .normal)
    }

    func testPreloadRetryWaitsForRecoveryEvenWithSixSecondsInHand() {
        var policy = StreamingBufferPolicy()
        XCTAssertFalse(policy.permitsPreloadRetry(ahead: 7, rate: 2, complete: false))
        XCTAssertTrue(policy.permitsPreloadRetry(ahead: 7, rate: 1, complete: false))
        policy.stalled(at: 0)
        XCTAssertFalse(policy.permitsPreloadRetry(ahead: 7, rate: 1, complete: false))
        policy.stalled(at: 2)
        XCTAssertFalse(policy.permitsPreloadRetry(ahead: 11, rate: 1, complete: false))
        policy.observe(at: 3, position: 30, ahead: 12, rate: 1, complete: false)
        XCTAssertTrue(policy.permitsPreloadRetry(ahead: 12, rate: 1, complete: false))
        XCTAssertTrue(policy.permitsPreloadRetry(ahead: 1, rate: 1, complete: true))
    }

    func testDuplicateStallNotificationsAndTimeSpentPausedDoNotEscalate() {
        var policy = StreamingBufferPolicy()
        policy.stalled(at: 1)
        policy.stalled(at: 1.1)
        XCTAssertEqual(policy.pressure, .low)
        policy.stalled(at: 30)
        XCTAssertEqual(policy.pressure, .low)
        policy.stalled(at: 34)
        XCTAssertEqual(policy.pressure, .sustained)
        XCTAssertLessThanOrEqual(policy.threshold(start: 0.5, resume: 4, rebuffering: true, rate: 2), 10)
    }

    func testMissingRangesAndSteadyShallowBuffersDoNotForceLowerQuality() {
        for ahead in [0.0, 3.0] {
            var policy = StreamingBufferPolicy()
            for time in stride(from: 0.0, through: 10.0, by: 2.0) {
                policy.observe(at: time, position: time, ahead: ahead, rate: 1, complete: false)
            }
            XCTAssertEqual(policy.pressure, .normal)
            policy.stalled(at: 11)
            policy.stalled(at: 14)
            XCTAssertEqual(policy.pressure, .sustained, "actual stalls still count without delivery samples")
        }
    }

    func testPlaybackSpeedIsPartOfTheDeliveryBudget() {
        var policy = StreamingBufferPolicy()
        policy.observe(at: 0, position: 0, ahead: 9, rate: 2, complete: false)
        policy.observe(at: 2, position: 4, ahead: 8, rate: 2, complete: false)
        XCTAssertEqual(policy.pressure, .low, "1.5 seconds of new audio per second is too slow at 2x")
    }
}
