/*
 * BitChord: which transition style a pair of songs gets.
 * Ported from Android v1.12 / desktop playback/automix/engine/strategy.ts.
 *
 * Copyright (C) 2026 Kushagra Singh
 * GPL-3.0-or-later
 */

import Foundation

public struct PairFacts: Sendable, Equatable {
    public var haveAnalysis: Bool
    public var outGrid: Bool
    public var beatLocked: Bool
    public var keysClash: Bool
    public var vocalClash: Bool
    /// False when either probe window lacks enough measured vocal samples to judge clash.
    public var vocalCoverageKnown: Bool
    public var soft: Bool
    public var strongEntry: Bool
    public var runwaySec: Double
    public var barsAvailable: Int
    public var outId: String
    public var inId: String

    public init(
        haveAnalysis: Bool,
        outGrid: Bool,
        beatLocked: Bool,
        keysClash: Bool,
        vocalClash: Bool,
        vocalCoverageKnown: Bool = true,
        soft: Bool,
        strongEntry: Bool,
        runwaySec: Double,
        barsAvailable: Int,
        outId: String,
        inId: String
    ) {
        self.haveAnalysis = haveAnalysis
        self.outGrid = outGrid
        self.beatLocked = beatLocked
        self.keysClash = keysClash
        self.vocalClash = vocalClash
        self.vocalCoverageKnown = vocalCoverageKnown
        self.soft = soft
        self.strongEntry = strongEntry
        self.runwaySec = runwaySec
        self.barsAvailable = barsAvailable
        self.outId = outId
        self.inId = inId
    }
}

public struct MixDecision: Sendable, Equatable {
    public var style: MixStyle
    public var selected: MixStyleId
    public var strategy: String
    public var why: String
    public var substitute: String?

    public init(
        style: MixStyle,
        selected: MixStyleId,
        strategy: String,
        why: String,
        substitute: String? = nil
    ) {
        self.style = style
        self.selected = selected
        self.strategy = strategy
        self.why = why
        self.substitute = substitute
    }
}

public enum MixStrategy {
    public static let minRunwaySec = 1.5

    private struct Strategy {
        let name: String
        let why: String
        let applies: (PairFacts) -> Bool
        let candidates: (PairFacts) -> [(MixStyleId, Int)]
    }

    private static let strategies: [Strategy] = [
        Strategy(
            name: "groove",
            why: "one tempo, keys and vocals clear",
            applies: { $0.beatLocked && !$0.soft && !$0.keysClash && !$0.vocalClash && $0.vocalCoverageKnown },
            candidates: { f in
                [
                    (.bassSwap, 2),
                    (.filterSweep, 2),
                    (.earlyHandover, f.strongEntry ? 3 : 1),
                ]
            }
        ),
        Strategy(
            name: "groove-clash",
            why: "one tempo, but the keys or the vocals clash: kept short",
            applies: { $0.beatLocked && !$0.soft },
            candidates: { f in
                [
                    (.beatEchoOut, f.vocalClash ? 2 : 1),
                    (.quickSwap, f.vocalClash ? 1 : 2),
                ]
            }
        ),
        Strategy(
            name: "phrase",
            why: "tempi too far apart to match: placed on the phrase",
            applies: { $0.outGrid && !$0.soft },
            candidates: { f in
                if f.vocalClash || f.keysClash {
                    return [(.echoOut, 2), (.filterHandover, 1)]
                }
                return [(.filterHandover, 2), (.echoOut, 1)]
            }
        ),
        Strategy(
            name: "soft",
            why: "a loose pulse: no beat mix",
            applies: { $0.soft },
            candidates: { _ in [(.softLanding, 1)] }
        ),
    ]

    /// djb2 over the UTF-8 bytes of "out:in", as an unsigned 32-bit number.
    public static func pairHash(_ outId: String, _ inId: String) -> UInt64 {
        var h: UInt64 = 5381
        for byte in "\(outId):\(inId)".utf8 {
            h = ((h << 5) &+ h &+ UInt64(byte)) & 0xFFFF_FFFF
        }
        return h
    }

    private static func pick(_ candidates: [(MixStyleId, Int)], _ f: PairFacts) -> MixStyleId {
        let usable = candidates.filter { id, weight in
            let style = MixStyles.style(id)
            return weight > 0 && (!style.onGrid || style.minBars <= f.barsAvailable)
        }
        guard !usable.isEmpty else { return candidates[0].0 }
        let top = usable.map(\.1).max() ?? 0
        let tied = usable.filter { $0.1 == top }
        if tied.count == 1 { return tied[0].0 }
        let index = Int(pairHash(f.outId, f.inId) % UInt64(tied.count))
        return tied[index].0
    }

    public static func select(_ f: PairFacts) -> MixDecision {
        if f.runwaySec < minRunwaySec {
            return MixDecision(
                style: MixStyles.style(.seam),
                selected: .seam,
                strategy: "refused",
                why: "\(Double(Int(f.runwaySec * 10)) / 10.0) s left: gapless"
            )
        }
        if !f.haveAnalysis {
            return MixDecision(
                style: MixStyles.style(.crossfade),
                selected: .crossfade,
                strategy: "fallback",
                why: "not analysed in time"
            )
        }
        for strategy in strategies where strategy.applies(f) {
            let selected = pick(strategy.candidates(f), f)
            var style = MixStyles.style(selected)
            var substitute: String?
            if style.onGrid && style.minBars > f.barsAvailable {
                let shorter: MixStyleId = (style.beatMatched && f.barsAvailable >= MixStyles.style(.quickSwap).minBars)
                    ? .quickSwap
                    : .crossfade
                substitute = "short-runway \(selected.rawValue) → \(shorter.rawValue)"
                style = MixStyles.style(shorter)
            }
            let why = (strategy.name == "groove-clash" && !f.keysClash && !f.vocalClash && !f.vocalCoverageKnown)
                ? "one tempo, vocal coverage unknown: kept short"
                : strategy.why
            return MixDecision(style: style, selected: selected, strategy: strategy.name, why: why, substitute: substitute)
        }
        return MixDecision(
            style: MixStyles.style(.crossfade),
            selected: .crossfade,
            strategy: "fallback",
            why: f.outGrid ? "no strategy fits" : "this song has no beat grid at its end"
        )
    }
}
