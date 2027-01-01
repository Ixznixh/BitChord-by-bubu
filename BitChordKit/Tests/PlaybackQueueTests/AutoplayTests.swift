import XCTest
import BitChordCore
@testable import PlaybackQueue

/// AutoPlay and radio loading (Autoplay.kt's loadAutoplayTracks) on its own.
final class AutoplayLoaderTests: XCTestCase {

    func testABatchIsDedupedCappedAndTaggedWithTheSeedsStation() async throws {
        let radio = FakeRadioSource()
        var video = Song(videoId: "v-dup", title: "Kesariya (Official Video)", artist: "Arijit Singh")
        video.isVideo = true
        radio.setStation("seed", [
            Song(videoId: "seed", title: "Kesariya", artist: "Arijit Singh"),
            Song(videoId: "dup", title: "Kesariya | Lyric Video", artist: "Arijit Singh, Pritam"),
            video,
        ] + station("r", count: 15))
        var seed = Song(videoId: "seed", title: "Kesariya", artist: "Arijit Singh")
        seed.radioName = "Kesariya"
        seed.playbackSource = "Kesariya"
        seed.playbackSourceType = .sharedLink
        seed.playbackSourceId = "seed"

        let tracks = try await AutoplayLoader(source: radio).loadTracks(existing: [seed], seedSong: seed)
        XCTAssertEqual(tracks.map(\.videoId), (1...10).map { "r\($0)" })
        XCTAssertTrue(tracks.allSatisfy {
            $0.queueTier == .autoplay && $0.radioName == "Kesariya" && $0.playbackSource == "Kesariya"
                && $0.playbackSourceType == .sharedLink && $0.playbackSourceId == "seed" && $0.queueEntryId != nil
        })
        XCTAssertEqual(radio.requests, ["seed"])
    }

    func testATrackWithoutAYouTubeSeedHasNoStation() async throws {
        let radio = FakeRadioSource()
        radio.setSeed(for: "source:abc", nil)
        let tracks = try await AutoplayLoader(source: radio).loadTracks(existing: [], seedSong: testSong("source:abc"))
        XCTAssertEqual(tracks, [])
        XCTAssertTrue(radio.requests.isEmpty)
    }

    func testASourceBackedTrackIsSeededByItsYouTubeMatch() async throws {
        let radio = FakeRadioSource()
        radio.setSeed(for: "source:abc", "yt-match")
        radio.setStation("yt-match", station("m", count: 2))
        let tracks = try await AutoplayLoader(source: radio).loadTracks(existing: [], seedSong: testSong("source:abc"))
        XCTAssertEqual(tracks.map(\.videoId), ["m1", "m2"])
    }

    /// The protocol's default seed: a catalogue row seeds its own station, a file on this device has
    /// none (no radio request is made for it at all).
    func testTheDefaultSeedIsTheVideoIdAndNothingForADeviceFile() async throws {
        final class CountingRadio: AutoplayRadioSource, @unchecked Sendable {
            private let lock = NSLock()
            private var seeds: [String] = []
            var requested: [String] { lock.withLock { seeds } }
            func radio(seedVideoId: String) async throws -> [Song] {
                lock.withLock { seeds.append(seedVideoId) }
                return station("r", count: 2)
            }
        }
        let radio = CountingRadio()
        let seed = await radio.youtubeSeed(for: testSong("dQw4w9WgXcQ"))
        XCTAssertEqual(seed, "dQw4w9WgXcQ")
        for local in ["file:///var/mobile/a.m4a", "ipod-library://item/item.m4a?id=42", "content://media/external/audio/7"] {
            let seed = await radio.youtubeSeed(for: testSong(local))
            XCTAssertNil(seed, local)
            let tracks = try await AutoplayLoader(source: radio).loadTracks(existing: [], seedSong: testSong(local))
            XCTAssertEqual(tracks, [])
        }
        XCTAssertTrue(radio.requested.isEmpty)
    }

    func testAFailedRadioThrows() async {
        let radio = FakeRadioSource()
        radio.setFailure("seed")
        do {
            _ = try await AutoplayLoader(source: radio).loadTracks(existing: [], seedSong: testSong("seed"))
            XCTFail("expected a failure")
        } catch {}
    }
}

/// AutoPlay as the service ran it: topping the queue up to ten suggestions on every track change,
/// switching off, repeat-all, and the empty-queue fallbacks (PORTING "Autoplay and radio").
@MainActor
final class AutoplayQueueTests: XCTestCase {

    private func makeController(autoplay: Bool = true, radio: FakeRadioSource) -> (PlaybackQueueController, AppSettings) {
        let settings = makeSettings(autoplay: autoplay)
        let controller = PlaybackQueueController(settings: settings, radioSource: radio)
        controller.autoplayEmptyRefreshDelay = .milliseconds(10)
        return (controller, settings)
    }

    func testTheLastSongOfAPlaylistIsFollowedByRelatedSongs() async {
        let radio = FakeRadioSource()
        radio.setStation("t3", station("r", count: 12))
        let (controller, _) = makeController(radio: radio)
        let recorder = ItemChangeRecorder()
        recorder.attach(to: controller)
        controller.playFrom([testSong("t1"), testSong("t2"), testSong("t3")], index: 2, source: QueueSource(title: "Playlist", type: .browse))
        await controller.waitForAutoplay()

        XCTAssertEqual(controller.state.upcomingIds, (1...10).map { "r\($0)" }, "ten suggestions queued ahead")
        XCTAssertEqual(controller.state.sections.autoplay.count, 10)
        XCTAssertEqual(controller.state.autoplaySectionStart, 3)

        // The playlist's last song ends and a related one starts on its own.
        XCTAssertEqual(controller.trackDidFinish(), .advanced(index: 3))
        XCTAssertEqual(recorder.last?.song?.videoId, "r1")
        XCTAssertEqual(recorder.last?.reason, .autoAdvance)
    }

    func testEachTransitionTopsTheQueueBackUpToTen() async {
        let radio = FakeRadioSource()
        radio.setStation("now", station("r", count: 10))
        radio.setStation("r1", station("s", count: 10))
        let (controller, _) = makeController(radio: radio)
        controller.setItems([testSong("now")], startIndex: 0)
        await controller.waitForAutoplay()
        XCTAssertEqual(controller.state.upcoming.count, 10)

        controller.trackDidFinish()
        await controller.waitForAutoplay()
        XCTAssertEqual(controller.state.upcoming.filter(\.fromAutoplay).count, 10)
        XCTAssertEqual(controller.state.upcomingIds.last, "s1", "one new suggestion appended after those waiting")
        XCTAssertEqual(radio.requests, ["now", "r1"])
    }

    func testNothingIsLoadedWhileTenAreAlreadyQueued() async {
        let radio = FakeRadioSource()
        let (controller, _) = makeController(radio: radio)
        controller.setItems([testSong("now")] + (1...10).map { testSong("a\($0)", tier: .autoplay) }, startIndex: 0)
        await controller.waitForAutoplay()
        XCTAssertTrue(radio.requests.isEmpty)
    }

    func testSuggestionsSkipWhatIsAlreadyQueued() async {
        let radio = FakeRadioSource()
        radio.setStation("now", [testSong("queued-1"), testSong("fresh-1"), testSong("now"), testSong("fresh-2")])
        let (controller, _) = makeController(radio: radio)
        controller.setItems([testSong("now"), testSong("queued-1", tier: .userQueue)], startIndex: 0)
        await controller.waitForAutoplay()
        XCTAssertEqual(controller.state.ids, ["now", "queued-1", "fresh-1", "fresh-2"])
    }

    func testDontRepeatSuggestionsRemembersTheSessionsSuggestions() async {
        let radio = FakeRadioSource()
        radio.setStation("now", [testSong("s1"), testSong("s2")])
        radio.setStation("other", [testSong("s1"), testSong("s2"), testSong("s3")])
        let (controller, settings) = makeController(radio: radio)
        settings.dontRepeatSuggestions = true
        controller.setItems([testSong("now")], startIndex: 0)
        await controller.waitForAutoplay()
        XCTAssertEqual(controller.state.upcomingIds, ["s1", "s2"])

        // A new queue: s1 and s2 were already offered this session.
        controller.setItems([testSong("other")], startIndex: 0)
        await controller.waitForAutoplay()
        XCTAssertEqual(controller.state.upcomingIds, ["s3"])
    }

    func testSwitchingAutoplayOffTakesBackItsUnplayedTracks() async {
        let radio = FakeRadioSource()
        radio.setStation("now", station("r", count: 3))
        let (controller, settings) = makeController(radio: radio)
        controller.setItems([testSong("now"), testSong("mine", tier: .userQueue)], startIndex: 0)
        await controller.waitForAutoplay()
        XCTAssertEqual(controller.state.ids, ["now", "mine", "r1", "r2", "r3"])

        controller.toggleAutoplay()
        XCTAssertFalse(settings.autoplay)
        XCTAssertFalse(controller.isAutoplayEnabled)
        XCTAssertEqual(controller.state.ids, ["now", "mine"])

        controller.toggleAutoplay()
        await controller.waitForAutoplay()
        XCTAssertTrue(settings.autoplay)
        XCTAssertEqual(controller.state.ids, ["now", "mine", "r1", "r2", "r3"])
    }

    func testRepeatAllSetsAutoplayAsideAndPutsTheSameTracksBack() async {
        let radio = FakeRadioSource()
        radio.setStation("now", station("r", count: 3))
        let (controller, _) = makeController(radio: radio)
        controller.setItems([testSong("now")], startIndex: 0)
        await controller.waitForAutoplay()
        let mix = controller.state.songs

        controller.setRepeatMode(.all)
        XCTAssertEqual(controller.state.ids, ["now"], "repeat-all loops the queue as it stands")
        // Cycling on through repeat-one must not overwrite the stash with the empty tail, and
        // leaving repeat-all puts back the very same entries rather than a fresh mix.
        controller.setRepeatMode(.one)
        await controller.waitForAutoplay()
        XCTAssertEqual(Array(controller.state.songs.prefix(mix.count)), mix)
    }

    func testAStashIsRefusedOnceTheLoopHasMovedOn() async {
        let radio = FakeRadioSource()
        radio.setStation("a", station("r", count: 2))
        radio.setStation("b", station("s", count: 2))
        let (controller, _) = makeController(radio: radio)
        controller.setItems([testSong("a"), testSong("b")], startIndex: 0)
        await controller.waitForAutoplay()
        controller.setRepeatMode(.all)
        XCTAssertEqual(controller.state.ids, ["a", "b"])
        controller.trackDidFinish()
        controller.setRepeatMode(.off)
        await controller.waitForAutoplay()
        XCTAssertEqual(controller.state.upcomingIds, ["s1", "s2"], "loaded for the track now playing instead")
    }

    func testATrackQueuedByHandDuringTheLoopIsNotQueuedTwice() async {
        let radio = FakeRadioSource()
        radio.setStation("now", station("r", count: 3))
        let (controller, _) = makeController(radio: radio)
        controller.setItems([testSong("now")], startIndex: 0)
        await controller.waitForAutoplay()
        controller.setRepeatMode(.all)
        controller.addToQueue(Song(videoId: "r2", title: "r song 2", artist: "r artist 2"))
        controller.setRepeatMode(.off)
        await controller.waitForAutoplay()
        XCTAssertEqual(controller.state.ids, ["now", "r2", "r1", "r3"])
    }

    func testAnEmptyStationIsRetriedOnceWhileTheQueueEndsThere() async {
        let radio = FakeRadioSource()
        let (controller, _) = makeController(radio: radio)
        controller.setItems([testSong("now")], startIndex: 0)
        await controller.waitForAutoplay()
        XCTAssertEqual(radio.requests, ["now", "now"], "one bounded retry, not polling")
        XCTAssertEqual(controller.state.ids, ["now"])
    }

    func testAFailedLoadAtTheEndOfTheQueueIsRetriedOnce() async {
        let radio = FakeRadioSource()
        radio.setStation("now", station("r", count: 2))
        radio.setFailure("now", times: 1)
        let (controller, _) = makeController(radio: radio)
        controller.setItems([testSong("now")], startIndex: 0)
        await controller.waitForAutoplay()
        XCTAssertEqual(radio.requests, ["now", "now"])
        XCTAssertEqual(controller.state.ids, ["now", "r1", "r2"])
    }

    func testAFailedLoadMidQueueIsNotRetried() async {
        let radio = FakeRadioSource()
        radio.setFailure("a")
        let (controller, _) = makeController(radio: radio)
        controller.setItems([testSong("a"), testSong("b")], startIndex: 0)
        await controller.waitForAutoplay()
        XCTAssertEqual(radio.requests, ["a"])
        XCTAssertEqual(controller.state.ids, ["a", "b"])
    }

    func testTheQueueRunningDryReArmsAutoplayAndPlaysOnWhenTracksArrive() async {
        let radio = FakeRadioSource()
        let (controller, _) = makeController(radio: radio)
        let recorder = ItemChangeRecorder()
        recorder.attach(to: controller)
        controller.setItems([testSong("a"), testSong("b")], startIndex: 0)
        await controller.waitForAutoplay()
        controller.trackDidFinish()
        await controller.waitForAutoplay()
        XCTAssertEqual(controller.state.currentSong?.videoId, "b")

        // The station for b was empty; by the time b ends it has songs.
        radio.setStation("b", station("late", count: 2))
        XCTAssertEqual(controller.trackDidFinish(), .ended)
        await controller.waitForAutoplay()
        XCTAssertEqual(controller.state.currentSong?.videoId, "late1", "the queue moved on by itself")
        XCTAssertEqual(recorder.changes.last(where: { $0.song?.videoId == "late1" })?.playback, .play)
    }

    /// "Previous" on a queue that ran out restarts its last track; the retry AutoPlay made when the
    /// queue ended must then queue up behind that track, not cut it off.
    func testAutoplayArrivingAfterTheLastTrackWasRestartedQueuesBehindIt() async {
        let radio = FakeRadioSource()
        let (controller, _) = makeController(radio: radio)
        let recorder = ItemChangeRecorder()
        recorder.attach(to: controller)
        controller.setItems([testSong("a"), testSong("b")], startIndex: 1)
        await controller.waitForAutoplay()
        controller.recordPlayhead(positionMs: 200_000, isPlaying: true)

        radio.gate = RadioGate()
        XCTAssertEqual(controller.trackDidFinish(), .ended)
        await waitUntil { radio.requests.count == 3 }
        controller.skipToPrevious(positionMs: 200_000)
        XCTAssertEqual(recorder.last?.reason, .restartCurrent)

        radio.setStation("b", station("late", count: 2))
        radio.gate?.release()
        await controller.waitForAutoplay()
        XCTAssertEqual(controller.state.currentSong?.videoId, "b", "still playing the restarted track")
        XCTAssertEqual(controller.state.upcomingIds, ["late1", "late2"])
        XCTAssertEqual(recorder.last?.reason, .restartCurrent, "nothing moved the queue on")
    }

    func testAnEditThatEmptiesTheTailReArmsAutoplay() async {
        let radio = FakeRadioSource()
        radio.setStation("now", station("r", count: 1))
        let (controller, _) = makeController(radio: radio)
        controller.setItems([testSong("now")], startIndex: 0)
        await controller.waitForAutoplay()
        XCTAssertEqual(controller.state.ids, ["now", "r1"])
        radio.setStation("now", station("q", count: 1))
        controller.removeFromQueue(at: 1)
        await controller.waitForAutoplay()
        XCTAssertEqual(controller.state.ids, ["now", "q1"])
    }

    func testAutoplayStaysQuietWhenOffOrUnderRepeatAll() async {
        let radio = FakeRadioSource()
        radio.setStation("now", station("r", count: 3))
        let (off, _) = makeController(autoplay: false, radio: radio)
        off.setItems([testSong("now")], startIndex: 0)
        await off.waitForAutoplay()
        XCTAssertEqual(off.state.ids, ["now"])

        let settings = makeSettings(autoplay: true)
        settings.repeatMode = .all
        let looping = PlaybackQueueController(settings: settings, radioSource: radio)
        looping.setItems([testSong("now")], startIndex: 0)
        await looping.waitForAutoplay()
        XCTAssertEqual(looping.state.ids, ["now"])
        XCTAssertTrue(radio.requests.isEmpty)
    }

    func testASkipCancelsTheLoadForTheTrackLeftBehind() async {
        let radio = FakeRadioSource()
        radio.setStation("a", station("ra", count: 2))
        radio.setStation("b", station("rb", count: 2))
        let (controller, _) = makeController(radio: radio)
        controller.setItems([testSong("a"), testSong("b")], startIndex: 0)
        controller.skipToNext()
        await controller.waitForAutoplay()
        XCTAssertFalse(controller.state.ids.contains("ra1"), "a's suggestions landed after the listener moved on")
        XCTAssertEqual(controller.state.upcomingIds, ["rb1", "rb2"])
    }

    func testManualAddDuringSuspendedRequestIsRecheckedAtDelivery() async {
        let radio = FakeRadioSource()
        let altVideo = Song(videoId: "alt-vid", title: "Blinding Lights (Official Video)", artist: "The Weeknd")
        radio.setStation("now", [testSong("dup"), altVideo, testSong("fresh")])
        let (controller, _) = makeController(radio: radio)

        radio.gate = RadioGate()
        controller.setItems([testSong("now")], startIndex: 0)
        await waitUntil { radio.requests == ["now"] }

        controller.addToQueue(testSong("dup"))
        controller.addToQueue(Song(videoId: "alt-audio", title: "Blinding Lights", artist: "The Weeknd"))
        radio.gate?.release()
        await controller.waitForAutoplay()

        XCTAssertEqual(controller.state.ids, ["now", "dup", "alt-audio", "fresh"])
        XCTAssertEqual(radio.requests, ["now"])
    }

    func testDeliveryUsesTheRestOfTheSamePageWhenAManualAddTakesASlot() async {
        let radio = FakeRadioSource()
        let page = station("r", count: 11)
        radio.setStation("now", page)
        radio.gate = RadioGate()
        let (controller, _) = makeController(radio: radio)
        controller.setItems([testSong("now")], startIndex: 0)
        await waitUntil { radio.requests == ["now"] }
        controller.addToQueue(page[0])
        radio.gate?.release()
        await controller.waitForAutoplay()
        XCTAssertEqual(controller.state.upcoming.filter(\.fromAutoplay).count, AutoplayLoader.maxQueuedAutoplay)
        XCTAssertEqual(Set(controller.state.upcomingIds), Set(page.map(\.videoId)))
        XCTAssertEqual(radio.requests, ["now"])
    }

    func testConsumedRecentManualEntryAndAltCutAreNotResuggestedAndManualDuplicatesStay() async {
        let radio = FakeRadioSource()
        let manual = Song(videoId: "m1", title: "Kesariya", artist: "Arijit Singh", queueTier: .userQueue)
        let manualAlt = Song(videoId: "m1-vid", title: "Kesariya (Official Video)", artist: "Arijit Singh, Pritam")
        radio.setStation("c1", [manual, manualAlt, testSong("fresh")])
        let (controller, _) = makeController(radio: radio)
        controller.setItems([manual, testSong("c1")], startIndex: 0)
        await controller.waitForAutoplay()

        controller.skipToNext()
        await controller.waitForAutoplay()
        XCTAssertEqual(controller.state.ids, ["c1", "fresh"], "consumed manual entry and its alternative cut stay out")

        // Intentional manual duplicates are unaffected.
        let copy = testSong("dup")
        controller.addToQueue(copy)
        controller.addToQueue(copy)
        XCTAssertEqual(controller.state.ids, ["c1", "dup", "dup", "fresh"])
    }

    func testDuplicateOnlyPageReseedsOnceFromEligibleRelatedSongAndNeverLoops() async {
        let radio = FakeRadioSource()
        var seed = testSong("now")
        seed.radioName = "Now Radio"
        seed.playbackSource = "My Mix"
        seed.playbackSourceType = .browse
        seed.playbackSourceId = "mix-1"

        radio.setStation("now", [testSong("already"), testSong("now")])
        radio.setStation("already", [testSong("now"), testSong("already"), testSong("fresh1")])
        let (controller, _) = makeController(radio: radio)
        controller.setItems([seed, testSong("already")], startIndex: 0)
        await controller.waitForAutoplay()

        XCTAssertEqual(radio.requests, ["now", "already"])
        XCTAssertEqual(controller.state.upcomingIds, ["already", "fresh1"])
        let delivered = controller.state.upcoming.last
        XCTAssertEqual(delivered?.radioName, "Now Radio")
        XCTAssertEqual(delivered?.playbackSource, "My Mix")
        XCTAssertEqual(delivered?.playbackSourceType, .browse)
        XCTAssertEqual(delivered?.playbackSourceId, "mix-1")
        XCTAssertEqual(delivered?.queueTier, .autoplay)

        // When the re-seed is also duplicate-only, AutoPlay stops instead of looping endlessly.
        let loopingRadio = FakeRadioSource()
        loopingRadio.setStation("now", [testSong("already")])
        loopingRadio.setStation("already", [testSong("now"), testSong("already")])
        let (looping, _) = makeController(radio: loopingRadio)
        looping.setItems([testSong("now"), testSong("already")], startIndex: 0)
        await looping.waitForAutoplay()

        XCTAssertEqual(loopingRadio.requests, ["now", "already"])
        XCTAssertEqual(looping.state.ids, ["now", "already"])
    }

    func testDuplicateOnlyPageAfterSuspendedManualAddReseedsOnce() async {
        let radio = FakeRadioSource()
        let second = Song(videoId: "m2", title: "Tum Hi Ho", artist: "Arijit Singh")
        let secondManual = Song(videoId: "m2-audio", title: "Tum Hi Ho (Official Audio)", artist: "Arijit Singh")
        radio.setStation("now", [testSong("m1"), second])
        radio.setStation("m1", [second, testSong("fresh")])
        let (controller, _) = makeController(radio: radio)

        radio.gate = RadioGate()
        controller.setItems([testSong("now")], startIndex: 0)
        await waitUntil { radio.requests == ["now"] }

        controller.addToQueue(testSong("m1"))
        controller.addToQueue(secondManual)
        radio.gate?.release()
        await controller.waitForAutoplay()

        XCTAssertEqual(radio.requests, ["now", "m1"])
        XCTAssertEqual(controller.state.upcomingIds, ["m1", "m2-audio", "fresh"])
    }

    func testLocalFileNeverStartsAStationEvenWithCustomSeedOverride() async throws {
        let radio = FakeRadioSource()
        let local = testSong("file:///var/mobile/local.m4a")
        radio.setStation(local.videoId, station("r", count: 2))

        let loaderTracks = try await AutoplayLoader(source: radio).loadTracks(existing: [], seedSong: local)
        XCTAssertEqual(loaderTracks, [])
        XCTAssertTrue(radio.requests.isEmpty)

        let (controller, _) = makeController(radio: radio)
        controller.setItems([local], startIndex: 0)
        await controller.waitForAutoplay()
        XCTAssertTrue(radio.requests.isEmpty)
        XCTAssertEqual(controller.state.ids, [local.videoId])

        // A duplicate-only page containing only the seed and a local file makes no second request.
        radio.setStation("now", [testSong("now"), local])
        controller.setItems([testSong("now")], startIndex: 0)
        await controller.waitForAutoplay()
        XCTAssertEqual(radio.requests, ["now"])
        XCTAssertEqual(controller.state.ids, ["now"])
    }

    func testRecentHistoryIsBoundedWhileDontRepeatKeepsLongerSessionHistory() async {
        let oldManual = testSong("old-manual", tier: .userQueue)
        let timeline = [oldManual] + (0...50).map { testSong("c\($0)", tier: .context) }

        // Default mode bounds recent history to QueueHistory.maxEntries (25).
        let defaultRadio = FakeRadioSource()
        let (defaultController, _) = makeController(autoplay: false, radio: defaultRadio)
        defaultController.setItems(timeline, startIndex: 0)
        for _ in 0..<51 { defaultController.skipToNext() }
        XCTAssertEqual(defaultController.state.currentSong?.videoId, "c50")

        defaultRadio.setStation("c50", [oldManual, testSong("c24"), testSong("fresh")])
        defaultController.toggleAutoplay()
        await defaultController.waitForAutoplay()
        XCTAssertEqual(defaultController.state.upcomingIds, ["old-manual", "fresh"], "c24 remains inside the 25-entry recent history window")

        // Don't-repeat mode keeps the longer session history beyond 25 entries.
        let sessionRadio = FakeRadioSource()
        let (sessionController, settings) = makeController(autoplay: true, radio: sessionRadio)
        settings.dontRepeatSuggestions = true
        sessionController.setItems(timeline, startIndex: 0)
        for _ in 0..<50 { sessionController.skipToNext() }
        sessionRadio.setStation("c50", [oldManual, testSong("c24"), testSong("fresh")])
        sessionController.skipToNext()
        await sessionController.waitForAutoplay()
        XCTAssertEqual(sessionController.state.currentSong?.videoId, "c50")
        XCTAssertEqual(sessionController.state.upcomingIds, ["fresh"])
    }

    func testPartyDeliveryRechecksDuplicatesBeforeOffering() async {
        let radio = FakeRadioSource()
        radio.setStation("now", [testSong("added"), testSong("fresh")])
        let (controller, _) = makeController(autoplay: false, radio: radio)
        var offered: [[Song]] = []
        controller.partyAutoplaySupplier = { songs in
            offered.append(songs)
            return true
        }
        controller.party = AutoplayPartyContext(
            code: "ABC123",
            yourMemberId: "me",
            members: [.init(memberId: "me", isHost: true)],
            partyAutoplayEnabled: true
        )

        radio.gate = RadioGate()
        controller.setItems([testSong("now")], startIndex: 0)
        await waitUntil { radio.requests == ["now"] }

        controller.insertItems([testSong("added", tier: .userQueue)], at: 1)
        radio.gate?.release()
        await controller.waitForAutoplay()

        XCTAssertEqual(offered.count, 1)
        XCTAssertEqual(offered.first?.map(\.videoId), ["fresh"])
    }

    func testFailedShortQueueRetriesOnceAfterDetachedDelay() async {
        // 1 track ahead recovers after the detached delay without changing waitForAutoplay.
        let oneAheadRadio = FakeRadioSource()
        oneAheadRadio.setFailure("a", times: 1)
        oneAheadRadio.setStation("a", station("r", count: 2))
        let (oneAhead, _) = makeController(radio: oneAheadRadio)
        oneAhead.autoplayLowQueueRetryDelay = .milliseconds(30)
        oneAhead.setItems([testSong("a"), testSong("b")], startIndex: 0)
        await oneAhead.waitForAutoplay()
        XCTAssertEqual(oneAheadRadio.requests, ["a"], "initial waitForAutoplay sees only the first attempt")
        XCTAssertTrue(oneAhead.hasPendingAutoplayRetry)
        await oneAhead.waitForAutoplayRetry()
        XCTAssertEqual(oneAheadRadio.requests, ["a", "a"])
        XCTAssertFalse(oneAhead.hasPendingAutoplayRetry)
        XCTAssertEqual(oneAhead.state.upcomingIds, ["b", "r1", "r2"])

        // 2 tracks ahead also recovers once.
        let twoAheadRadio = FakeRadioSource()
        twoAheadRadio.setFailure("a", times: 1)
        twoAheadRadio.setStation("a", station("s", count: 2))
        let (twoAhead, _) = makeController(radio: twoAheadRadio)
        twoAhead.autoplayLowQueueRetryDelay = .milliseconds(30)
        twoAhead.setItems([testSong("a"), testSong("b"), testSong("c")], startIndex: 0)
        await twoAhead.waitForAutoplay()
        XCTAssertEqual(twoAheadRadio.requests, ["a"])
        XCTAssertTrue(twoAhead.hasPendingAutoplayRetry)
        await twoAhead.waitForAutoplayRetry()
        XCTAssertEqual(twoAheadRadio.requests, ["a", "a"])
        XCTAssertEqual(twoAhead.state.upcomingIds, ["b", "c", "s1", "s2"])

        // Repeated failures stop after one detached retry instead of re-arming endlessly.
        let failingRadio = FakeRadioSource()
        failingRadio.setFailure("a")
        let (failing, _) = makeController(radio: failingRadio)
        failing.autoplayLowQueueRetryDelay = .milliseconds(30)
        failing.setItems([testSong("a"), testSong("b")], startIndex: 0)
        await failing.waitForAutoplay()
        await failing.waitForAutoplayRetry()
        XCTAssertEqual(failingRadio.requests, ["a", "a"])
        XCTAssertFalse(failing.hasPendingAutoplayRetry)
    }

    func testDetachedLowQueueRetryIsCancelledOnTransitionOffRepeatAllOrQueueChange() async {
        // Track transition cancels pending retry for the track left behind.
        let transitionRadio = FakeRadioSource()
        transitionRadio.setFailure("a")
        transitionRadio.setStation("b", station("rb", count: 1))
        let (transition, _) = makeController(radio: transitionRadio)
        transition.autoplayLowQueueRetryDelay = .milliseconds(40)
        transition.setItems([testSong("a"), testSong("b")], startIndex: 0)
        await transition.waitForAutoplay()
        XCTAssertTrue(transition.hasPendingAutoplayRetry)
        transition.skipToNext()
        XCTAssertFalse(transition.hasPendingAutoplayRetry)
        await transition.waitForAutoplayRetry()
        XCTAssertEqual(transitionRadio.requests.filter { $0 == "a" }.count, 1)

        // Switching AutoPlay off cancels pending retry.
        let offRadio = FakeRadioSource()
        offRadio.setFailure("a")
        let (off, _) = makeController(radio: offRadio)
        off.autoplayLowQueueRetryDelay = .milliseconds(40)
        off.setItems([testSong("a"), testSong("b")], startIndex: 0)
        await off.waitForAutoplay()
        XCTAssertTrue(off.hasPendingAutoplayRetry)
        off.toggleAutoplay()
        XCTAssertFalse(off.hasPendingAutoplayRetry)
        await off.waitForAutoplayRetry()
        XCTAssertEqual(offRadio.requests, ["a"])

        // Switching to repeat-all cancels pending retry even when no AutoPlay tracks exist yet.
        let repeatRadio = FakeRadioSource()
        repeatRadio.setFailure("a")
        let (repeating, _) = makeController(radio: repeatRadio)
        repeating.autoplayLowQueueRetryDelay = .milliseconds(40)
        repeating.setItems([testSong("a"), testSong("b")], startIndex: 0)
        await repeating.waitForAutoplay()
        XCTAssertTrue(repeating.hasPendingAutoplayRetry)
        repeating.setRepeatMode(.all)
        XCTAssertFalse(repeating.hasPendingAutoplayRetry)
        await repeating.waitForAutoplayRetry()
        XCTAssertEqual(repeatRadio.requests, ["a"])

        // Growing the upcoming queue past 2 skips the scheduled retry when it wakes.
        let grownRadio = FakeRadioSource()
        grownRadio.setFailure("a")
        let (grown, _) = makeController(radio: grownRadio)
        grown.autoplayLowQueueRetryDelay = .milliseconds(40)
        grown.setItems([testSong("a"), testSong("b")], startIndex: 0)
        await grown.waitForAutoplay()
        grown.addToQueue(testSong("c"))
        grown.addToQueue(testSong("d"))
        await grown.waitForAutoplayRetry()
        XCTAssertFalse(grown.hasPendingAutoplayRetry)
        XCTAssertEqual(grownRadio.requests, ["a"])

        // Emptying the tail cancels the pending retry before immediately re-arming.
        let emptiedRadio = FakeRadioSource()
        emptiedRadio.setFailure("a", times: 1)
        emptiedRadio.setStation("a", station("q", count: 1))
        let (emptied, _) = makeController(radio: emptiedRadio)
        emptied.autoplayLowQueueRetryDelay = .seconds(5)
        emptied.setItems([testSong("a"), testSong("b")], startIndex: 0)
        await emptied.waitForAutoplay()
        XCTAssertTrue(emptied.hasPendingAutoplayRetry)
        emptied.removeFromQueue(at: 1)
        XCTAssertFalse(emptied.hasPendingAutoplayRetry)
        await emptied.waitForAutoplay()
        XCTAssertEqual(emptied.state.ids, ["a", "q1"])
    }

    func testUnsuccessfulReconnectLeavesManualContinuationIntact() async {
        for fails in [true, false] {
            let radio = FakeRadioSource()
            let (controller, _) = makeController(radio: radio)
            controller.setItems([testSong("now")], startIndex: 0)
            await controller.waitForAutoplay()
            XCTAssertEqual(controller.trackDidFinish(), .ended)
            await controller.waitForAutoplay()
            if fails { radio.setFailure("now") }
            let before = radio.requests.count
            controller.retryAutoplayIfNeeded()
            await controller.waitForAutoplay()
            XCTAssertEqual(radio.requests.count, before + 1)
            controller.addToQueue(testSong("manual"))
            XCTAssertEqual(controller.state.currentSong?.videoId, "manual")
            await controller.waitForAutoplay()
        }
    }

    func testReconnectStartedBeforeTheSongEndsStillAdvancesOnce() async {
        let radio = FakeRadioSource()
        let (controller, _) = makeController(radio: radio)
        controller.setItems([testSong("now")], startIndex: 0)
        await controller.waitForAutoplay()
        radio.setStation("now", station("r", count: 2))
        radio.gate = RadioGate()
        controller.retryAutoplayIfNeeded()
        await waitUntil { radio.requests.count == 3 }
        XCTAssertEqual(controller.trackDidFinish(), .ended)
        radio.gate?.release()
        await controller.waitForAutoplay()
        XCTAssertEqual(controller.state.currentSong?.videoId, "r1")
        XCTAssertEqual(controller.state.upcomingIds, ["r2"])
    }

    func testReconnectRetryRecoversOnceIsDebouncedAndPreventsLateReplay() async {
        final class ControlledClock: @unchecked Sendable {
            private let lock = NSLock()
            private let base = ContinuousClock.now
            private var offset: Duration = .zero

            func now() -> ContinuousClock.Instant { lock.withLock { base + offset } }
            func advance(by duration: Duration) { lock.withLock { offset += duration } }
        }

        let clock = ControlledClock()
        let radio = FakeRadioSource()
        radio.setFailure("now", times: 5)
        radio.setStation("now", station("late", count: 2))
        let (controller, _) = makeController(radio: radio)
        controller.autoplayReconnectDebounce = .seconds(2)
        controller.autoplayClockNow = { clock.now() }

        // Initial load + 1 empty refresh fail (requests 1 and 2).
        controller.setItems([testSong("now")], startIndex: 0)
        await controller.waitForAutoplay()
        XCTAssertEqual(radio.requests.count, 2)

        // First reconnect retry runs immediately (request 3); repeats within 2s are debounced.
        controller.retryAutoplayIfNeeded()
        await controller.waitForAutoplay()
        XCTAssertEqual(radio.requests.count, 3)

        controller.retryAutoplayIfNeeded()
        await controller.waitForAutoplay()
        XCTAssertEqual(radio.requests.count, 3)

        clock.advance(by: .seconds(1))
        controller.retryAutoplayIfNeeded()
        await controller.waitForAutoplay()
        XCTAssertEqual(radio.requests.count, 3)

        // The queue runs out offline (requests 4 and 5 exhaust remaining failures).
        XCTAssertEqual(controller.trackDidFinish(), .ended)
        await controller.waitForAutoplay()
        XCTAssertEqual(radio.requests.count, 5)

        // After debounce elapses and connectivity returns, retry refills upcoming without late replay.
        let recorder = ItemChangeRecorder()
        recorder.attach(to: controller)
        clock.advance(by: .seconds(1))
        controller.retryAutoplayIfNeeded()
        await controller.waitForAutoplay()
        XCTAssertEqual(radio.requests.count, 6)
        XCTAssertEqual(controller.state.currentSong?.videoId, "now")
        XCTAssertEqual(controller.state.upcomingIds, ["late1", "late2"])
        XCTAssertTrue(recorder.changes.isEmpty, "reconnect must not unexpectedly restart an ended queue")

        // Once recovered, further reconnect signals do not re-hit the station.
        clock.advance(by: .seconds(10))
        controller.retryAutoplayIfNeeded()
        await controller.waitForAutoplay()
        XCTAssertEqual(radio.requests.count, 6)
    }

    func testReconnectRetryRespectsHealthyStationsSleepTimerRepeatPartyAndLocalFiles() async {
        // Healthy partial station is not re-requested on reconnect.
        let partialRadio = FakeRadioSource()
        partialRadio.setStation("now", station("r", count: 2))
        let (partial, _) = makeController(radio: partialRadio)
        partial.setItems([testSong("now")], startIndex: 0)
        await partial.waitForAutoplay()
        partial.retryAutoplayIfNeeded()
        await partial.waitForAutoplay()
        XCTAssertEqual(partialRadio.requests, ["now"])

        // Sleep timer "end of this track" stays armed and pauses on transition after reconnect recovery.
        let sleepRadio = FakeRadioSource()
        sleepRadio.setFailure("a", times: 1)
        sleepRadio.setStation("a", station("r", count: 2))
        let timer = SleepTimer()
        let sleepController = PlaybackQueueController(settings: makeSettings(autoplay: true), radioSource: sleepRadio, sleepTimer: timer)
        sleepController.autoplayEmptyRefreshDelay = .milliseconds(10)
        let recorder = ItemChangeRecorder()
        recorder.attach(to: sleepController)
        sleepController.setItems([testSong("a"), testSong("b")], startIndex: 0)
        await sleepController.waitForAutoplay()
        timer.startAfterTrack()
        sleepController.retryAutoplayIfNeeded()
        await sleepController.waitForAutoplay()
        XCTAssertEqual(sleepController.state.upcomingIds, ["b", "r1", "r2"])
        XCTAssertTrue(timer.isRunning)
        XCTAssertEqual(sleepController.trackDidFinish(), .advanced(index: 1))
        XCTAssertEqual(recorder.last?.playback, .pause)
        XCTAssertFalse(timer.isRunning)

        // Repeat-all, non-supplier party members, and local files stay quiet on reconnect.
        let repeatRadio = FakeRadioSource()
        repeatRadio.setFailure("now")
        let (repeating, _) = makeController(radio: repeatRadio)
        repeating.setItems([testSong("now")], startIndex: 0)
        await repeating.waitForAutoplay()
        let beforeRepeatAll = repeatRadio.requests.count
        repeating.setRepeatMode(.all)
        repeating.retryAutoplayIfNeeded()
        await repeating.waitForAutoplay()
        XCTAssertEqual(repeatRadio.requests.count, beforeRepeatAll)

        let partyRadio = FakeRadioSource()
        let (partyController, _) = makeController(autoplay: false, radio: partyRadio)
        partyController.party = AutoplayPartyContext(
            code: "ABC123",
            yourMemberId: "me",
            members: [.init(memberId: "host", isHost: true), .init(memberId: "me")],
            partyAutoplayEnabled: true
        )
        partyController.setItems([testSong("now")], startIndex: 0)
        partyController.retryAutoplayIfNeeded()
        await partyController.waitForAutoplay()
        XCTAssertTrue(partyRadio.requests.isEmpty)

        let localRadio = FakeRadioSource()
        let (localController, _) = makeController(radio: localRadio)
        localController.setItems([testSong("file:///var/mobile/offline.m4a")], startIndex: 0)
        localController.retryAutoplayIfNeeded()
        await localController.waitForAutoplay()
        XCTAssertTrue(localRadio.requests.isEmpty)
    }
}
