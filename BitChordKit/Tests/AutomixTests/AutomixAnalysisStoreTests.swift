import XCTest
@testable import Automix

/// Analyses persisted as one JSON file per track in an injectable directory.
final class AutomixAnalysisStoreTests: XCTestCase {

    private func makeStore(maxEntries: Int = 2_000) throws -> AutomixAnalysisStore {
        AutomixAnalysisStore(directory: try SyntheticAudio.temporaryDirectory(for: self), maxEntries: maxEntries)
    }

    func testARoundTripKeepsWhatThePlannerReadsAtMillisecondPrecision() throws {
        let store = try makeStore()
        var analysis = AnalysisFixtures.track(id: "abc", vocal: { $0.truncatingRemainder(dividingBy: 7) / 7 })
        analysis.downbeats = [0.123456, 2.0004]
        analysis.energyCurve = [EnergySample(time: 1.00049, energy: 0.3333333)]
        analysis.vocalActivityMask = [0.87654321]
        analysis.lowEnergyCurve = [EnergySample(time: 2, energy: 0.5)]
        analysis.pickupTime = nil
        analysis.headBeats = BeatSide(beats: [0.5004, 1.0006], downbeats: [0.5004], bpm: 120, confidence: 0.9)
        analysis.tailBeats = BeatSide(beats: [190.1234, 190.6236], downbeats: [190.1234], bpm: 120, confidence: 0.85)
        store.save("abc", analysis)

        let loaded = try XCTUnwrap(AutomixAnalysisStore(directory: store.directory).load("abc"))
        XCTAssertEqual(loaded.status, TrackAnalysis.statusReady)
        XCTAssertEqual(loaded.trackId, "abc")
        XCTAssertEqual(loaded.bpm, analysis.bpm)
        XCTAssertEqual(loaded.beatConfidence, analysis.beatConfidence)
        XCTAssertEqual(loaded.key, "A minor")
        XCTAssertEqual(loaded.downbeats, [0.123, 2.0])
        XCTAssertEqual(loaded.energyCurve, [EnergySample(time: 1.0, energy: 0.333)])
        XCTAssertEqual(loaded.vocalActivityMask, [0.87654321])
        XCTAssertEqual(loaded.lowEnergyCurve, [EnergySample(time: 2, energy: 0.5)])
        XCTAssertEqual(loaded.headBeats, BeatSide(beats: [0.5, 1.001], downbeats: [0.5], bpm: 120, confidence: 0.9))
        XCTAssertEqual(loaded.tailBeats, BeatSide(beats: [190.123, 190.624], downbeats: [190.123], bpm: 120, confidence: 0.85))
        XCTAssertEqual(loaded.mixInCandidates.map(\.type), analysis.mixInCandidates.map(\.type))
        XCTAssertEqual(loaded.audibleStartTime, analysis.audibleStartTime)
        XCTAssertNil(loaded.pickupTime)
        XCTAssertEqual(loaded.contentEndTime, analysis.contentEndTime)
    }

    func testARoundTripPreservesMeasuredVocalActivityNearNeutralSentinel() throws {
        let store = try makeStore()
        let curve = [
            EnergySample(time: 0, energy: 0.5),
            EnergySample(time: 1, energy: 0.5),
            EnergySample(time: 2, energy: 0.5),
        ]
        let mask = [0.4996, 0.5004, 0.6004]
        var fresh = AnalysisFixtures.track(id: "vocal-precision")
        fresh.energyCurve = curve
        fresh.vocalActivityMask = mask
        fresh.vocalWindows = TrackAnalysis.derivedVocalWindows(energyCurve: curve, vocalActivityMask: mask)
        store.save("vocal-precision", fresh)

        let loaded = try XCTUnwrap(AutomixAnalysisStore(directory: store.directory).load("vocal-precision"))
        XCTAssertEqual(loaded.vocalActivityMask, mask)
        XCTAssertEqual(loaded.vocalWindows, fresh.vocalWindows)
        XCTAssertFalse(loaded.vocalWindows.isEmpty)
        XCTAssertFalse(loaded.vocalWindows.flatMap(\.values).contains(TrackAnalysis.unknownVocalValue))
    }

    func testARoundTripPreservesLevelWindowsAndSoundBoundariesBeyondContentEnd() throws {
        let store = try makeStore()
        var fresh = AnalysisFixtures.track(id: "level-bounds")
        fresh.duration = 240
        fresh.contentEndTime = 220
        fresh.levelWindows = [
            CurveWindow(startTime: 0, frameRate: 10, values: [0, 0, 0, 0.8, 0.9]),
            CurveWindow(startTime: 239.0, frameRate: 10, values: [0.9, 0.8, 0.7, 0.6, 0.5, 0.4, 0, 0, 0, 0]),
        ]
        let expectedStart = try XCTUnwrap(MixPlanner.soundStart(fresh))
        let expectedEnd = try XCTUnwrap(MixPlanner.soundEnd(fresh, durationSec: fresh.duration))
        XCTAssertEqual(expectedStart, 0.3, accuracy: 1e-6)
        XCTAssertEqual(expectedEnd, 239.6, accuracy: 1e-6)
        XCTAssertGreaterThan(expectedEnd, fresh.contentEndTime)

        store.save("level-bounds", fresh)
        let loaded = try XCTUnwrap(AutomixAnalysisStore(directory: store.directory).load("level-bounds"))
        XCTAssertEqual(loaded.levelWindows, fresh.levelWindows)
        XCTAssertEqual(MixPlanner.soundStart(loaded), expectedStart)
        XCTAssertEqual(MixPlanner.soundEnd(loaded, durationSec: loaded.duration), expectedEnd)
    }

    func testAResultWithoutATempoIsNotStored() throws {
        let store = try makeStore()
        store.save("x", TrackAnalysis(status: TrackAnalysis.statusReady, trackId: "x", duration: 200))
        store.save("  ", AnalysisFixtures.track())
        XCTAssertNil(store.load("x"))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: store.directory.path).isEmpty)
    }

    func testAnUnreadableFileIsDiscardedRatherThanHalfLoaded() throws {
        let store = try makeStore()
        let file = store.fileURL(for: "broken")
        try Data("{\"bpm\": 12".utf8).write(to: file)
        XCTAssertNil(store.load("broken"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testAnEntryFromAnotherSchemaIsDroppedNotMigrated() throws {
        let store = try makeStore()
        let file = store.fileURL(for: "old")
        try Data(#"{"version": 1, "bpm": 120, "beatConfidence": 0.9}"#.utf8).write(to: file)
        XCTAssertNil(store.load("old"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testMissingKeysReadAsDefaultsAndUnknownKeysAreIgnored() throws {
        let store = try makeStore()
        try Data(#"{"version": 2, "bpm": 128.5, "someFutureField": [1, 2]}"#.utf8).write(to: store.fileURL(for: "sparse"))
        let loaded = try XCTUnwrap(store.load("sparse"))
        XCTAssertEqual(loaded.bpm, 128.5)
        XCTAssertEqual(loaded.beatConfidence, 0)
        XCTAssertTrue(loaded.energyCurve.isEmpty)
        XCTAssertTrue(loaded.isUsable)
    }

    func testFileNamesAreJavaStringHashesSoTheyAreStableAcrossLaunches() {
        // Values Java's String.hashCode gives, as Android names the same entries.
        XCTAssertEqual(AutomixAnalysisStore.fileName(for: "hello"), "99162322_5.json")
        XCTAssertEqual(AutomixAnalysisStore.fileName(for: "polygenelubricants"), "2147483648_18.json", "Integer.MIN_VALUE as unsigned")
        XCTAssertEqual(AutomixAnalysisStore.fileName(for: "dQw4w9WgXcQ/a b"), "2785303070_15.json")
        XCTAssertFalse(AutomixAnalysisStore.fileName(for: "a/b").contains("/"))
    }

    func testTheDirectoryIsPrunedOldestFirst() throws {
        let store = try makeStore(maxEntries: 3)
        for index in 0..<5 {
            store.save("track-\(index)", AnalysisFixtures.track(id: "track-\(index)"))
            // Distinct modification times regardless of filesystem timestamp resolution.
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: 1_000_000 + Double(index) * 10)],
                ofItemAtPath: store.fileURL(for: "track-\(index)").path
            )
        }
        let reopened = AutomixAnalysisStore(directory: store.directory)
        XCTAssertNil(reopened.load("track-0"))
        XCTAssertNil(reopened.load("track-1"))
        XCTAssertNotNil(reopened.load("track-2"))
        XCTAssertNotNil(reopened.load("track-4"))
    }

    func testAKnownAbsenceIsRememberedUntilAWrite() throws {
        let store = try makeStore()
        XCTAssertNil(store.load("later"))
        // Written behind the store's back: the cached absence still answers nil…
        let other = AutomixAnalysisStore(directory: store.directory)
        other.save("later", AnalysisFixtures.track(id: "later"))
        XCTAssertNil(store.load("later"))
        // …until this store writes it itself.
        store.save("later", AnalysisFixtures.track(id: "later"))
        XCTAssertNotNil(store.load("later"))
    }
}
