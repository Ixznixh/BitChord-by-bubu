import BitChordCore
import InnerTube
import PlaybackQueue
import SwiftUI

/// Matches Android v1.12's `LibrarySearch.kt` / `SpotifyStyleLibraryPage.kt`:
/// every whitespace-separated word must appear in the item's title or subtitle.
enum LibrarySearch {
    static func matches(_ item: ShelfItem, query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let haystack = "\(item.title) \(item.subtitle)".lowercased()
        return trimmed.lowercased()
            .split(whereSeparator: \.isWhitespace)
            .allSatisfy { haystack.contains($0) }
    }

    static func usesSpotifyStylePage(shelfTitle: String) -> Bool {
        let lower = shelfTitle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower == "playlists" || lower == "albums"
    }
}

/// A shelf's "Show all" (ports Android v1.12's `SpotifyStyleLibraryPage.kt` & `LibraryGridPage`).
///
/// Playlists and Albums default to a searchable list view with a compact sort + count + grid/list
/// toggle row. Other shelves retain the responsive grid.
struct LibraryShowAllScreen: View {
    let browseId: String
    let title: String

    @Environment(AppModel.self) private var model
    @Environment(AppSettings.self) private var settings
    @State private var remote: LoadState<[ShelfItem]> = .loading
    @State private var query = ""
    @AppStorage("ios_library_showall_grid_v1") private var useGridForSpotifyPage = false

    private var store: CollectionsStore { CollectionsStore.shared(for: model) }

    private var isLibraryShelf: Bool { browseId.hasPrefix(LibraryShelves.keyPrefix) }
    private var shelfTitle: String { String(browseId.dropFirst(LibraryShelves.keyPrefix.count)) }
    private var isPlaylists: Bool { isLibraryShelf && shelfTitle == YTMusicRepository.playlistsShelfTitle }
    private var spotifyStyle: Bool { isLibraryShelf && LibrarySearch.usesSpotifyStylePage(shelfTitle: shelfTitle) }
    private var showGrid: Bool { !spotifyStyle || useGridForSpotifyPage }

    /// The shelf as it stands now: the library's (or the on-device one), not a snapshot.
    private var shelf: LoadState<HomeShelf> {
        guard isLibraryShelf else {
            return remote.map { HomeShelf(title: title, items: $0) }
        }
        if shelfTitle == L10n.onDevice {
            return .success(LibraryShelves.onDevice(settings: settings, downloadedPlaylists: store.service.downloadedPlaylists,
                                                    devicePlaylists: store.devicePlaylists.playlists))
        }
        if isPlaylists && !store.service.isSignedIn {
            // Signed out, the Library's Playlists shelf holds only the playlists kept on this device.
            return .success(HomeShelf(title: shelfTitle, items: LibraryShelves.cards(store.devicePlaylists.playlists)))
        }
        switch store.library {
        case .success(let page):
            return .success(page.shelves.first { $0.title == shelfTitle } ?? HomeShelf(title: shelfTitle, items: []))
        case .loading: return .loading
        case .error(let message): return .error(message)
        }
    }

    var body: some View {
        GeometryReader { proxy in
            let available = proxy.size.width - CollectionsMetrics.gutter * 2
            let count = CollectionsMetrics.gridColumns(available: available)
            let columns = Array(repeating: GridItem(.flexible(), spacing: CollectionsMetrics.gridSpacing, alignment: .top), count: count)
            ScrollView {
                switch shelf {
                case .loading:
                    ListSkeleton()
                case .error(let message):
                    MessageState(message: message, actionLabel: L10n.retry) { Task { await reload() } }
                case .success(let loaded):
                    let sorted = loaded.pinnedFirst(settings.pinnedPlaylists).sortedForLibrary(settings.librarySort)
                    let filtered = spotifyStyle ? sorted.items.filter { LibrarySearch.matches($0, query: query) } : sorted.items
                    VStack(alignment: .leading, spacing: 12) {
                        if spotifyStyle {
                            controlsBar(count: filtered.count)
                                .padding(.horizontal, CollectionsMetrics.gutter)
                                .padding(.top, 8)
                        }
                        if spotifyStyle && !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && filtered.isEmpty {
                            MessageState(message: L10n.noResults, actionLabel: L10n.clear) {
                                query = ""
                            }
                        } else if showGrid {
                            LazyVGrid(columns: columns, spacing: 20) {
                                if isPlaylists && store.service.isSignedIn && query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    NewShelfCard(label: L10n.newPlaylist, subtitle: L10n.savedToYoutubeMusic, width: nil) {
                                        model.router.present(.playlistPicker([]))
                                    }
                                }
                                ForEach(Array(filtered.enumerated()), id: \.offset) { index, item in
                                    LibraryShelfCard(item: item, width: nil, isPinned: item.browseId.map(settings.pinnedPlaylists.contains) ?? false)
                                        .onTapGesture { open(item) }
                                        .shelfCardContextMenu(item)
                                        .accessibilityAddTraits(.isButton)
                                        .accessibilityIdentifier("libraryCard")
                                        .prefetchingCovers(after: index, in: filtered, pixels: ArtworkSize.card) { [$0.thumbnailUrl] }
                                }
                            }
                            .padding(.horizontal, CollectionsMetrics.gutter)
                            .padding(.vertical, spotifyStyle ? 4 : 12)
                        } else {
                            LazyVStack(alignment: .leading, spacing: 6) {
                                if isPlaylists && store.service.isSignedIn && query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    newPlaylistRow
                                }
                                ForEach(Array(filtered.enumerated()), id: \.offset) { index, item in
                                    LibraryShelfListRow(item: item, isPinned: item.browseId.map(settings.pinnedPlaylists.contains) ?? false)
                                        .onTapGesture { open(item) }
                                        .shelfCardContextMenu(item)
                                        .accessibilityAddTraits(.isButton)
                                        .accessibilityIdentifier("libraryCard")
                                        .prefetchingCovers(after: index, in: filtered, pixels: ArtworkSize.card) { [$0.thumbnailUrl] }
                                }
                            }
                            .padding(.horizontal, CollectionsMetrics.gutter)
                            .padding(.bottom, 12)
                        }
                    }
                }
            }
            .collectionsListBottomInset()
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .task { if !isLibraryShelf, remote.isLoading { await reload() } }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("screen.libraryShowAll")
    }

    private func controlsBar(count: Int) -> some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField(L10n.search, text: $query)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("libraryShowAll.search")
                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L10n.clear)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 38)
            .background(Color(.secondarySystemFill), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            HStack {
                LibrarySortButton()
                Spacer(minLength: 8)
                Text("\(count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("libraryShowAll.count")
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { useGridForSpotifyPage.toggle() }
                } label: {
                    Image(systemName: useGridForSpotifyPage ? "list.bullet" : "square.grid.2x2")
                        .font(.subheadline.weight(.medium))
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(useGridForSpotifyPage ? L10n.listView : L10n.gridView)
                .accessibilityIdentifier("libraryShowAll.layoutToggle")
            }
        }
    }

    private var newPlaylistRow: some View {
        Button {
            model.router.present(.playlistPicker([]))
        } label: {
            HStack(spacing: 12) {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color(.secondarySystemFill))
                    .frame(width: 56, height: 56)
                    .overlay(Image(systemName: "plus").font(.title3.weight(.semibold)).foregroundStyle(Color.primary))
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.newPlaylist)
                        .font(CollectionsType.title)
                        .foregroundStyle(Color.primary)
                    Text(L10n.savedToYoutubeMusic)
                        .font(CollectionsType.bodySmall)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .frame(minHeight: 64)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("libraryShowAll.newPlaylistRow")
    }

    private func reload() async {
        guard !isLibraryShelf else {
            await store.loadLibrary()
            return
        }
        remote = .loading
        do {
            let items = try await store.service.shelfItems(browseId)
            remote = items.isEmpty ? .error(L10n.noTracksHere) : .success(items)
        } catch {
            remote = .error(error.localizedDescription)
        }
    }

    private func open(_ item: ShelfItem) {
        if let videoId = item.videoId, !videoId.isEmpty {
            let song = Song(videoId: videoId, title: item.title, artist: InnerTubeParser.artistFromSubtitle(item.subtitle),
                            thumbnailUrl: item.thumbnailUrl)
            model.player.playSong(song, source: QueueSource(title: title, type: .home))
            return
        }
        guard let browse = item.asBrowseItem() else { return }
        model.router.open(AppRoute.browse(browse.browseId, seed: browse))
    }
}

private struct LibraryShelfListRow: View {
    let item: ShelfItem
    var isPinned = false

    var body: some View {
        HStack(spacing: 12) {
            ArtworkImage(item.thumbnailUrl, pixels: ArtworkSize.card, cornerRadius: 8)
                .frame(width: 56, height: 56)
                .clipped()
                .background(Color(.secondarySystemFill), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    if isPinned {
                        Image(systemName: "pin.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel(L10n.pinned)
                    }
                    Text(item.title)
                        .font(CollectionsType.title)
                        .lineLimit(1)
                }
                if !item.subtitle.isEmpty {
                    Text(item.subtitle)
                        .font(CollectionsType.bodySmall)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .frame(minHeight: 64)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}
