import Foundation

/// How much headroom the playing stream has for speculative work. This is not a network
/// type: fast cellular should behave just like fast Wi-Fi.
public enum PlaybackBufferPressure: Equatable, Sendable {
    case normal, low, sustained
}

/// AVPlayer's access log often has no throughput for custom resource loaders. Measure delivery
/// in seconds of contiguous audio gained per wall second, relative to the playback rate. A seek
/// or a change of item resets the measurement; a hole farther down the file is not playable yet.
struct StreamingBufferPolicy {
    private(set) var pressure: PlaybackBufferPressure = .normal
    private var sample: (time: TimeInterval, end: TimeInterval)?
    private var lastStarved: TimeInterval?
    private var lastStall: TimeInterval?

    mutating func stalled(at now: TimeInterval) {
        // A notification and a segmented-stream hold can describe the same stall.
        if let lastStall, now - lastStall < 1 { return }
        lastStall = now
        starved(at: now)
        sample = nil
    }

    private mutating func starved(at now: TimeInterval) {
        if let lastStarved, now - lastStarved <= 15 {
            pressure = .sustained
        } else {
            pressure = .low
        }
        lastStarved = now
    }

    mutating func observe(at now: TimeInterval, position: TimeInterval, ahead: TimeInterval,
                          rate: Double, complete: Bool) {
        guard position.isFinite, ahead.isFinite, rate.isFinite, rate > 0 else { return }
        let end = position + max(0, ahead)
        let seconds = ahead / rate
        if complete || seconds >= 12 {
            self = Self()
            return
        }
        // A resource loader may report no contiguous range even as its clock advances.
        // Missing telemetry is not a slow link. Real underruns are reported by stalled(at:).
        guard ahead > 0 else {
            sample = nil
            return
        }
        guard let previous = sample, now - previous.time <= 5, end >= previous.end - 0.1 else {
            sample = (now, end)
            return
        }
        let elapsed = now - previous.time
        guard elapsed >= 2 else { return }
        sample = (now, end)
        let delivered = (end - previous.end) / elapsed
        // A deliberately shallow but steady buffer isn't draining. Allow for timestamp jitter.
        if seconds < 6, delivered < rate * 0.98 {
            starved(at: now)
        } else if seconds >= 6, delivered >= rate * 1.25 {
            // A single burst into a nearly empty buffer isn't a recovery.
            pressure = .normal
        }
    }

    /// A single buffer burst is not proof the link can support a second request.
    func permitsPreloadRetry(ahead: TimeInterval, rate: Double, complete: Bool) -> Bool {
        pressure == .normal && rate > 0 && ahead > 0 && (complete || ahead >= 6 * rate)
    }

    func threshold(start: TimeInterval, resume: TimeInterval, rebuffering: Bool, rate: Double) -> TimeInterval {
        let baseline = rebuffering ? resume : start
        guard pressure != .normal else { return baseline }
        let cushion: TimeInterval = rebuffering ? (pressure == .sustained ? 8 : 6) : 1.5
        return max(baseline, min(10, cushion * rate))
    }
}
