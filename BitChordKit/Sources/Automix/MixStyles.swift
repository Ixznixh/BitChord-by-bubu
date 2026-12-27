/*
 * BitChord: Automix's transition styles, as data. Each style is a set of lanes
 * (gain, the three EQ bands, the filter cutoffs, the echo send) for the
 * outgoing and the incoming track, each lane a few keyframes over the blend's
 * 0...1 progress. Ported from Android v1.12 / desktop playback/automix/engine/styles.ts.
 *
 * Copyright (C) 2026 Kushagra Singh
 * GPL-3.0-or-later
 */

import Foundation

public enum MixStyleId: String, Sendable, Equatable, CaseIterable {
    case seam = "seam"
    case crossfade = "crossfade"
    case softLanding = "soft-landing"
    case filterHandover = "filter-handover"
    case echoOut = "echo-out"
    case bassSwap = "bass-swap"
    case filterSweep = "filter-sweep"
    case earlyHandover = "early-handover"
    case quickSwap = "quick-swap"
    case beatEchoOut = "beat-echo-out"

    public static func of(_ id: String) -> MixStyleId? {
        allCases.first { $0.rawValue == id }
    }
}

/// What a lane drives: fader (0...1), EQ bands (dB), high-pass / low-pass cutoffs (Hz), echo send (0...1).
public enum MixLane: String, Sendable, Equatable, CaseIterable {
    case gain, low, mid, high, hp, lp, echo
}

/// How a lane travels from the previous key to this one.
public enum MixEase: String, Sendable, Equatable {
    case linear, `in`, out, cos, sin
}

/// One keyframe: `value` at blend progress `at` (0...1), reached from the previous key along `ease`.
public struct MixKey: Sendable, Equatable {
    public var at: Double
    public var value: Double
    public var ease: MixEase

    public init(at: Double, value: Double, ease: MixEase = .linear) {
        self.at = at
        self.value = value
        self.ease = ease
    }
}

public struct MixStyle: Sendable, Equatable {
    public var id: MixStyleId
    public var name: String
    public var beatMatched: Bool
    public var onGrid: Bool
    public var bars: Int?
    public var minBars: Int
    public var seconds: Double?
    public var inStartsAt: Double
    public var bassSwapAt: Double?
    public var out: [MixLane: [MixKey]]
    public var into: [MixLane: [MixKey]]

    public var usesFilters: Bool {
        out[.hp] != nil || out[.lp] != nil || into[.hp] != nil || into[.lp] != nil
    }

    public var echoes: Bool { out[.echo] != nil }

    public var echoEndsAt: Double? { out[.echo]?.last?.at }
}

public enum MixStyles {
    public static let kill: Double = -12.0
    public static let softKill: Double = -9.0
    public static let openLow: Double = 20.0
    public static let openHigh: Double = 20_000.0

    private static func k(_ at: Double, _ value: Double, _ ease: MixEase = .linear) -> MixKey {
        MixKey(at: at, value: value, ease: ease)
    }

    private static let equalOut = [k(0, 1), k(1, 0, .cos)]
    private static let equalIn = [k(0, 0), k(1, 1, .sin)]

    private static func bassSwapOut(_ at: Double, _ width: Double, depth: Double = kill) -> [MixKey] {
        [k(0, 0), k(at - width / 2, 0), k(at + width / 2, depth)]
    }

    private static func bassSwapIn(_ at: Double, _ width: Double, depth: Double = kill) -> [MixKey] {
        [k(0, depth), k(at - width / 2, depth), k(at + width / 2, 0)]
    }

    public static let all: [MixStyleId: MixStyle] = {
        let list: [MixStyle] = [
            MixStyle(
                id: .seam, name: "gapless", beatMatched: false, onGrid: false,
                bars: nil, minBars: 0, seconds: 0.08, inStartsAt: 0, bassSwapAt: nil,
                out: [.gain: [k(0, 1), k(1, 0)]],
                into: [.gain: [k(0, 0), k(1, 1)]]
            ),
            MixStyle(
                id: .crossfade, name: "crossfade", beatMatched: false, onGrid: false,
                bars: nil, minBars: 0, seconds: 8.0, inStartsAt: 0, bassSwapAt: nil,
                out: [.gain: equalOut],
                into: [.gain: equalIn]
            ),
            MixStyle(
                id: .softLanding, name: "soft landing", beatMatched: false, onGrid: false,
                bars: nil, minBars: 0, seconds: 10.0, inStartsAt: 0, bassSwapAt: nil,
                out: [.gain: [k(0, 1), k(0.6, 0.75), k(1, 0, .cos)]],
                into: [
                    .gain: [k(0, 0), k(1, 1, .in)],
                    .low: [k(0, -6), k(0.7, -6), k(1, 0)],
                ]
            ),
            MixStyle(
                id: .filterHandover, name: "filter handover", beatMatched: false, onGrid: true,
                bars: 8, minBars: 2, seconds: nil, inStartsAt: 0, bassSwapAt: 0.5,
                out: [
                    .gain: equalOut,
                    .hp: [k(0, openLow), k(1, 1800)],
                    .low: bassSwapOut(0.5, 0.125),
                ],
                into: [
                    .gain: equalIn,
                    .lp: [k(0, 350), k(1, openHigh)],
                    .low: bassSwapIn(0.5, 0.125),
                ]
            ),
            MixStyle(
                id: .echoOut, name: "echo out", beatMatched: false, onGrid: true,
                bars: 4, minBars: 2, seconds: nil, inStartsAt: 0.4, bassSwapAt: nil,
                out: [
                    .echo: [k(0, 0), k(0.25, 0), k(0.45, 0.8), k(0.65, 0)],
                    .gain: [k(0, 1), k(0.25, 1), k(0.45, 0.7), k(0.65, 0, .cos)],
                    .hp: [k(0, openLow), k(0.25, openLow), k(0.45, 400, .in)],
                ],
                into: [
                    .gain: [k(0, 0), k(0.4, 0), k(0.7, 1, .sin)],
                    .low: [k(0, kill), k(0.6, kill), k(0.8, 0)],
                ]
            ),
            MixStyle(
                id: .bassSwap, name: "bass swap", beatMatched: true, onGrid: true,
                bars: 16, minBars: 8, seconds: nil, inStartsAt: 0, bassSwapAt: 0.5,
                out: [
                    .gain: equalOut,
                    .low: bassSwapOut(0.5, 0.0625),
                    .high: [k(0, 0), k(1, -8)],
                ],
                into: [
                    .gain: equalIn,
                    .low: bassSwapIn(0.5, 0.0625),
                    .high: [k(0, -8), k(1, 0)],
                ]
            ),
            MixStyle(
                id: .filterSweep, name: "filter sweep", beatMatched: true, onGrid: true,
                bars: 8, minBars: 8, seconds: nil, inStartsAt: 0, bassSwapAt: 0.5,
                out: [
                    .gain: [k(0, 1), k(0.5, 0.9), k(1, 0, .cos)],
                    .hp: [k(0, openLow), k(0.5, openLow), k(1, 1800, .in)],
                    .low: bassSwapOut(0.5, 0.125),
                ],
                into: [
                    .gain: [k(0, 0), k(0.5, 0.85, .sin), k(1, 1)],
                    .lp: [k(0, 400), k(0.6, openHigh, .out)],
                    .low: bassSwapIn(0.5, 0.125),
                ]
            ),
            MixStyle(
                id: .earlyHandover, name: "early handover", beatMatched: true, onGrid: true,
                bars: 8, minBars: 8, seconds: nil, inStartsAt: 0, bassSwapAt: 0.3,
                out: [
                    .gain: [k(0, 1), k(0.3, 0.8), k(1, 0, .cos)],
                    .low: bassSwapOut(0.3, 0.125),
                    .high: [k(0, 0), k(1, -10)],
                ],
                into: [
                    .gain: [k(0, 0), k(0.3, 1, .sin)],
                    .low: bassSwapIn(0.3, 0.125),
                ]
            ),
            MixStyle(
                id: .quickSwap, name: "quick swap", beatMatched: true, onGrid: true,
                bars: 4, minBars: 1, seconds: nil, inStartsAt: 0, bassSwapAt: 0.5,
                out: [
                    .gain: equalOut,
                    .low: bassSwapOut(0.5, 0.2, depth: softKill),
                    .mid: [k(0, 0), k(1, -6)],
                ],
                into: [
                    .gain: equalIn,
                    .low: bassSwapIn(0.5, 0.2, depth: softKill),
                ]
            ),
            MixStyle(
                id: .beatEchoOut, name: "echo out on the beat", beatMatched: true, onGrid: true,
                bars: 4, minBars: 2, seconds: nil, inStartsAt: 0, bassSwapAt: 0.5,
                out: [
                    .echo: [k(0, 0), k(0.3, 0), k(0.5, 0.75), k(0.6, 0)],
                    .gain: [k(0, 1), k(0.5, 1), k(0.6, 0, .in)],
                    .hp: [k(0, openLow), k(0.3, openLow), k(0.55, 500, .in)],
                ],
                into: [
                    .gain: [k(0, 0), k(0.4, 0.3), k(0.6, 1, .sin)],
                    .low: [k(0, kill), k(0.45, kill), k(0.55, 0)],
                ]
            ),
        ]
        return Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0) })
    }()

    public static func style(_ id: MixStyleId) -> MixStyle {
        all[id]!
    }

    public static func rest(_ lane: MixLane) -> Double {
        switch lane {
        case .gain: return 1.0
        case .low, .mid, .high, .echo: return 0.0
        case .hp: return openLow
        case .lp: return openHigh
        }
    }

    private static func shape(_ ease: MixEase, _ u: Double) -> Double {
        switch ease {
        case .in: return u * u
        case .out: return 1 - (1 - u) * (1 - u)
        case .sin: return sin(u * .pi / 2)
        case .cos: return 1 - cos(u * .pi / 2)
        case .linear: return u
        }
    }

    /// Evaluates a lane at blend progress `x` (0...1). Filters travel logarithmically in Hz.
    public static func laneValue(_ lane: MixLane, keys: [MixKey]?, at x: Double) -> Double {
        guard let keys, !keys.isEmpty else { return rest(lane) }
        if x <= keys[0].at { return keys[0].value }
        for i in 1..<keys.count {
            let a = keys[i - 1]
            let b = keys[i]
            if x > b.at { continue }
            let span = b.at - a.at
            let u = span > 0 ? shape(b.ease, (x - a.at) / span) : 1.0
            if lane == .hp || lane == .lp {
                return exp(log(a.value) + (log(b.value) - log(a.value)) * u)
            }
            return a.value + (b.value - a.value) * u
        }
        return keys[keys.count - 1].value
    }

    public static func value(_ style: MixStyle, outgoing: Bool, lane: MixLane, at x: Double) -> Double {
        laneValue(lane, keys: (outgoing ? style.out : style.into)[lane], at: x)
    }
}
