/*
 * BitChord: plans the mix between two songs from their analysis.
 * Ported from Android v1.12 / desktop playback/automix/engine/planner.ts.
 *
 * Copyright (C) 2026 Kushagra Singh
 * GPL-3.0-or-later
 */

import Foundation

public struct MixGrid: Sendable, Equatable {
    public static let beatsPerBar = 4
    public static let beatsPerPhrase = 32

    public var beatSec: Double
    public var downbeatSec: Double
    public var bpm: Double
    public var confidence: Double

    public var barSec: Double { beatSec * Double(Self.beatsPerBar) }
    public var phraseSec: Double { beatSec * Double(Self.beatsPerPhrase) }

    public func phraseAtOrBefore(_ t: Double) -> Double {
        downbeatSec + floor((t - downbeatSec) / phraseSec) * phraseSec
    }

    public func phraseAtOrAfter(_ t: Double) -> Double {
        downbeatSec + ceil((t - downbeatSec) / phraseSec) * phraseSec
    }

    public func downbeatAtOrAfter(_ t: Double) -> Double {
        downbeatSec + ceil((t - downbeatSec) / barSec) * barSec
    }
}

public struct MixPlanInput: Sendable, Equatable {
    public var out: TrackAnalysis
    public var into: TrackAnalysis
    public var outId: String
    public var inId: String
    public var outDurationSec: Double
    public var inDurationSec: Double
    public var earliestOutSec: Double
    public var maxBars: Int
    public var seamReason: String?

    public init(
        out: TrackAnalysis,
        into: TrackAnalysis,
        outId: String,
        inId: String,
        outDurationSec: Double,
        inDurationSec: Double,
        earliestOutSec: Double = 0,
        maxBars: Int = 16,
        seamReason: String? = nil
    ) {
        self.out = out
        self.into = into
        self.outId = outId
        self.inId = inId
        self.outDurationSec = outDurationSec
        self.inDurationSec = inDurationSec
        self.earliestOutSec = earliestOutSec
        self.maxBars = maxBars
        self.seamReason = seamReason
    }
}

public struct MixPlan: Sendable, Equatable {
    public var style: MixStyle
    public var decision: MixDecision
    public var facts: PairFacts
    public var mixOutSec: Double
    public var mixInSec: Double
    public var inStartDelaySec: Double
    public var durationSec: Double
    public var rate: Double
    public var bars: Int?
    public var beatSec: Double?
    public var bassSwapAt: Double?
    public var outBpm: Double
    public var inBpm: Double

    public var describe: String {
        let sub = decision.substitute.map { " (\($0))" } ?? ""
        return "\(style.name) by \(decision.strategy): \(decision.why)\(sub)"
    }
}

public enum MixPlanner {
    public static let minGridConfidence = 0.2
    public static let lastPartShare = 0.75
    public static let echoRepeats = 5
    public static let maxEchoSeconds = 1.0

    private static let fadeCapSec = 20.0
    private static let fadeCapShare = 0.25
    private static let silenceDb = 45.0
    private static let levelEdgeSec = 0.25
    private static let endGuardSec = 0.3
    private static let barSteps = [16, 8, 4, 2, 1]
    private static let keyConfident = 0.25
    private static let sungShareThreshold = 0.3
    private static let vocalActive = 0.25
    private static let softBeatConfidence = 0.5
    private static let strongEntry = 0.8
    private static let searchPhrases = 2
    private static let scoreSpanSec = 15.0
    private static let inTailGuardSec = 15.0
    private static let maxSlowDown = 0.1
    private static let maxSpeedUp = 0.25

    public static func echoTailSeconds(_ echoSeconds: Double) -> Double {
        echoSeconds * Double(echoRepeats)
    }

    public static func stretchAllowed(_ rate: Double) -> Bool {
        rate >= 1 ? rate - 1 <= maxSpeedUp : 1 - rate <= maxSlowDown
    }

    public static func effectiveBlendBars(_ requestedBars: Int, fromConfidence: Double, toConfidence: Double) -> Int {
        let conf = min(fromConfidence, toConfidence)
        if conf >= 0.6 { return requestedBars }
        if conf >= 0.45 { return min(requestedBars, 8) }
        return min(requestedBars, 4)
    }

    private static func foldRate(_ raw: Double) -> Double {
        [raw, raw / 2, raw * 2].min(by: { abs($0 - 1) < abs($1 - 1) }) ?? raw
    }

    private static func mapConfidence(_ raw: Double) -> Double {
        min(max((raw - 0.35) / 0.6, 0), 1)
    }

    private static func gridOf(_ side: BeatSide?) -> MixGrid? {
        guard let side, side.bpm > 0,
              let downbeat = side.downbeats.first ?? side.beats.first else { return nil }
        return MixGrid(beatSec: 60.0 / side.bpm, downbeatSec: downbeat, bpm: side.bpm, confidence: mapConfidence(side.confidence))
    }

    private static func wholeGrid(_ a: TrackAnalysis, outgoing: Bool) -> MixGrid? {
        guard a.bpm > 0, a.beatInterval > 0 else { return nil }
        let barSec = a.beatInterval * Double(MixGrid.beatsPerBar)
        let downbeat: Double
        if outgoing {
            downbeat = a.downbeats.first ?? a.firstBeat
        } else {
            // Tail-only downbeats (when the head model failed) must never act as the incoming cue
            // floor; prefer an opening downbeat or firstBeat, otherwise project the phase back into
            // the opening bar.
            let openingLimit = a.duration > 0 ? min(BeatTracker.windowSeconds, a.duration * 0.5) : BeatTracker.windowSeconds
            if let first = a.downbeats.first, first.isFinite, first >= 0, first <= openingLimit {
                downbeat = first
            } else if a.firstBeat.isFinite, a.firstBeat > 0, a.firstBeat <= openingLimit {
                downbeat = a.firstBeat
            } else if let first = a.downbeats.first, first.isFinite, first >= 0, barSec > 0 {
                let phase = first.truncatingRemainder(dividingBy: barSec)
                downbeat = phase >= 0 ? phase : phase + barSec
            } else {
                downbeat = a.firstBeat.isFinite && a.firstBeat >= 0 ? a.firstBeat : 0
            }
        }
        return MixGrid(beatSec: a.beatInterval, downbeatSec: downbeat, bpm: 60.0 / a.beatInterval, confidence: mapConfidence(a.beatConfidence))
    }

    public static func gridFor(_ a: TrackAnalysis, outgoing: Bool) -> MixGrid? {
        guard a.isUsable else { return nil }
        return gridOf(outgoing ? a.tailBeats : a.headBeats) ?? wholeGrid(a, outgoing: outgoing)
    }

    private static func usableGrid(_ a: TrackAnalysis, outgoing: Bool) -> MixGrid? {
        guard let grid = gridFor(a, outgoing: outgoing), grid.confidence >= minGridConfidence else { return nil }
        return grid
    }

    private struct EnergyProfile {
        let curve: [EnergySample]
        let window: Double
        let last: Int
        let averages: [Double?]
        let peak: Double

        init(_ analysis: TrackAnalysis, grid: MixGrid?) {
            let curve = analysis.energyCurve
            self.curve = curve
            let window = grid.map { $0.beatSec * 16 } ?? 4.0
            self.window = window
            guard !curve.isEmpty, window > 0, let lastTime = curve.last?.time, lastTime.isFinite else {
                last = 0
                averages = []
                peak = 0
                return
            }
            let lastIndex = max(0, Int(lastTime / window))
            var sums = [Double](repeating: 0, count: lastIndex + 1)
            var counts = [Int](repeating: 0, count: lastIndex + 1)
            for sample in curve where sample.time.isFinite && sample.time >= 0 {
                let k = Int(floor(sample.time / window))
                guard k >= 0 && k <= lastIndex else { continue }
                sums[k] += sample.energy
                counts[k] += 1
            }
            var averages = [Double?](repeating: nil, count: lastIndex + 1)
            var maxAverage = 0.0
            for k in 0...lastIndex where counts[k] > 0 {
                let avg = sums[k] / Double(counts[k])
                averages[k] = avg
                if avg > maxAverage { maxAverage = avg }
            }
            last = lastIndex
            self.averages = averages
            peak = maxAverage
        }

        func value(at t: Double) -> Double {
            guard !curve.isEmpty, peak > 0 else { return 0.5 }
            let k = min(max(Int(floor(t / window)), 0), last)
            let here = averages[k] ?? curve.min(by: { abs($0.time - t) < abs($1.time - t) })!.energy
            return min(max(here / peak, 0), 1)
        }
    }

    public static func soundStart(_ a: TrackAnalysis) -> Double? {
        guard let floorLevel = silenceFloor(a),
              let head = a.levelWindows.first(where: { $0.startTime <= levelEdgeSec }),
              let first = head.values.firstIndex(where: { $0 > 0 && Double($0) >= floorLevel }) else { return nil }
        return head.startTime + Double(first) / head.frameRate
    }

    public static func soundEnd(_ a: TrackAnalysis, durationSec: Double) -> Double? {
        guard let floorLevel = silenceFloor(a),
              let tail = a.levelWindows.last(where: { $0.endTime >= durationSec - levelEdgeSec }),
              let last = tail.values.lastIndex(where: { $0 > 0 && Double($0) >= floorLevel }) else { return nil }
        return min(durationSec, tail.startTime + Double(last + 1) / tail.frameRate)
    }

    private static func silenceFloor(_ a: TrackAnalysis) -> Double? {
        guard let peak = a.levelWindows.compactMap({ $0.values.max().map(Double.init) }).max(), peak > 0 else {
            return nil
        }
        return peak - silenceDb / 60.0
    }

    public static func sungShare(_ windows: [CurveWindow], from: Double, to: Double) -> Double? {
        guard !windows.isEmpty, to > from else { return nil }
        var sung = 0
        var count = 0
        var covered = 0.0
        for w in windows {
            let a = max(0, Int(ceil((from - w.startTime) * w.frameRate)))
            let b = min(w.values.count, Int(floor((to - w.startTime) * w.frameRate)))
            guard b > a else { continue }
            for i in a..<b {
                let value = Double(w.values[i])
                // Exclude unmeasured sentinel samples (`< 0` or non-finite) from both count and coverage.
                guard value.isFinite, value >= 0 else { continue }
                count += 1
                if value > vocalActive { sung += 1 }
                covered += 1.0 / w.frameRate
            }
        }
        return (count > 0 && covered >= (to - from) * 0.8) ? Double(sung) / Double(count) : nil
    }

    private static let pitchMap: [String: Int] = [
        "C": 0, "C♯": 1, "C#": 1, "D♭": 1, "Db": 1, "D": 2, "D♯": 3, "D#": 3, "E♭": 3, "Eb": 3,
        "E": 4, "F": 5, "F♯": 6, "F#": 6, "G♭": 6, "Gb": 6, "G": 7, "G♯": 8, "G#": 8,
        "A♭": 8, "Ab": 8, "A": 9, "A♯": 10, "A#": 10, "B♭": 10, "Bb": 10, "B": 11,
    ]

    public struct CamelotKey: Sendable, Equatable {
        public var number: Int
        public var isMinor: Bool

        public init(number: Int, isMinor: Bool) {
            self.number = number
            self.isMinor = isMinor
        }
    }

    public static func camelot(_ key: String) -> CamelotKey? {
        let parts = key.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ").map(String.init)
        guard let pitch = parts.first.flatMap({ pitchMap[$0] }), parts.count >= 2 else { return nil }
        let isMinor: Bool
        switch parts[1].lowercased() {
        case "minor": isMinor = true
        case "major": isMinor = false
        default: return nil
        }
        let major = isMinor ? (pitch + 3) % 12 : pitch
        return CamelotKey(number: (7 * major + 7) % 12 + 1, isMinor: isMinor)
    }

    public static func camelotScore(_ from: CamelotKey, _ to: CamelotKey) -> Double {
        let dist = min((from.number - to.number + 12) % 12, (to.number - from.number + 12) % 12)
        if from.isMinor == to.isMinor {
            switch dist {
            case 0: return 3.0
            case 1: return 2.5
            case 2: return 1.0
            default: return 0.0
            }
        }
        return dist == 0 ? 2.5 : 0.0
    }

    public static func clampMixIn(_ mixIn: Double, into: TrackAnalysis, blendInputSec: Double, durationSec: Double) -> Double {
        let safe = max(0, mixIn)
        guard durationSec > 0 else { return safe }
        let outro = (into.outroStartTime > 0 && into.outroStartTime <= durationSec) ? into.outroStartTime : durationSec
        return min(safe, max(0, outro - blendInputSec - inTailGuardSec))
    }

    public static func plan(_ input: MixPlanInput) -> MixPlan {
        let out = input.out
        let into = input.into
        let haveAnalysis = out.isUsable && into.isUsable
        let outDur = input.outDurationSec > 0 ? input.outDurationSec : out.duration
        let inDur = input.inDurationSec > 0 ? input.inDurationSec : into.duration
        let measuredEnd = out.isUsable ? soundEnd(out, durationSec: outDur) : nil
        let fallbackEnd = (out.isUsable && out.contentEndTime > 1) ? out.contentEndTime : outDur
        let audibleEnd = min(outDur, measuredEnd ?? fallbackEnd)
        let inStart = into.isUsable ? max(0, soundStart(into) ?? into.audibleStartTime ?? 0) : 0
        let lastPart = min(lastPartShare * outDur, max(0, audibleEnd - endGuardSec))
        let earliest = max(max(0, input.earliestOutSec), lastPart)
        let fadeCap = min(fadeCapSec, fadeCapShare * outDur)
        let runwaySec = max(0, audibleEnd - endGuardSec - earliest)

        let outGrid = usableGrid(out, outgoing: true)
        let inGrid = haveAnalysis ? usableGrid(into, outgoing: false) : nil
        var rate = 1.0
        var beatLocked = false
        if let outGrid, let inGrid {
            rate = foldRate(outGrid.bpm / inGrid.bpm)
            beatLocked = stretchAllowed(rate)
        }
        let barsAvailable = outGrid.map { Int(floor(min(runwaySec, fadeCap) / $0.barSec)) } ?? 0

        let probeOut = outGrid.map { naturalExit(out, $0, audibleEnd: audibleEnd, blendIn: 8 * $0.barSec, lastPart: lastPart) }
            ?? max(0, audibleEnd - 10)
        let probeOutEnd = outGrid.map { probeOut + 8 * $0.barSec } ?? audibleEnd
        let probeIn = inGrid.map { naturalEntry(into, $0, inSpan: 8 * $0.barSec) } ?? inStart
        let probeInEnd = probeIn + (inGrid.map { 8 * $0.barSec } ?? 10.0)

        let outSung = sungShare(out.vocalWindows, from: probeOut, to: probeOutEnd)
        let inSung = haveAnalysis ? sungShare(into.vocalWindows, from: probeIn, to: probeInEnd) : nil
        let vocalCoverageKnown = outSung != nil && inSung != nil
        let vocalClash: Bool
        if let outSung, let inSung {
            vocalClash = outSung > sungShareThreshold && inSung > sungShareThreshold
        } else {
            vocalClash = false
        }
        let outConf = out.tailBeats?.confidence
        let inConf = haveAnalysis ? into.headBeats?.confidence : nil
        let outKey = camelot(out.key)
        let inKey = camelot(into.key)
        let inEnergyProfile = haveAnalysis ? EnergyProfile(into, grid: inGrid) : nil

        let facts = PairFacts(
            haveAnalysis: haveAnalysis,
            outGrid: outGrid != nil,
            beatLocked: beatLocked,
            keysClash: haveAnalysis && outKey != nil && inKey != nil
                && out.keyConfidence >= keyConfident && into.keyConfidence >= keyConfident
                && camelotScore(outKey!, inKey!) == 0,
            vocalClash: vocalClash,
            vocalCoverageKnown: vocalCoverageKnown,
            soft: haveAnalysis && ((outConf != nil && outConf! < softBeatConfidence) || (inConf != nil && inConf! < softBeatConfidence)),
            strongEntry: (inEnergyProfile?.value(at: probeIn) ?? 0) >= strongEntry,
            runwaySec: runwaySec,
            barsAvailable: barsAvailable,
            outId: input.outId,
            inId: input.inId
        )

        var decision = input.seamReason.map {
            MixDecision(style: MixStyles.style(.seam), selected: .seam, strategy: "seam", why: $0)
        } ?? MixStrategy.select(facts)
        let outBpm = outGrid?.bpm ?? 0
        let inBpm = inGrid?.bpm ?? 0

        if decision.style.id == .seam {
            let desired = decision.style.seconds ?? 0.08
            let mixOut = max(earliest, audibleEnd - desired)
            let remaining = max(0.0, audibleEnd - mixOut)
            let dur = min(desired, remaining)
            let mixIn = max(inStart, clampMixIn(inStart, into: into, blendInputSec: dur, durationSec: inDur))
            return MixPlan(
                style: decision.style, decision: decision, facts: facts,
                mixOutSec: mixOut,
                mixInSec: mixIn,
                inStartDelaySec: 0, durationSec: dur, rate: 1,
                bars: nil, beatSec: nil, bassSwapAt: nil, outBpm: outBpm, inBpm: inBpm
            )
        }

        if decision.style.onGrid, let outGrid {
            let style = decision.style
            let inFactor = max(style.beatMatched ? rate : (1.0 - style.inStartsAt), 0.01)
            let inAvailable = inDur > 0 ? max(0.0, inDur - inStart) : Double.infinity
            let inBarCap = inAvailable.isFinite ? Int(floor(inAvailable / max(outGrid.barSec * inFactor, 0.001))) : input.maxBars
            var cap = min(style.bars ?? 8, input.maxBars, barsAvailable, inBarCap)
            if style.beatMatched {
                cap = min(cap, effectiveBlendBars(cap, fromConfidence: outGrid.confidence, toConfidence: inGrid?.confidence ?? 0))
            }
            var bars = barSteps.first(where: { $0 <= cap }) ?? 0
            var blendIn = Double(bars) * outGrid.barSec

            let anchor = naturalExit(out, outGrid, audibleEnd: audibleEnd, blendIn: blendIn, lastPart: lastPart)
            let latest = audibleEnd - endGuardSec - blendIn
            let exitOffsets: [Int] = [0, -1, 1, -2, 2]
            var exits: [Double] = []
            for offset in exitOffsets where abs(offset) <= searchPhrases {
                let candidate: Double = anchor + Double(offset) * outGrid.phraseSec
                if candidate >= 0.0 && candidate >= earliest - 1e-6 && candidate <= latest + 1e-6 {
                    exits.append(candidate)
                }
            }
            if exits.isEmpty, bars > 0 {
                let x = outGrid.downbeatAtOrAfter(earliest)
                let room = audibleEnd - endGuardSec - x
                let roomCap = min(bars, Int(floor(room / outGrid.barSec)), inBarCap)
                bars = barSteps.first(where: { $0 <= roomCap }) ?? 0
                blendIn = Double(bars) * outGrid.barSec
                exits = bars > 0 ? [x] : []
            }
            if bars >= style.minBars, !exits.isEmpty {
                let durationSec = blendIn
                let inSpan = style.beatMatched ? durationSec * rate : durationSec * (1 - style.inStartsAt)
                let inAnchor: Double
                let entries: [Double]
                if style.beatMatched, let inGrid {
                    let gridFloor = max(inGrid.downbeatSec, inGrid.downbeatAtOrAfter(inStart))
                    inAnchor = max(naturalEntry(into, inGrid, inSpan: inSpan), gridFloor)
                    let entryOffsets: [Int] = [0, -1, 1]
                    var unique: [Double] = []
                    for offset in entryOffsets {
                        let candidate: Double = inAnchor + Double(offset) * inGrid.phraseSec
                        if candidate >= gridFloor - 1e-6 && !unique.contains(candidate) {
                            unique.append(candidate)
                        }
                    }
                    if inGrid.downbeatSec >= gridFloor - 1e-6 && !unique.contains(inGrid.downbeatSec) {
                        unique.append(inGrid.downbeatSec)
                    }
                    if unique.isEmpty {
                        unique.append(gridFloor)
                    }
                    entries = unique
                } else {
                    inAnchor = max(inGrid?.downbeatSec ?? inStart, inStart)
                    entries = [inAnchor]
                }

                let outEnergyProfile = EnergyProfile(out, grid: outGrid)
                let entryEnergies = entries.map { inEnergyProfile?.value(at: $0) ?? 0.5 }
                var bestX = exits[0]
                var bestY = entries[0]
                var bestScore = -Double.infinity
                for x in exits {
                    let vOut = sungShare(out.vocalWindows, from: x, to: x + blendIn)
                    let outEnergy = outEnergyProfile.value(at: x)
                    let outDrift = min(1.0, abs(x - anchor) / scoreSpanSec)
                    for (entryIndex, y) in entries.enumerated() {
                        let vIn = haveAnalysis ? sungShare(into.vocalWindows, from: y, to: y + inSpan) : nil
                        let inEnergy = entryEnergies[entryIndex]
                        let inDrift = min(1.0, abs(y - inAnchor) / scoreSpanSec)
                        let energyMatch: Double = 0.6 * (1.0 - abs(outEnergy - inEnergy))
                        let vocalPenalty: Double
                        if let vOut, let vIn {
                            vocalPenalty = 0.4 * vOut * vIn
                        } else {
                            vocalPenalty = 0.0
                        }
                        let score: Double = energyMatch - 0.25 * outDrift - 0.15 * inDrift - vocalPenalty
                        if score > bestScore + 1e-9 {
                            bestX = x
                            bestY = y
                            bestScore = score
                        }
                    }
                }

                var mixIn = bestY
                var alignedFits = true
                if style.beatMatched, let inGrid {
                    let gridFloor = max(inGrid.downbeatSec, inGrid.downbeatAtOrAfter(inStart))
                    let clamped = clampMixIn(mixIn, into: into, blendInputSec: inSpan, durationSec: inDur)
                    if clamped < mixIn {
                        let over = mixIn - clamped
                        let byPhrase = mixIn - ceil(over / inGrid.phraseSec) * inGrid.phraseSec
                        let byBar = mixIn - ceil(over / inGrid.barSec) * inGrid.barSec
                        if byPhrase >= gridFloor - 1e-6 {
                            mixIn = byPhrase
                        } else if byBar >= gridFloor - 1e-6 {
                            mixIn = byBar
                        } else {
                            alignedFits = false
                        }
                    }
                    if mixIn < gridFloor - 1e-6 || (inDur > 0 && mixIn + inSpan > inDur) {
                        alignedFits = false
                    }
                } else {
                    let clamped = max(inStart, clampMixIn(mixIn, into: into, blendInputSec: inSpan, durationSec: inDur))
                    if clamped < mixIn, let inGrid {
                        let over = mixIn - clamped
                        let byPhrase = mixIn - ceil(over / inGrid.phraseSec) * inGrid.phraseSec
                        let byBar = mixIn - ceil(over / inGrid.barSec) * inGrid.barSec
                        mixIn = byPhrase >= inStart ? byPhrase : (byBar >= inStart ? byBar : clamped)
                    } else {
                        mixIn = clamped
                    }
                    if inDur > 0, mixIn + inSpan > inDur {
                        mixIn = inStart
                    }
                }

                if alignedFits {
                    return MixPlan(
                        style: style, decision: decision, facts: facts,
                        mixOutSec: bestX, mixInSec: mixIn,
                        inStartDelaySec: style.inStartsAt * durationSec,
                        durationSec: durationSec,
                        rate: style.beatMatched ? rate : 1.0,
                        bars: bars, beatSec: outGrid.beatSec, bassSwapAt: style.bassSwapAt,
                        outBpm: outBpm, inBpm: inBpm
                    )
                }
            }
            decision = MixDecision(
                style: MixStyles.style(.crossfade), selected: decision.selected,
                strategy: decision.strategy, why: decision.why,
                substitute: "no-room \(style.id.rawValue) → crossfade"
            )
        }

        let style = decision.style.onGrid ? MixStyles.style(.crossfade) : decision.style
        if style != decision.style {
            decision = MixDecision(
                style: style, selected: decision.selected,
                strategy: decision.strategy, why: decision.why,
                substitute: "no-grid \(decision.style.id.rawValue) → crossfade"
            )
        }
        let inFactor = max(1.0 - style.inStartsAt, 0.01)
        let inCap = inDur > 0 ? max(0.0, inDur - inStart) / inFactor : Double.infinity
        let desired = max(0.5, min(style.seconds ?? 8.0, fadeCap, runwaySec))
        let durationSec = inCap > 0 ? min(desired, inCap) : 0.0
        return MixPlan(
            style: style, decision: decision, facts: facts,
            mixOutSec: max(earliest, audibleEnd - endGuardSec - durationSec),
            mixInSec: max(inStart, clampMixIn(inStart, into: into, blendInputSec: durationSec * (1.0 - style.inStartsAt), durationSec: inDur)),
            inStartDelaySec: style.inStartsAt * durationSec,
            durationSec: durationSec, rate: 1,
            bars: nil, beatSec: nil, bassSwapAt: style.bassSwapAt, outBpm: outBpm, inBpm: inBpm
        )
    }

    private static func naturalExit(_ out: TrackAnalysis, _ g: MixGrid, audibleEnd: Double, blendIn: Double, lastPart: Double) -> Double {
        let outro = min(out.outroStartTime >= lastPart ? out.outroStartTime : audibleEnd, audibleEnd)
        return max(0, min(g.phraseAtOrBefore(outro - blendIn), g.phraseAtOrBefore(audibleEnd - blendIn - g.barSec)))
    }

    private static func naturalEntry(_ into: TrackAnalysis, _ g: MixGrid, inSpan: Double) -> Double {
        let fullEnergy = g.phraseAtOrAfter(max(into.introEndTime, g.downbeatSec))
        return max(g.downbeatSec, fullEnergy - inSpan)
    }

    public static func toTransitionPlan(_ plan: MixPlan) -> TransitionPlan {
        let style = plan.style
        let end = plan.mixOutSec + plan.durationSec
        var echo = 0.0
        if style.echoes, let beat = plan.beatSec, beat > 0 {
            var delay = beat
            while delay > maxEchoSeconds { delay /= 2 }
            echo = delay
        }
        let transitionStyle: TransitionStyle
        if style.id == .seam {
            transitionStyle = .gapless
        } else if style.beatMatched {
            transitionStyle = .djBlend
        } else if style.onGrid {
            transitionStyle = .djFilter
        } else {
            transitionStyle = .equalPower
        }
        let exportedOutBPM: Double
        let exportedInBPM: Double
        if style.beatMatched, plan.outBpm > 0, plan.rate > 0 {
            exportedOutBPM = plan.outBpm
            exportedInBPM = plan.outBpm / plan.rate
        } else {
            exportedOutBPM = 0
            exportedInBPM = 0
        }
        let incomingFilterCurve = filterCurve(for: style.into)
        let outgoingFilterCurve = filterCurve(for: style.out)
        return TransitionPlan(
            markerVisible: style.id != .seam,
            reason: plan.describe,
            transitionStart: plan.mixOutSec,
            transitionEnd: end,
            fadeSeconds: plan.durationSec,
            transitionStyle: transitionStyle,
            incomingCueTime: plan.mixInSec,
            incomingPlaybackRate: plan.rate,
            transitionBeats: (plan.bars ?? 0) * MixGrid.beatsPerBar,
            bassSwap: plan.bassSwapAt != nil,
            bassSwapFraction: plan.bassSwapAt ?? TransitionPlan.defaultHandoffFraction,
            filterSweep: style.usesFilters ? 1.0 : 0.0,
            outgoingBPM: exportedOutBPM,
            incomingBPM: exportedInBPM,
            policyReasons: [plan.decision.strategy, plan.decision.why] + (plan.decision.substitute.map { [$0] } ?? []),
            beatSeconds: plan.beatSec ?? 0,
            echoSeconds: echo,
            mixStyle: style.id.rawValue,
            mixStyleName: style.name,
            inStartFraction: style.inStartsAt,
            incomingFilterCurve: incomingFilterCurve,
            outgoingFilterCurve: outgoingFilterCurve
        )
    }

    private static func laneIsEased(_ keys: [MixKey]?, between a: Double, and b: Double) -> Bool {
        guard let keys, keys.count >= 2 else { return false }
        for i in 1..<keys.count {
            let prev = keys[i - 1]
            let curr = keys[i]
            if curr.at > a && prev.at < b && curr.ease != .linear {
                return true
            }
        }
        return false
    }

    private static func filterCurve(for lanes: [MixLane: [MixKey]]) -> [TransitionFilterPoint] {
        let lpKeys = lanes[.lp]
        let hpKeys = lanes[.hp]
        var stops = Set<Double>()
        lpKeys?.forEach { stops.insert($0.at) }
        hpKeys?.forEach { stops.insert($0.at) }
        guard !stops.isEmpty else { return [] }
        let sorted = stops.sorted()
        var expanded: [Double] = [sorted[0]]
        let subdivisions = 16
        for i in 1..<sorted.count {
            let a = sorted[i - 1]
            let b = sorted[i]
            if b > a && (laneIsEased(lpKeys, between: a, and: b) || laneIsEased(hpKeys, between: a, and: b)) {
                for step in 1..<subdivisions {
                    expanded.append(a + (b - a) * Double(step) / Double(subdivisions))
                }
            }
            expanded.append(b)
        }
        return expanded.map { progress in
            TransitionFilterPoint(
                progress: progress,
                lowPassHz: MixStyles.laneValue(.lp, keys: lpKeys, at: progress),
                highPassHz: MixStyles.laneValue(.hp, keys: hpKeys, at: progress)
            )
        }
    }
}
