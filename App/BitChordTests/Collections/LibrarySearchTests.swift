import BitChordCore
import InnerTube
import XCTest
@testable import BitChord

/// Ports Android v1.12's `LibrarySearchTest.kt`.
final class LibrarySearchTests: XCTestCase {
    private func item(_ title: String, subtitle: String = "") -> ShelfItem {
        ShelfItem(title: title, subtitle: subtitle, thumbnailUrl: nil, videoId: nil, browseId: title)
    }

    func testBlankQueryMatchesEverything() {
        XCTAssertTrue(LibrarySearch.matches(item("Gym"), query: ""))
        XCTAssertTrue(LibrarySearch.matches(item("Gym"), query: "   "))
    }

    func testMatchesTitleAndSubtitleIgnoringCase() {
        XCTAssertTrue(LibrarySearch.matches(item("Late Night Drive"), query: "night"))
        XCTAssertTrue(LibrarySearch.matches(item("Late Night Drive"), query: "LATE"))
        XCTAssertTrue(LibrarySearch.matches(item("Discovery", subtitle: "Album • Daft Punk • 2001"), query: "daft"))
    }

    func testEveryWordMustMatchSomewhere() {
        let album = item("Discovery", subtitle: "Album • Daft Punk")
        XCTAssertTrue(LibrarySearch.matches(album, query: "discovery punk"))
        XCTAssertFalse(LibrarySearch.matches(album, query: "discovery justice"))
    }

    func testOnlyPlaylistsAndAlbumsUseSpotifyStylePage() {
        XCTAssertTrue(LibrarySearch.usesSpotifyStylePage(shelfTitle: "Playlists"))
        XCTAssertTrue(LibrarySearch.usesSpotifyStylePage(shelfTitle: "Albums"))
        XCTAssertFalse(LibrarySearch.usesSpotifyStylePage(shelfTitle: "Artists"))
        XCTAssertFalse(LibrarySearch.usesSpotifyStylePage(shelfTitle: "On device"))
    }
}
