import Foundation

/// The filter a track rides through an Automix transition: a low-pass that can
/// close over the outgoing track, and a high-pass that can lift the low end out
/// of one side of a blend.
///
/// ## The filter
///
/// A topology-preserving (trapezoidal-integrator) state-variable filter, two
/// second-order sections cascaded to a 24 dB/octave Butterworth response — the
/// usual DJ-filter slope.
///
/// ## Automation
///
/// `setCutoffs` sets targets; the processor glides its cutoffs towards them
/// geometrically (so a sweep sounds even across octaves) every `glideFrames`
/// frames. Safe to call from any thread, as often as a transition ticks.
public final class TransitionFilterProcessor: FloatAudioProcessor, @unchecked Sendable {

    /// A low-pass at or above this is doing nothing audible, so it counts as off.
    public static let openHz: Float = 20_000

    /// A high-pass at or below this is doing nothing audible, so it counts as off.
    public static let offHz: Float = 20

    /// Nothing musical wants the low end lifted above this, and a typo shouldn't be able to.
    public static let maxHighPassHz: Float = 2_000

    /// Longest beat-synced echo delay time supported on a transition deck.
    public static let maxEchoSeconds: Float = 1.0

    /// Echo feedback gain (keeps repeats warm and bounded below self-oscillation).
    public static let echoFeedback: Float = 0.48

    private struct RenderState {
        var sampleRate: Float = 0
        var channelCount = 0
        var currentLowPassHz: Float = TransitionFilterProcessor.openHz
        var currentHighPassHz: Float = TransitionFilterProcessor.offHz
        /// Two integrator states per second-order section, per channel.
        var lowState: UnsafeMutablePointer<Float>?
        var highState: UnsafeMutablePointer<Float>?
        var stateCount = 0
        /// Preallocated per-channel circular delay buffer for beat-synced echo-out transitions.
        var echoBuffer: UnsafeMutablePointer<Float>?
        var echoCapacity = 0
        var echoBufferCount = 0
        var echoWriteIndex = 0
        var currentEchoSeconds: Float = 0
        var currentEchoWet: Float = 0
        /// What was last published to `current`, so the audio thread only writes on change.
        var publishedCurrent: Int64 = 0
        var publishedEchoWet: Int64 = 0
    }

    /// Target cutoffs, low-pass and high-pass, packed into one word.
    private let target = AtomicWord(FloatPair.pack(TransitionFilterProcessor.openHz, TransitionFilterProcessor.offHz))

    /// The audio thread's current cutoffs, for `isFiltering` to see the tail of a glide.
    private let current = AtomicWord(FloatPair.pack(TransitionFilterProcessor.openHz, TransitionFilterProcessor.offHz))

    /// Target echo `(seconds, wetSend)` packed into one word.
    private let echoTarget = AtomicWord(FloatPair.pack(0, 0))

    /// Audio thread's current smoothed echo wet level (for `isFiltering` / `isEchoing`).
    private let echoCurrent = AtomicWord(FloatPair.pack(0, 0))

    private let render: UnsafeMutablePointer<RenderState>
    private let coefficients: UnsafeMutablePointer<Float>
    private let lowA1: UnsafeMutablePointer<Float>
    private let lowA2: UnsafeMutablePointer<Float>
    private let lowA3: UnsafeMutablePointer<Float>
    private let highA1: UnsafeMutablePointer<Float>
    private let highA2: UnsafeMutablePointer<Float>
    private let highA3: UnsafeMutablePointer<Float>
    private let highK: UnsafeMutablePointer<Float>

    public init() {
        let stages = Self.stages
        render = .allocate(capacity: 1)
        var initial = RenderState()
        initial.publishedCurrent = FloatPair.pack(Self.openHz, Self.offHz)
        render.initialize(to: initial)
        coefficients = .allocate(capacity: stages * 7)
        coefficients.initialize(repeating: 0, count: stages * 7)
        lowA1 = coefficients
        lowA2 = coefficients + stages
        lowA3 = coefficients + stages * 2
        highA1 = coefficients + stages * 3
        highA2 = coefficients + stages * 4
        highA3 = coefficients + stages * 5
        highK = coefficients + stages * 6
    }

    deinit {
        render.pointee.lowState?.deallocate()
        render.pointee.highState?.deallocate()
        render.pointee.echoBuffer?.deallocate()
        render.deallocate()
        coefficients.deallocate()
    }

    // ---- Settings side -----------------------------------------------------

    /// Aims the filter. [lowPassHz] at or above `openHz` and [highPassHz] at or
    /// below `offHz` mean "not filtering", which is the state this returns to
    /// between transitions.
    ///
    /// NaN reads as "not filtering": once in the glide it would turn every
    /// coefficient, and then the filter state, into NaN for the rest of the item.
    public func setCutoffs(lowPassHz: Float, highPassHz: Float) {
        let low = lowPassHz.isNaN ? Self.openHz : min(max(lowPassHz, Self.minHz), Self.openHz)
        let high = highPassHz.isNaN ? Self.offHz : min(max(highPassHz, Self.offHz), Self.maxHighPassHz)
        target.store(FloatPair.pack(low, high))
    }

    /// Parks both filters. Glided, not snapped.
    public func open() {
        setCutoffs(lowPassHz: Self.openHz, highPassHz: Self.offHz)
    }

    /// Configures beat-synced echo-out send (`seconds` in `0...maxEchoSeconds`, `wet` in `0...0.85`).
    public func setEcho(seconds: Float, wet: Float) {
        let clampedSeconds = seconds.isFinite ? min(max(seconds, 0), Self.maxEchoSeconds) : 0
        let clampedWet = wet.isFinite ? min(max(wet, 0), 0.85) : 0
        echoTarget.store(FloatPair.pack(clampedSeconds, clampedWet))
    }

    /// Current target echo parameters.
    public var targetEcho: (seconds: Float, wet: Float) {
        let (seconds, wet) = FloatPair.unpack(echoTarget.load())
        return (seconds, wet)
    }

    /// Whether the echo send is active or decaying.
    public var isEchoing: Bool {
        let (_, targetWet) = FloatPair.unpack(echoTarget.load())
        let (_, currentWet) = FloatPair.unpack(echoCurrent.load())
        return targetWet > Self.settledEchoWet || currentWet > Self.settledEchoWet
    }

    /// The cutoffs the filter is aiming at.
    public var targetCutoffs: (lowPassHz: Float, highPassHz: Float) {
        let (low, high) = FloatPair.unpack(target.load())
        return (low, high)
    }

    /// Whether either filter or the echo send is active or gliding back to bypassed.
    public var isFiltering: Bool {
        let (targetLow, targetHigh) = FloatPair.unpack(target.load())
        let (currentLow, currentHigh) = FloatPair.unpack(current.load())
        return targetLow < Self.openHz || targetHigh > Self.offHz ||
            currentLow < Self.openHz - Self.settledHz || currentHigh > Self.offHz + Self.settledHz ||
            isEchoing
    }

    // ---- Audio side --------------------------------------------------------

    public func configure(sampleRate: Double, channelCount: Int) {
        let rs = render
        rs.pointee.sampleRate = Float(sampleRate)
        rs.pointee.channelCount = max(channelCount, 0)
        let required = rs.pointee.channelCount * Self.stages * 2
        if rs.pointee.stateCount != required {
            rs.pointee.lowState?.deallocate()
            rs.pointee.highState?.deallocate()
            rs.pointee.lowState = required > 0 ? .allocate(capacity: required) : nil
            rs.pointee.highState = required > 0 ? .allocate(capacity: required) : nil
            rs.pointee.stateCount = required
        }
        rs.pointee.lowState?.initialize(repeating: 0, count: required)
        rs.pointee.highState?.initialize(repeating: 0, count: required)
        let capacity = sampleRate > 0 && rs.pointee.channelCount > 0
            ? Int((sampleRate * Double(Self.maxEchoSeconds)).rounded(.up)) + 16
            : 0
        let echoCount = capacity * rs.pointee.channelCount
        if rs.pointee.echoBufferCount != echoCount {
            rs.pointee.echoBuffer?.deallocate()
            rs.pointee.echoBuffer = echoCount > 0 ? .allocate(capacity: echoCount) : nil
            rs.pointee.echoCapacity = capacity
            rs.pointee.echoBufferCount = echoCount
        }
        rs.pointee.echoBuffer?.initialize(repeating: 0, count: echoCount)
        rs.pointee.echoWriteIndex = 0
        rs.pointee.currentEchoSeconds = 0
        rs.pointee.currentEchoWet = 0
        snapToTarget()
    }

    /// Filters [channels] in place. Headroom is preserved: nothing is clamped to ±1.
    public func process(_ channels: DSPChannels) {
        let rs = render
        let channelCount = rs.pointee.channelCount
        let frameCount = channels.frameCount
        guard frameCount > 0, channelCount >= 1, rs.pointee.sampleRate > 0,
              channels.channelCount == channelCount,
              let lowState = rs.pointee.lowState, let highState = rs.pointee.highState else { return }

        let (targetLow, targetHigh) = FloatPair.unpack(target.load())
        let (targetEchoSeconds, targetEchoWet) = FloatPair.unpack(echoTarget.load())
        let filterParked = targetLow >= Self.openHz && targetHigh <= Self.offHz &&
            rs.pointee.currentLowPassHz >= Self.openHz - Self.settledHz &&
            rs.pointee.currentHighPassHz <= Self.offHz + Self.settledHz
        let echoParked = targetEchoWet <= Self.settledEchoWet && rs.pointee.currentEchoWet <= Self.settledEchoWet
        if filterParked && echoParked && rs.pointee.currentEchoWet == 0 { return }

        let stride = channels.stride
        let stages = Self.stages
        if !filterParked {
            var remaining = frameCount
            var frameOffset = 0
            while remaining > 0 {
                let subBlock = min(remaining, Self.glideFrames)
                rs.pointee.currentLowPassHz = Self.glide(rs.pointee.currentLowPassHz, targetLow)
                rs.pointee.currentHighPassHz = Self.glide(rs.pointee.currentHighPassHz, targetHigh)
                let lowOn = rs.pointee.currentLowPassHz < Self.openHz - Self.settledHz
                let highOn = rs.pointee.currentHighPassHz > Self.offHz + Self.settledHz
                if lowOn { updateLowCoefficients() }
                if highOn { updateHighCoefficients() }

                var channel = 0
                while channel < channelCount {
                    let base = channels.base(of: channel)
                    let low = lowState + channel * stages * 2
                    let high = highState + channel * stages * 2
                    var frame = 0
                    while frame < subBlock {
                        let index = (frameOffset + frame) * stride
                        var sample = base[index]
                        if lowOn {
                            var stage = 0
                            while stage < stages {
                                let integrators = low + stage * 2
                                let ic1 = integrators[0]
                                let ic2 = integrators[1]
                                let v3 = sample - ic2
                                let v1 = lowA1[stage] * ic1 + lowA2[stage] * v3
                                let v2 = ic2 + lowA2[stage] * ic1 + lowA3[stage] * v3
                                integrators[0] = 2 * v1 - ic1
                                integrators[1] = 2 * v2 - ic2
                                sample = v2
                                stage += 1
                            }
                        }
                        if highOn {
                            var stage = 0
                            while stage < stages {
                                let integrators = high + stage * 2
                                let ic1 = integrators[0]
                                let ic2 = integrators[1]
                                let v3 = sample - ic2
                                let v1 = highA1[stage] * ic1 + highA2[stage] * v3
                                let v2 = ic2 + highA2[stage] * ic1 + highA3[stage] * v3
                                integrators[0] = 2 * v1 - ic1
                                integrators[1] = 2 * v2 - ic2
                                sample -= highK[stage] * v1 + v2
                                stage += 1
                            }
                        }
                        base[index] = sample
                        frame += 1
                    }
                    channel += 1
                }
                frameOffset += subBlock
                remaining -= subBlock
            }
        }
        if !echoParked, let echoBuf = rs.pointee.echoBuffer, rs.pointee.echoCapacity > 1 {
            if targetEchoSeconds > 0 { rs.pointee.currentEchoSeconds = targetEchoSeconds }
            let capacity = rs.pointee.echoCapacity
            let delaySamples = min(max(Int((rs.pointee.currentEchoSeconds * rs.pointee.sampleRate).rounded()), 1), capacity - 1)
            var writeIndex = rs.pointee.echoWriteIndex
            var wet = rs.pointee.currentEchoWet
            var frame = 0
            while frame < frameCount {
                wet += (targetEchoWet - wet) * Self.echoGlideRate
                let readIndex = (writeIndex + capacity - delaySamples) % capacity
                var channel = 0
                while channel < channelCount {
                    let base = channels.base(of: channel)
                    let idx = frame * stride
                    let dry = base[idx]
                    let ring = echoBuf + channel * capacity
                    let delayed = ring[readIndex]
                    let fb = dry + delayed * Self.echoFeedback
                    ring[writeIndex] = fb.isFinite ? fb : 0
                    let out = dry + wet * delayed
                    base[idx] = out.isFinite ? out : dry
                    channel += 1
                }
                writeIndex += 1
                if writeIndex >= capacity { writeIndex = 0 }
                frame += 1
            }
            rs.pointee.echoWriteIndex = writeIndex
            rs.pointee.currentEchoWet = wet
        } else if echoParked && rs.pointee.currentEchoWet != 0 {
            rs.pointee.currentEchoWet = 0
            if let echoBuf = rs.pointee.echoBuffer, rs.pointee.echoBufferCount > 0 {
                echoBuf.update(repeating: 0, count: rs.pointee.echoBufferCount)
            }
            rs.pointee.echoWriteIndex = 0
        }
        publishCurrent()
    }

    public func flush() {
        let rs = render
        rs.pointee.lowState?.update(repeating: 0, count: rs.pointee.stateCount)
        rs.pointee.highState?.update(repeating: 0, count: rs.pointee.stateCount)
        if rs.pointee.echoBufferCount > 0 {
            rs.pointee.echoBuffer?.update(repeating: 0, count: rs.pointee.echoBufferCount)
        }
        rs.pointee.echoWriteIndex = 0
        rs.pointee.currentEchoWet = 0
        snapToTarget()
    }

    public func reset() {
        target.store(FloatPair.pack(Self.openHz, Self.offHz))
        echoTarget.store(FloatPair.pack(0, 0))
        let rs = render
        rs.pointee.lowState?.deallocate()
        rs.pointee.highState?.deallocate()
        rs.pointee.echoBuffer?.deallocate()
        rs.pointee.lowState = nil
        rs.pointee.highState = nil
        rs.pointee.echoBuffer = nil
        rs.pointee.stateCount = 0
        rs.pointee.echoCapacity = 0
        rs.pointee.echoBufferCount = 0
        rs.pointee.echoWriteIndex = 0
        rs.pointee.currentEchoSeconds = 0
        rs.pointee.currentEchoWet = 0
        rs.pointee.channelCount = 0
        rs.pointee.sampleRate = 0
        snapToTarget()
    }

    // ---- Filter ------------------------------------------------------------

    private func snapToTarget() {
        let (low, high) = FloatPair.unpack(target.load())
        render.pointee.currentLowPassHz = low
        render.pointee.currentHighPassHz = high
        publishCurrent()
    }

    private func publishCurrent() {
        let packed = FloatPair.pack(render.pointee.currentLowPassHz, render.pointee.currentHighPassHz)
        if packed != render.pointee.publishedCurrent {
            current.store(packed)
            render.pointee.publishedCurrent = packed
        }
        let echoPacked = FloatPair.pack(render.pointee.currentEchoSeconds, render.pointee.currentEchoWet)
        if echoPacked != render.pointee.publishedEchoWet {
            echoCurrent.store(echoPacked)
            render.pointee.publishedEchoWet = echoPacked
        }
    }

    @inline(__always)
    private static func glide(_ current: Float, _ target: Float) -> Float {
        let from = log(max(current, minHz))
        let to = log(max(target, minHz))
        return exp(from + (to - from) * glideRate)
    }

    private func usableCutoff(_ hz: Float) -> Float {
        min(max(hz, Self.minHz), render.pointee.sampleRate * Self.maxCutoffFraction)
    }

    private func updateLowCoefficients() {
        let sampleRate = render.pointee.sampleRate
        guard sampleRate > 0 else { return }
        let g = Float(tan(Double.pi * Double(usableCutoff(render.pointee.currentLowPassHz)) / Double(sampleRate)))
        var stage = 0
        while stage < Self.stages {
            let k = 1 / Self.butterworthQ(stage)
            let a1 = 1 / (1 + g * (g + k))
            lowA1[stage] = a1
            lowA2[stage] = g * a1
            lowA3[stage] = g * (g * a1)
            stage += 1
        }
    }

    private func updateHighCoefficients() {
        let sampleRate = render.pointee.sampleRate
        guard sampleRate > 0 else { return }
        let g = Float(tan(Double.pi * Double(usableCutoff(render.pointee.currentHighPassHz)) / Double(sampleRate)))
        var stage = 0
        while stage < Self.stages {
            let k = 1 / Self.butterworthQ(stage)
            let a1 = 1 / (1 + g * (g + k))
            highA1[stage] = a1
            highA2[stage] = g * a1
            highA3[stage] = g * (g * a1)
            highK[stage] = k
            stage += 1
        }
    }

    // ---- Constants ---------------------------------------------------------

    static let minHz: Float = 10

    /// Two cascaded second-order sections: 24 dB/octave.
    static let stages = 2

    /// Section Qs for a maximally flat (Butterworth) fourth-order response.
    @inline(__always)
    static func butterworthQ(_ stage: Int) -> Float {
        stage == 0 ? 0.54120 : 1.30656
    }

    /// Frames between coefficient updates. About 1.5 ms at 44.1 kHz.
    static let glideFrames = 64

    /// Per-sub-block glide fraction. About a 30 ms time constant, just under one fade tick.
    static let glideRate: Float = 0.05

    /// How close to a parked value counts as parked, so a glide terminates.
    static let settledHz: Float = 1

    /// Echo wet threshold below which the delay line is considered settled/bypassed.
    static let settledEchoWet: Float = 0.0005

    /// Per-frame smoothing rate for echo wet level (~11 ms at 44.1 kHz).
    static let echoGlideRate: Float = 0.002

    /// Keeps `tan` away from its pole at Nyquist.
    static let maxCutoffFraction: Float = 0.45
}

/// The two filters a transition rides: one over the track arriving, one over
/// the track leaving.
///
/// A protocol rather than the processors themselves so the crossfade controller
/// stays testable without an audio pipeline, and so it never has to know that
/// "incoming" and "outgoing" are two players whose roles swap at the handover.
public protocol TransitionFilters: AnyObject {
    /// The track fading up — the main player, once the handover has passed it the queue.
    func incoming(lowPassHz: Float, highPassHz: Float)

    /// The track fading out.
    func outgoing(lowPassHz: Float, highPassHz: Float)

    /// Parks both. Called whenever a transition ends, however it ended.
    func open()
}

extension TransitionFilters {
    public func open() {
        incoming(lowPassHz: TransitionFilterProcessor.openHz, highPassHz: TransitionFilterProcessor.offHz)
        outgoing(lowPassHz: TransitionFilterProcessor.openHz, highPassHz: TransitionFilterProcessor.offHz)
    }
}

/// For callers with no audio pipeline to filter — tests, and the default wiring.
public final class NoTransitionFilters: TransitionFilters {
    public init() {}
    public func incoming(lowPassHz: Float, highPassHz: Float) {}
    public func outgoing(lowPassHz: Float, highPassHz: Float) {}
}
