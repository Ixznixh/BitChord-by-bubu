import XCTest
@testable import PlaybackQueue

/// Ports AutoplayFallbackTest: when AutoPlay forgets its seed and tries the current track again.
final class AutoplayFallbackTests: XCTestCase {

    func testEnabledAutoplayRefreshesWhenTheCurrentTrackHasNothingAfterIt() {
        XCTAssertTrue(AutoplayPolicy.queueNeedsRefresh(enabled: true, repeatAll: false, currentIndex: 2, itemCount: 3, loadInProgress: false))
    }

    func testAnExistingQueueOrActiveLoadDoesNotStartADuplicateRefresh() {
        XCTAssertFalse(AutoplayPolicy.queueNeedsRefresh(enabled: true, repeatAll: false, currentIndex: 1, itemCount: 3, loadInProgress: false))
        XCTAssertFalse(AutoplayPolicy.queueNeedsRefresh(enabled: true, repeatAll: false, currentIndex: 2, itemCount: 3, loadInProgress: true))
    }

    func testDisabledAutoplayRepeatAllAndAMissingCurrentTrackDoNotRefresh() {
        XCTAssertFalse(AutoplayPolicy.queueNeedsRefresh(enabled: false, repeatAll: false, currentIndex: 0, itemCount: 1, loadInProgress: false))
        XCTAssertFalse(AutoplayPolicy.queueNeedsRefresh(enabled: true, repeatAll: true, currentIndex: 0, itemCount: 1, loadInProgress: false))
        XCTAssertFalse(AutoplayPolicy.queueNeedsRefresh(enabled: true, repeatAll: false, currentIndex: -1, itemCount: 0, loadInProgress: false))
    }

    func testFailedLowQueueWithOneOrTwoTracksAheadSchedulesOneRetry() {
        XCTAssertTrue(AutoplayPolicy.shouldScheduleLowQueueRetry(enabled: true, repeatAll: false, loadFailed: true, upcomingCount: 1, retriesRemaining: 1))
        XCTAssertTrue(AutoplayPolicy.shouldScheduleLowQueueRetry(enabled: true, repeatAll: false, loadFailed: true, upcomingCount: 2, retriesRemaining: 1))
    }

    func testLongQueueEmptyQueueExhaustedBudgetDisabledOrRepeatAllDoNotScheduleLowQueueRetry() {
        XCTAssertFalse(AutoplayPolicy.shouldScheduleLowQueueRetry(enabled: true, repeatAll: false, loadFailed: true, upcomingCount: 0, retriesRemaining: 1))
        XCTAssertFalse(AutoplayPolicy.shouldScheduleLowQueueRetry(enabled: true, repeatAll: false, loadFailed: true, upcomingCount: 3, retriesRemaining: 1))
        XCTAssertFalse(AutoplayPolicy.shouldScheduleLowQueueRetry(enabled: true, repeatAll: false, loadFailed: false, upcomingCount: 1, retriesRemaining: 1))
        XCTAssertFalse(AutoplayPolicy.shouldScheduleLowQueueRetry(enabled: true, repeatAll: false, loadFailed: true, upcomingCount: 1, retriesRemaining: 0))
        XCTAssertFalse(AutoplayPolicy.shouldScheduleLowQueueRetry(enabled: false, repeatAll: false, loadFailed: true, upcomingCount: 1, retriesRemaining: 1))
        XCTAssertFalse(AutoplayPolicy.shouldScheduleLowQueueRetry(enabled: true, repeatAll: true, loadFailed: true, upcomingCount: 1, retriesRemaining: 1))
    }
}
