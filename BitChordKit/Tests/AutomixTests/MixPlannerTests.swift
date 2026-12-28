import XCTest
@testable import Automix

/// Ports Android v1.12's `MixPlannerTest.kt` (desktop player `planner.test.ts` parity).
final class MixPlannerTests: XCTestCase {
    private func analysis(
        bpm: Double = 120.0,
        duration: Double = 240.0,
        outroStart: Double = 216.0,
        contentEnd: Double = 0.0,
        audibleStart: Double? = nil,
        headBeats: BeatSide? = nil,
        tailBeats: BeatSide? = nil,
        vocals: [CurveWindow] = [],
        levels: [CurveWindow] = []
    ) -> TrackAnalysis {
        TrackAnalysis(
            status: TrackAnalysis.statusReady,
            duration: duration,
            bpm: bpm,
            beatInterval: 60 / bpm,
            beatConfidence: 0.9,
            downbeats: [0.5],
            firstBeat: 0.5,
            key: "A minor",
            keyConfidence: 0.9,
            audibleStartTime: audibleStart,
            introEndTime: 16.0,
            contentEndTime: contentEnd,
            outroStartTime: outroStart,
            energyCurve: (0..<240).map { EnergySample(time: Double($0) * duration / 240, energy: 0.5) },
            headBeats: headBeats,
            tailBeats: tailBeats,
            vocalWindows: vocals,
            levelWindows: levels
        )
    }

    private func beatSide(bpm: Double, downbeat: Double, confidence: Double = 0.9) -> BeatSide {
        let beat = 60.0 / bpm
        return BeatSide(
            beats: (0..<8).map { downbeat + Double($0) * beat },
            downbeats: [downbeat, downbeat + beat * 4],
            bpm: bpm,
            confidence: confidence
        )
    }

    private func beats(_ confidence: Double) -> BeatSide {
        BeatSide(beats: [], downbeats: [], bpm: 120, confidence: confidence)
    }

    private func sung(_ start: Double, sec: Int, level: Float) -> CurveWindow {
        CurveWindow(startTime: start, frameRate: 10, values: Array(repeating: level, count: sec * 10))
    }

    private func levelCurve(_ start: Double, _ pairs: [(Double, Int)]) -> CurveWindow {
        let vals = pairs.flatMap { level, sec in Array(repeating: Float(level), count: sec * 10) }
        return CurveWindow(startTime: start, frameRate: 10, values: vals)
    }

    private func makePlan(_ out: TrackAnalysis, _ into: TrackAnalysis, earliest: Double = 0, seamReason: String? = nil) -> MixPlan {
        MixPlanner.plan(MixPlanInput(
            out: out, into: into, outId: "a", inId: "b",
            outDurationSec: out.duration, inDurationSec: into.duration,
            earliestOutSec: earliest, maxBars: 16, seamReason: seamReason
        ))
    }

    private func facts(
        haveAnalysis: Bool = true,
        outGrid: Bool = true,
        beatLocked: Bool = true,
        keysClash: Bool = false,
        vocalClash: Bool = false,
        soft: Bool = false,
        strongEntry: Bool = false,
        runwaySec: Double = 60,
        barsAvailable: Int = 10,
        inId: String = "b"
    ) -> PairFacts {
        PairFacts(
            haveAnalysis: haveAnalysis, outGrid: outGrid, beatLocked: beatLocked,
            keysClash: keysClash, vocalClash: vocalClash, soft: soft, strongEntry: strongEntry,
            runwaySec: runwaySec, barsAvailable: barsAvailable, outId: "a", inId: inId
        )
    }

    func testStrategyRoutingAndTieBreaking() {
        XCTAssertEqual(MixStrategy.select(facts(runwaySec: 1.0)).style.id, .seam)
        XCTAssertEqual(MixStrategy.select(facts(haveAnalysis: false)).style.id, .crossfade)
        XCTAssertEqual(MixStrategy.select(facts()).strategy, "groove")
        XCTAssertEqual(MixStrategy.select(facts(keysClash: true)).strategy, "groove-clash")
        XCTAssertEqual(MixStrategy.select(facts(vocalClash: true)).style.id, .beatEchoOut)
        XCTAssertEqual(MixStrategy.select(facts(beatLocked: false)).strategy, "phrase")
        XCTAssertEqual(MixStrategy.select(facts(beatLocked: false, vocalClash: true)).style.id, .echoOut)
        XCTAssertEqual(MixStrategy.select(facts(soft: true)).style.id, .softLanding)
        XCTAssertEqual(MixStrategy.select(facts(outGrid: false, beatLocked: false)).style.id, .crossfade)
        XCTAssertEqual(MixStrategy.select(facts(strongEntry: true)).selected, .earlyHandover)

        let short = MixStrategy.select(facts(barsAvailable: 4))
        XCTAssertEqual(short.style.id, .quickSwap)
        XCTAssertTrue(short.substitute?.hasPrefix("short-runway ") == true)

        // Exact djb2("a:b") unsigned 32-bit value matching desktop & Android v1.12.
        XCTAssertEqual(MixStrategy.pairHash("a", "b"), 193_484_642)
        var picks = Set<MixStyleId>()
        for id in ["b", "c", "d", "e", "f", "g"] {
            let first = MixStrategy.select(facts(inId: id)).selected
            XCTAssertEqual(first, MixStrategy.select(facts(inId: id)).selected)
            picks.insert(first)
        }
        XCTAssertEqual(picks, [.bassSwap, .filterSweep])
    }

    func testBeatMatchPhraseAndCaps() {
        let clear = [sung(0, sec: 240, level: 0)]
        let p = makePlan(analysis(vocals: clear), analysis(bpm: 118, vocals: clear))
        XCTAssertTrue(p.style.beatMatched)
        XCTAssertEqual(p.rate, 120.0 / 118.0, accuracy: 1e-6)
        XCTAssertEqual(p.bars, 8)
        XCTAssertLessThanOrEqual(p.durationSec, 20)
        let phrases = (p.mixOutSec - 0.5) / 16
        XCTAssertEqual(phrases - phrases.rounded(), 0, accuracy: 1e-6)
        XCTAssertLessThanOrEqual(p.mixOutSec + p.durationSec, 240)

        let unknown = makePlan(analysis(), analysis(bpm: 118))
        XCTAssertFalse(unknown.facts.vocalCoverageKnown)
        XCTAssertFalse(unknown.facts.vocalClash)
        XCTAssertEqual(unknown.decision.strategy, "groove-clash")
        XCTAssertEqual(unknown.bars, 4)

        let short = makePlan(analysis(duration: 40, outroStart: 36, vocals: clear), analysis(vocals: clear))
        XCTAssertLessThanOrEqual(short.durationSec, 10)
    }

    func testRegionalBeatGridsDriveRateAndCueAlignment() {
        let clear = [sung(0, sec: 240, level: 0)]
        let out = analysis(
            bpm: 100.0,
            headBeats: beatSide(bpm: 90.0, downbeat: 0.1),
            tailBeats: beatSide(bpm: 120.0, downbeat: 180.5),
            vocals: clear
        )
        let into = analysis(
            bpm: 140.0,
            headBeats: beatSide(bpm: 118.0, downbeat: 1.25),
            tailBeats: beatSide(bpm: 80.0, downbeat: 190.4),
            vocals: clear
        )
        let p = makePlan(out, into)
        XCTAssertTrue(p.style.beatMatched)
        XCTAssertEqual(p.outBpm, 120.0, accuracy: 1e-6)
        XCTAssertEqual(p.inBpm, 118.0, accuracy: 1e-6)
        XCTAssertEqual(p.rate, 120.0 / 118.0, accuracy: 1e-6)
        XCTAssertEqual(p.mixOutSec, 196.5, accuracy: 1e-6)
        XCTAssertEqual(p.mixInSec, 1.25, accuracy: 1e-6)
    }

    func testTailOnlyDownbeatsDoNotPushIncomingCueIntoClosingPortion() throws {
        let clear = [sung(0, sec: 240, level: 0)]
        let out = analysis(bpm: 120.0, vocals: clear)
        var tailOnly = analysis(bpm: 120.0, vocals: clear)
        tailOnly.headBeats = nil
        tailOnly.firstBeat = 0
        tailOnly.downbeats = [182.5, 184.5]

        let inGrid = try XCTUnwrap(MixPlanner.gridFor(tailOnly, outgoing: false))
        XCTAssertEqual(inGrid.downbeatSec, 0.5, accuracy: 1e-6)

        let p = makePlan(out, tailOnly)
        XCTAssertLessThan(p.mixInSec, 30.0)
        XCTAssertEqual(p.mixInSec, 0.5, accuracy: 1e-6)
    }

    func testPhraseSoftLandingSeamVocalsAndEarliest() {
        let phrased = makePlan(analysis(), analysis(bpm: 90))
        XCTAssertEqual(phrased.decision.strategy, "phrase")
        XCTAssertEqual(phrased.rate, 1)

        let soft = makePlan(analysis(contentEnd: 231, tailBeats: beats(0.4)), analysis(audibleStart: 1.2))
        XCTAssertEqual(soft.style.id, .softLanding)
        XCTAssertEqual(soft.mixOutSec + soft.durationSec, 230.7, accuracy: 1e-6)
        XCTAssertEqual(soft.mixInSec, 1.2, accuracy: 1e-6)

        let seam = makePlan(analysis(contentEnd: 238), analysis(), seamReason: "same album")
        XCTAssertEqual(seam.style.id, .seam)
        XCTAssertLessThan(seam.durationSec, 0.2)
        XCTAssertEqual(seam.mixOutSec, 237.92, accuracy: 1e-6)

        let clash = makePlan(
            analysis(vocals: [sung(170, sec: 70, level: 0.6)]),
            analysis(vocals: [sung(0, sec: 45, level: 0.6)])
        )
        XCTAssertTrue(clash.facts.vocalClash)
        XCTAssertEqual(clash.decision.strategy, "groove-clash")

        let echo = makePlan(
            analysis(vocals: [sung(170, sec: 70, level: 0.6)]),
            analysis(bpm: 90, vocals: [sung(0, sec: 45, level: 0.6)])
        )
        XCTAssertEqual(echo.style.id, .echoOut)
        let tp = MixPlanner.toTransitionPlan(echo)
        XCTAssertEqual(tp.inStartFraction, 0.4, accuracy: 1e-6)
        XCTAssertGreaterThan(tp.echoSeconds, 0)
        XCTAssertLessThanOrEqual(tp.echoSeconds, MixPlanner.maxEchoSeconds)
        XCTAssertEqual(tp.transitionStyle, .djFilter)

        let late = makePlan(analysis(), analysis(), earliest: 230)
        XCTAssertGreaterThanOrEqual(late.mixOutSec, 230)
        XCTAssertLessThanOrEqual(late.mixOutSec + late.durationSec, 240)

        let fallback = makePlan(analysis(), TrackAnalysis())
        XCTAssertEqual(fallback.style.id, .crossfade)
        XCTAssertEqual(fallback.mixOutSec + fallback.durationSec, 239.7, accuracy: 1e-6)
    }

    func testCamelotLevelsLanesAndLastQuarterInvariant() {
        XCTAssertEqual(MixPlanner.camelot("A minor"), .init(number: 8, isMinor: true))
        XCTAssertEqual(MixPlanner.camelot("C major"), .init(number: 8, isMinor: false))
        XCTAssertEqual(MixPlanner.camelot("F minor"), .init(number: 4, isMinor: true))
        XCTAssertEqual(MixPlanner.camelot("F♯ major"), .init(number: 2, isMinor: false))
        XCTAssertEqual(MixPlanner.camelotScore(.init(number: 8, isMinor: true), .init(number: 4, isMinor: true)), 0)

        let softIntro = analysis(audibleStart: 8, levels: [levelCurve(0, [(0, 2), (0.45, 6), (0.95, 22)])])
        XCTAssertEqual(makePlan(analysis(contentEnd: 238), softIntro, seamReason: "same album").mixInSec, 2.0, accuracy: 1e-6)

        let fading = analysis(contentEnd: 225, levels: [levelCurve(0, [(0.95, 30)]), levelCurve(210, [(0.95, 15), (0.4, 15)])])
        XCTAssertGreaterThan(makePlan(fading, analysis(), seamReason: "same album").mixOutSec, 239)

        let hp = MixStyles.style(.filterHandover).out[.hp]
        XCTAssertEqual(MixStyles.laneValue(.hp, keys: hp, at: 0), 20)
        XCTAssertEqual(MixStyles.laneValue(.hp, keys: hp, at: 1), 1800, accuracy: 1e-6)
        XCTAssertEqual(MixStyles.laneValue(.hp, keys: hp, at: 0.5), sqrt(20.0 * 1800), accuracy: 1e-6)

        let style = MixStyles.style(.bassSwap)
        let o = MixStyles.value(style, outgoing: true, lane: .gain, at: 0.5)
        let i = MixStyles.value(style, outgoing: false, lane: .gain, at: 0.5)
        XCTAssertEqual(o * o + i * i, 1, accuracy: 1e-6)

        for duration in [40.0, 90.0, 180.0, 240.0, 420.0] {
            for share in [0.0, 0.3, 0.5, 0.7, 0.9] {
                for tail in [nil, beats(0.3), beats(0.9)] {
                    let p = makePlan(analysis(duration: duration, outroStart: share * duration, tailBeats: tail), analysis())
                    XCTAssertGreaterThanOrEqual(p.mixOutSec, 0.75 * duration - 1e-6)
                }
            }
        }
    }
}
