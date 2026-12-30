import BitChordCore
import InnerTube
import PlaybackQueue
import SwiftUI

/// Home (ports ui/screens/HomeScreen.kt and how MainActivity.kt places it on the Home tab).
///
/// Top to bottom, as on Android: the page title ("Listen Now", here the navigation bar's large
/// title — the iOS form of a big in-list heading that hands over to the bar as it scrolls away),
/// the sign-in banner when signed out, then YouTube Music's shelves. "Recents" leads when signed
/// in, as a sideways row of four-track columns or big cards (toggled in its heading); otherwise the first
/// shelf is the big-card hero; every other shelf is a row of square cards. More shelves load as
/// the end nears, and pulling down refreshes in place.
///
/// Tapping a song card plays it as a one-off (MainActivity's `playRadio`: it plays, the listener's
/// queue follows, AutoPlay carries on); tapping any other card opens its page. Holding a card opens
/// the song or album/playlist menu (none for artists). There is no toolbar of its own: the shared
/// top bar is the only chrome.
struct HomeScreen: View {
    @Environment(AppModel.self) private var model
    @Environment(AppSettings.self) private var settings
    @State private var feed = HomeFeedModel()
    @AppStorage("ios_home_shelf_layout_v1") private var layoutData = Data()
    @State private var customizing = false
    @State private var snowfall = false
    @State private var currentDate = Date()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    private var holidayActive: Bool {
        let cal = Calendar(identifier: .gregorian)
        let comps = cal.dateComponents([.month, .day], from: currentDate)
        let m = comps.month ?? 0
        let d = comps.day ?? 0
        return m == 12 || (m == 1 && d <= 6)
    }

    /// True only while the Snow toggle in `shelfList` is actually rendered, so the overlay cannot
    /// remain active during loading or error states where the control is absent.
    private var snowControlShown: Bool {
        holidayActive && feed.state.value != nil
    }

    private func nextHolidayBoundary(after date: Date) -> Date {
        let cal = Calendar(identifier: .gregorian)
        let comps = cal.dateComponents([.year, .month, .day], from: date)
        let year = comps.year ?? 2026
        let m = comps.month ?? 1
        let d = comps.day ?? 1
        let target: DateComponents
        if m == 12 {
            target = DateComponents(year: year + 1, month: 1, day: 7, hour: 0, minute: 0, second: 0)
        } else if m == 1 && d <= 6 {
            target = DateComponents(year: year, month: 1, day: 7, hour: 0, minute: 0, second: 0)
        } else {
            target = DateComponents(year: year, month: 12, day: 1, hour: 0, minute: 0, second: 0)
        }
        return cal.date(from: target) ?? date.addingTimeInterval(86_400)
    }

    private var layout: HomeShelfLayout { HomeShelfLayout.decode(layoutData) }

    private var layoutBinding: Binding<HomeShelfLayout> {
        Binding(get: { layout }, set: { layoutData = $0.encoded })
    }

    private func visibleShelves(_ shelves: [HomeShelf]) -> [HomeShelf] {
        layout.visible(shelves, speedDial: settings.homeSpeedDial,
                       hideRecents: settings.hideRecents, hideTopPicks: settings.hideTopPicks,
                       hideMoods: settings.hideHomeMoods)
    }
    /// The shelves on screen (by `feedKey`), so paging only runs while the tail is in view.
    @State private var onScreen: Set<String> = []

    var body: some View {
        let state = feed.state
        GeometryReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if !model.accounts.isSignedIn {
                        SignInBanner { model.router.present(.googleSignIn) }
                            .padding(.bottom, 8)
                    }
                    if !feed.chips.isEmpty { categoryPicker }
                    // Each state gets a container of its own. The shell's version switched states
                    // inside one LazyVStack, skeletons as `ForEach(0..<4, id: \.self)` and shelves as
                    // `ForEach(…, id: \.offset)`: the same ids, so the lazy stack kept the skeleton
                    // rows it already had and Home stayed on its skeleton over a loaded feed.
                    switch state {
                    case .loading:
                        VStack(alignment: .leading, spacing: 0) {
                            if feed.recentlyPlayedLoading && !settings.hideRecents {
                                RecentsSkeleton(listLayout: settings.homeRecentsViewType == .list, width: proxy.size.width)
                                // Recents owns the leading layout while it loads, so the feed
                                // behind it starts with ordinary shelves rather than a hero.
                                FeedSkeleton(firstIsHero: false, width: proxy.size.width)
                            } else {
                                FeedSkeleton(width: proxy.size.width)
                            }
                        }
                        .transition(.opacity)
                    case .error(let message):
                        BrowseMessage(message: message, actionTitle: L10n.retry) { selectCategory(feed.selectedChip) }
                        // The feed needs a connection; what's already on the device doesn't.
                        Button(DownloadsText.offlineBackup) { model.router.open(.offlineBackup) }
                            .buttonStyle(.borderedProminent)
                            .buttonBorderShape(.capsule)
                            .frame(maxWidth: .infinity)
                            .accessibilityIdentifier("home.offlineBackup")
                    case .success(let shelves):
                        shelfList(visibleShelves(shelves), width: proxy.size.width)
                    }
                }
                .padding(.bottom, 16)
            }
            .refreshable {
                await feed.refresh(model.repository, listener: model.accounts.listenerKey, signedIn: model.accounts.isSignedIn)
            }
        }
        .sheet(isPresented: $customizing) {
            HomeCustomizationSheet(shelves: feed.state.value ?? [], layout: layoutBinding)
        }
        .overlay {
            if snowfall && snowControlShown && !reduceMotion {
                HolidaySnowOverlay()
                    .allowsHitTesting(false)
                    .ignoresSafeArea()
            }
        }
        .onAppear {
            currentDate = Date()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { currentDate = Date() }
        }
        .task(id: currentDate) {
            let boundary = nextHolidayBoundary(after: currentDate)
            let remaining = boundary.timeIntervalSince(currentDate)
            guard remaining > 0 else {
                currentDate = Date()
                return
            }
            let wait = min(remaining, 86_400)
            try? await Task.sleep(for: .seconds(max(wait, 1)))
            guard !Task.isCancelled else { return }
            currentDate = Date()
        }
        .navigationTitle(L10n.listenNow)
        .navigationBarTitleDisplayMode(.large)
        .task {
            #if DEBUG
            if BrowseDebugLaunch.take("explore") != nil || BrowseDebugLaunch.target == "moodGenre" {
                model.router.select(.explore)
            } else if let query = BrowseDebugLaunch.take("search:") {
                model.router.select(.search)
                model.router.pendingSearch = AppRouter.PendingSearch(query: query, play: false)
            } else if BrowseDebugLaunch.target?.hasPrefix("typing:") == true {
                model.router.select(.search)
            } else if BrowseDebugLaunch.take("recents") != nil {
                for song in BrowseDebugLaunch.sampleRecents { model.searchHistory.record(SearchHistoryEntity(song: song)) }
                model.searchHistory.record(SearchHistoryEntity(item: BrowseItem(
                    browseId: "UC_kRDKYrUlrbtrSiyu5Tflg", title: "Daft Punk", subtitle: "", thumbnailUrl: nil, type: .artist)))
                model.router.select(.search)
            }
            #endif
        }
        .task(id: model.accounts.listenerKey) {
            // A different listener (sign-in, profile switch, sign-out) gets their own feed.
            guard !feed.isLoaded(for: model.accounts.listenerKey) else { return }
            reload()
        }
        // A container: without this the screen identifier lands on every child and hides theirs.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("screen.home")
    }

    private var categoryPicker: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                categoryButton(L10n.showAll, chip: nil)
                ForEach(feed.chips) { chip in
                    categoryButton(chip.title, chip: chip)
                }
            }
            .padding(.horizontal, BrowseMetrics.gutter)
            .padding(.vertical, 8)
        }
        .accessibilityIdentifier("home.categories")
    }

    private func categoryButton(_ title: String, chip: HomeChip?) -> some View {
        let selected = chip == feed.selectedChip
        return Button {
            guard !selected else { return }
            selectCategory(chip)
        } label: {
            Text(title).font(.subheadline.weight(selected ? .semibold : .regular))
                .padding(.horizontal, 12).padding(.vertical, 6)
                .foregroundStyle(selected ? Color(uiColor: .systemBackground) : Color.primary)
                .background(selected ? Color.primary : Color.secondary.opacity(0.12), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func selectCategory(_ chip: HomeChip?) {
        let catalog = model.repository
        let listener = model.accounts.listenerKey
        let signedIn = model.accounts.isSignedIn
        onScreen.removeAll()
        Task { await feed.select(chip, catalog: catalog, listener: listener, signedIn: signedIn) }
    }

    private func shelfList(_ shelves: [HomeShelf], width: CGFloat) -> some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            HomeActions(holidayActive: holidayActive, snowfall: $snowfall) { customizing = true }
                // Align the visible circle with the shelves, not the wider tap target.
                .padding(.horizontal, BrowseMetrics.gutter - 5)
            if shelves.isEmpty && !feed.loadingMore {
                BrowseMessage(message: L10n.noResults)
                if feed.continuation != nil {
                    Button(L10n.more) { Task { await feed.loadMore(model.repository) } }
                        .padding(.horizontal, BrowseMetrics.gutter)
                }
            }
            if feed.recentlyPlayedLoading && !settings.hideRecents {
                RecentsSkeleton(listLayout: settings.homeRecentsViewType == .list, width: width)
            }
            // Keyed by position and title, like HomeScreen.kt's `shelf.title + index`.
            ForEach(Array(shelves.enumerated()), id: \.element.feedKey) { index, shelf in
                shelfView(index: index, shelf: shelf, width: width)
                    .onAppear {
                        onScreen.insert(shelf.feedKey)
                        // Re-checked for every shelf that comes into view rather than on the edge
                        // of "the tail is visible": a page that appends a shelf or two leaves the
                        // list still near its end, and must ask again (HomeScreen.kt).
                        loadMoreIfNearEnd()
                    }
                    .onDisappear { onScreen.remove(shelf.feedKey) }
                    .prefetchingShelfCovers(after: index, in: shelves)
            }
            if feed.loadingMore {
                ShelfCardsSkeleton()
            }
        }
        .onChange(of: feed.refreshing) { _, refreshing in
            if !refreshing { loadMoreIfNearEnd() }
        }
        .onChange(of: feed.loadingMore) { _, busy in
            // A page that settled with the tail still on screen asks for the next one straight
            // away (HomeScreen.kt restarts its check on `loadingMore`). Only with the tail in view:
            // asking whenever a page settled would walk the whole feed with the reader at the top.
            if !busy { loadMoreIfNearEnd() }
        }
    }

    @ViewBuilder
    private func shelfView(index: Int, shelf: HomeShelf, width: CGFloat) -> some View {
        let open: (ShelfItem) -> Void = { item in openItem(item, shelfTitle: shelf.title) }
        if settings.homeSpeedDial && HomeShelfLayout.isSpeedDial(shelf) {
            HomeSpeedDialGrid(shelf: shelf, width: width, onOpen: open, onMenu: openMenu)
        } else if HomeShelfLayout.isRecents(shelf) {
            RecentShelf(shelf: shelf, width: width, onOpen: open, onMenu: openMenu)
        } else if index == 0 && (!feed.recentlyPlayedLoading || settings.hideRecents) {
            // The loading skeleton already owns the hero slot until Recents lands.
            HeroShelf(shelf: shelf, width: width, onOpen: open, onMenu: openMenu)
        } else {
            HomeShelfRow(shelf: shelf, onOpen: open, onMenu: openMenu)
        }
    }

    /// The Recents shelf's title as the repository names it (HomeScreen.kt's `RECENTS_TITLE`).
    static let recentsTitle = "Recents"

    private func reload() {
        let catalog = model.repository
        let listener = model.accounts.listenerKey
        let signedIn = model.accounts.isSignedIn
        onScreen.removeAll()
        // Unstructured, like Android's viewModelScope: leaving the tab mid-load must not cancel
        // the requests and strand the page on its skeleton.
        Task { await feed.load(catalog, listener: listener, signedIn: signedIn) }
    }

    /// HomeScreen.kt's paging check: nothing in flight (a continuation page or a first-page
    /// request), a page left to ask for, and one of the last three shelves on screen.
    private func loadMoreIfNearEnd() {
        guard !feed.refreshing, !feed.loadingMore, feed.continuation != nil, let shelves = feed.state.value else { return }
        guard visibleShelves(shelves).suffix(3).contains(where: { onScreen.contains($0.feedKey) }) else { return }
        let catalog = model.repository
        Task { await feed.loadMore(catalog) }
    }

    /// MainActivity's Home `onItemClick`: a song card starts a one-off from itself; any other card
    /// opens its page.
    private func openItem(_ item: ShelfItem, shelfTitle: String) {
        BrowseNavigator(app: model).openCard(item, source: QueueSource(title: shelfTitle, type: .home))
    }

    /// MainActivity's `onShelfLongPress`.
    private func openMenu(_ item: ShelfItem) {
        BrowseNavigator(app: model).openCardMenu(item)
    }
}

extension HomeShelf {
    /// A shelf's identity in a feed: titles are unique there (the feed de-duplicates by title).
    var feedKey: String { title.lowercased() }
}

/// Common.kt's `SignInBanner`: a rounded panel inviting the guest to sign in.
struct SignInBanner: View {
    let onSignIn: () -> Void

    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        // Side by side as on Android; at the accessibility text sizes the button drops under the
        // text, or the pair runs off the screen's edge.
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
            : AnyLayout(HStackLayout(spacing: 12))
        layout {
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.signInYoutubeMusic)
                    .font(BrowseFont.title)
                    .foregroundStyle(.primary)
                Text(L10n.personalizedRecommendations)
                    .font(BrowseFont.body)
                    .foregroundStyle(.secondary)
                    .lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button(L10n.signIn, action: onSignIn)
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .onTapGesture(perform: onSignIn)
        .padding(.horizontal, BrowseMetrics.gutter)
        .padding(.vertical, 8)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { onSignIn() }
        .accessibilityIdentifier("home.signInBanner")
    }
}

struct HomeActions: View {
    let holidayActive: Bool
    @Binding var snowfall: Bool
    let customize: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 0) {
            Button(L10n.customizeHome, systemImage: "slider.horizontal.3", action: customize)
                .accessibilityIdentifier("home.customize")
            if holidayActive {
                Button("Snow", systemImage: "snowflake") {
                    withAnimation(.easeInOut(duration: 0.25)) { snowfall.toggle() }
                }
                .foregroundStyle(!reduceMotion && snowfall ? Color.cyan : Color.primary)
                .disabled(reduceMotion)
                .accessibilityAddTraits(!reduceMotion && snowfall ? .isSelected : [])
                .accessibilityValue(reduceMotion ? "Unavailable with Reduce Motion" : (snowfall ? L10n.enabled : L10n.off))
                .accessibilityIdentifier("home.holidaySnow")
            }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(HomeActionStyle())
    }
}

/// The material stays small; the whole 44-point square responds to taps.
private struct HomeActionStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func makeBody(configuration: Configuration) -> some View {
        let icon = configuration.label
            .font(.system(size: 16, weight: .semibold))
            .frame(width: 34, height: 34)
        return Group {
            if reduceTransparency {
                icon.background(Color(uiColor: .secondarySystemBackground), in: Circle())
            } else if #available(iOS 26.0, *) {
                icon.glassEffect(.regular.interactive(), in: Circle())
            } else {
                icon.background(.ultraThinMaterial, in: Circle())
                    .overlay(Circle().strokeBorder(.primary.opacity(0.12), lineWidth: 0.5))
            }
        }
        .opacity(isEnabled ? (configuration.isPressed ? 0.65 : 1) : 0.4)
        .frame(width: 44, height: 44)
        .contentShape(Rectangle())
    }
}

/// Lightweight seasonal snowfall overlay active only through January 6 (matching Android v1.12).
private struct HolidaySnowOverlay: View {
    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            Canvas { ctx, size in
                for i in 0..<28 {
                    let seed = Double(i) * 1.6180339887
                    let speed = 18.0 + seed.truncatingRemainder(dividingBy: 1.0) * 26.0
                    let xBase = (sin(seed * 12.9898) * 43758.5453).truncatingRemainder(dividingBy: 1.0)
                    let x = abs(xBase) * size.width + sin(t * 0.9 + seed * 3.1) * 12.0
                    let y = (t * speed + seed * 97.0).truncatingRemainder(dividingBy: max(1, size.height + 20)) - 10
                    let r = 1.6 + seed.truncatingRemainder(dividingBy: 1.0) * 2.4
                    ctx.fill(Path(ellipseIn: CGRect(x: x, y: y, width: r * 2, height: r * 2)), with: .color(.white.opacity(0.65)))
                }
            }
        }
    }
}

/// Common.kt's `MessageState`: a centred line of text and, optionally, one action under it.
struct BrowseMessage: View {
    let message: String
    var actionTitle: String?
    var action: (() -> Void)?

    var body: some View {
        VStack(spacing: 16) {
            Text(message)
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, BrowseMetrics.gutter + 12)
        .padding(.vertical, 48)
        .accessibilityIdentifier("browse.message")
    }
}
