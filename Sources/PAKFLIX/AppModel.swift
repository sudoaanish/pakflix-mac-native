import AppKit
import Combine
import Foundation
import SwiftUI

enum Screen: Hashable {
    case home, originals, movies, shows, search, details, player
    case genre(String, String)
    case facet(SearchFacet, libraryID: String?)
    case originalsGenre(String)
    case extrasGrid(ExtrasGrid)
    case audiobooks, collections
    case library(String)
    case person(MediaPerson)
    case mergedPersonalLibraries
    case libraryGenre(libraryID: String, name: String)
    case personalFolder(libraryID: String, folderID: String, name: String)

    var audiobookCatalog: Bool { self == .audiobooks }
}

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var session: Session?
    @Published private(set) var sessionGeneration = UUID()
    @Published var authenticationNotice = ""
    enum SessionRecovery { case restore, signOut }
    @Published private(set) var sessionRecovery: SessionRecovery?
    private let persistence: SessionPersisting
    private var authenticationAttempt = UUID()
    private var catalogGenerations: [Screen: UUID] = [:]
    @Published var screen: Screen = .home
    @Published var detailsPreviousScreen: Screen = .home
    @Published var playerPreviousScreen: Screen = .home
    @Published var homePhase: LoadPhase = .idle
    @Published var refreshStatus = ""
    private var homeGeneration = 0
    private var libraryRevision = UUID()
    @Published var detailPhase: LoadPhase = .idle
    @Published var catalogs: [Screen: CatalogBucket] = [:]
    @Published var libraries: [LibraryView] = []
    var audiobookLibraries: [LibraryView] { libraries.filter(\.isAudiobookLibrary) }
    @Published var continueListening: [MediaItem] = []
    @Published var latestAudiobooks: [MediaItem] = []
    @Published private var latestAudiobookPhase: LoadPhase = .idle
    @Published var audiobookChapters: [String: [MediaChapter]] = [:]
    @Published var audiobookMetadata: [String: AudiobookMetadata] = [:]
    @Published var audiobookDescriptions: [String: String] = [:]
    @Published var customizingNavigation = false
    @Published var showingMediaStorageSettings = false
    @Published private(set) var mediaStorageRules = MediaStorageRules()
    private(set) var storageRulesRevision = 0

    func setStoragePath(_ path: String, location: MediaStorageLocation?) {
        guard let key = MediaStorageRules.pathKey(path) else { return }
        mediaStorageRules.paths[key] = location
        saveMediaStorageRules()
    }

    func setStorageLibrary(_ id: String, location: MediaStorageLocation?) {
        mediaStorageRules.libraries[id] = location
        saveMediaStorageRules()
    }

    private func saveMediaStorageRules() {
        storageRulesRevision += 1
        guard let namespace = api.cacheNamespace else { return }
        AppEnvironment.current.preferences.set(try? JSONEncoder().encode(mediaStorageRules), forKey: "mediaStorage|" + namespace)
    }

    @Published private var navigationLayout = NavigationLayout()

    var personalLibraries: [LibraryView] { libraries.filter(\.isPersonalMedia) }
    var personalLibraryGroup: PersonalLibraryGroup? { navigationLayout.personalLibraryGroup }
    var mergedPersonalMembers: [LibraryView] {
        let members = personalLibraryGroup?.members(in: libraries) ?? []
        return members.count >= 2 ? members : []
    }

    func setPersonalLibraryGroup(_ group: PersonalLibraryGroup?) {
        let wasBrowsingGroup = navigationSection == .mergedPersonalLibraries
        if let group {
            let name = group.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let ids = Set(group.members(in: libraries).map(\.id))
            guard !name.isEmpty, ids.count >= 2 else { return }
            navigationLayout.personalLibraryGroup = PersonalLibraryGroup(name: name, libraryIDs: ids)
        } else {
            navigationLayout.personalLibraryGroup = nil
            navigation.removeAll { $0.screen == .mergedPersonalLibraries }
        }
        saveNavigationLayout()
        if wasBrowsingGroup && mergedPersonalMembers.isEmpty { returnHomeAfterLibraryChange() }
    }

    var libraryDestinations: [NavigationTab] {
        let members = mergedPersonalMembers
        let memberIDs = Set(members.map(\.id))
        return libraries.compactMap { library in
            guard library.catalogKind != nil else { return nil }
            if memberIDs.contains(library.id) {
                guard library.id == members.first?.id, let group = personalLibraryGroup else { return nil }
                return NavigationTab(id: "merged-personal", screen: .mergedPersonalLibraries, name: group.name)
            }
            let name = library.isAudiobookLibrary && library.name.caseInsensitiveCompare("Books") == .orderedSame
                ? "Audiobooks" : library.name
            return NavigationTab(id: "library|" + library.id, screen: .library(library.id), name: name)
        }
    }

    var availableNavigationTabs: [NavigationTab] {
        var tabs = [NavigationTab(id: "home", screen: .home, name: "Home")]
        if !collections.isEmpty || libraries.contains(where: { $0.kind.lowercased() == "boxsets" }) {
            tabs.append(NavigationTab(id: "collections", screen: .collections, name: "Collections"))
        }
        tabs += libraryDestinations
        tabs.append(NavigationTab(id: "originals", screen: .originals, name: "Originals"))
        return navigationLayout.ordered(tabs)
    }

    var navigationTabs: [NavigationTab] {
        availableNavigationTabs.filter { navigationTabVisible($0.id) }
    }

    func navigationTabVisible(_ id: String) -> Bool { navigationLayout.visible(id) }

    func setNavigationTab(_ id: String, visible: Bool) {
        navigationLayout.visibility[id] = visible
        saveNavigationLayout()
        if !visible, availableNavigationTabs.first(where: { $0.id == id })?.screen == navigationSection {
            returnHomeAfterLibraryChange()
        }
    }

    func moveNavigationTabs(from offsets: IndexSet, to index: Int) {
        var ids = availableNavigationTabs.dropFirst().map(\.id)
        guard offsets.allSatisfy(ids.indices.contains), (0...ids.count).contains(index) else { return }
        ids.move(fromOffsets: offsets, toOffset: index)
        navigationLayout.order = ids + navigationLayout.order.filter { !ids.contains($0) }
        saveNavigationLayout()
    }

    func resetNavigationLayout() {
        navigationLayout = NavigationLayout()
        saveNavigationLayout()
        if navigationSection == .originals || navigationSection == .mergedPersonalLibraries { returnHomeAfterLibraryChange() }
        navigation.removeAll { $0.screen == .mergedPersonalLibraries }
    }

    private func saveNavigationLayout() {
        guard let namespace = api.cacheNamespace else { return }
        AppEnvironment.current.preferences.set(try? JSONEncoder().encode(navigationLayout), forKey: "navigationLayout|" + namespace)
    }

    private func returnHomeAfterLibraryChange() {
        navigation = []
        clearCardFocus()
        if screen == .player {
            playerPreviousScreen = .home
        } else {
            screen = .home
            selectedItem = nil
            detailTask?.cancel()
            detailRevision = UUID()
        }
    }

    func library(for target: Screen) -> LibraryView? {
        switch target {
        case .library(let id), .libraryGenre(let id, _), .personalFolder(let id, _, _): return libraries.first { $0.id == id }
        default: return nil
        }
    }

    func isAudiobookCatalog(_ target: Screen) -> Bool {
        target.audiobookCatalog || library(for: target)?.isAudiobookLibrary == true
    }

    func openPersonalFolder(_ item: MediaItem, in target: Screen) {
        guard let library = library(for: target) else { return }
        show(.personalFolder(libraryID: library.id, folderID: item.id, name: item.name))
    }

    func refreshNavigation() {
        if screen != .home && screen != .mergedPersonalLibraries { refreshVisible() }
        Task { await loadLibraries() }
    }

    func isSelectedTab(_ tab: Screen) -> Bool {
        if let library = library(for: tab) {
            switch navigationSection {
            case .movies: return library.id == libraries.first(where: { $0.catalogKind == "Movie" })?.id
            case .shows: return library.id == libraries.first(where: { $0.catalogKind == "Series" })?.id
            case .audiobooks: return library.id == audiobookLibraries.first?.id
            default: break
            }
        }
        return navigationSection == tab
    }
    @Published var librariesPhase: LoadPhase = .idle
    @Published var genres: [Screen: [String]] = [:]
    @Published var resume: [MediaItem] = []
    @Published var nextUp: [MediaItem] = []
    @Published private(set) var watchRecommendations: WatchRecommendations?
    @Published private(set) var facetsLoading = false
    @Published private(set) var searchFacets: [SearchFacet] = []
    @Published private(set) var localTrailers: [MediaItem] = []
    private var facetTask: Task<Void, Never>?
    private var recommendationTask: Task<Void, Never>?

    @Published var latestMovies: [MediaItem] = []
    @Published var latestShows: [MediaItem] = []
    @Published var collections: [MediaItem] = []
    @Published var heroItems: [MediaItem] = []
    @Published var homeRowTotals: [String: Int] = [:]
    @Published var homeRowNext: [String: Int] = [:]
    @Published var homeRowLoading: Set<String> = []
    @Published var homeRowErrors: [String: String] = [:]
    @Published var heroIndex = 0
    @Published var heroHovered = false
    @Published var searchTerm = ""
    @Published private(set) var peopleSearch = CatalogBucket()
    @Published var selectedItem: MediaItem?
    @Published var seasons: [MediaItem] = []
    @Published var episodes: [MediaItem] = []
    @Published var seasonPhase: LoadPhase = .idle
    @Published var extrasPhase: LoadPhase = .idle
    @Published var selectedSeasonDetails: MediaItem?
    private var staleDestinations: Set<Screen> = []
    @Published var lastRefreshDate: Date?
    @Published var selectedSeasonID: String?
    @Published var specialFeatures: [MediaItem] = []
    @Published var showExtras: [MediaItem] = []
    @Published var showExtrasPhase: LoadPhase = .idle
    private var playingExtraID: String?
    private var extraEndReported = false
    private var extraWasWatched = false
    private var extraPlaybackRevisions: [String: UUID] = [:]
    private var extraResumeTicks: [String: Int64] = [:]
    private var detailRevision = UUID()
    private var seasonRevision = UUID()
    private var extrasRequests: [String: UUID] = [:]
    var focusedExtra: (key: String, page: String, action: () -> Void)?

    @Published var similarItems: [MediaItem] = []
    @Published var collectionItems: [MediaItem] = []
    @Published var currentChoice: PlaybackChoice?
    @Published var requestedItem: MediaItem?
    @Published var nextEpisode: MediaItem?
    @Published var segments: [MediaSegment] = []
    @Published var skippedSegmentID: String?
    @Published var errorMessage: String?
    @Published var authLoading = false
    @Published var playbackLoading = false
    @Published var showPreparation = false
    @Published var startupStage = ""
    @Published var startupDetail = ""
    @Published var playbackInfoSeconds: Double?
    @Published var mediaResponseSeconds: Double?
    @Published var firstFrameSeconds: Double?
    @Published var qualityBitrate: Int? = nil
    @Published var repeatOne = false
    @Published var selectedAudioIndex: Int?
    @Published var selectedSubtitleIndex: Int?
    @Published var activeSubtitleIndex: Int?
    @Published var subtitleStatus = ""
    @Published var subtitleLoading = false
    @Published var subtitleCanRetry = false
    private(set) var subtitleTask: Task<Void, Never>?
    private var outputTask: Task<Void, Never>?
    private var subtitleGeneration = 0
    private var subtitleMediaGeneration = UUID()
    private var subtitleOperation: SubtitleOperation?
    private var subtitleRoute: SubtitleDeliveryRoute?
    private var subtitleFiles: [Int: URL] = [:]
    private var subtitleObservation: AnyCancellable?
    @Published var lastReportError: String?
    @Published var hasReportedPlayback = false
    @Published var favorites: [String: Bool] = [:]
    @Published var played: [String: Bool] = [:]

    @Published var catalogOptions: [Screen: CatalogOptions] = [:]
    @Published var searchFocusGeneration = 0
    var searchFocusPending = false
    @Published var focusRestorationGeneration = 0
    var personCreditFocus: String?
    @Published var personCreditCategories: [String: String] = [:]
    @Published var personRefreshGeneration = 0
    weak var window: NSWindow?
    var scrollBookmarks: [String: CGPoint] = [:]
    var focusedCardItem: MediaItem?
    var focusedCardAnchor: String?
    var focusBookmarks: [String: String] = [:]
    var reduceMotion = false { didSet { updateAudiobookEffects() } }
    var previewOpen = false
    private var nextHeroRotation = Date().addingTimeInterval(7)
    private struct NavigationEntry { let screen: Screen; let item: MediaItem?; let seasonID: String? }
    private var navigation: [NavigationEntry] = []
    var bookmarkKey: String {
        if case .extrasGrid(let grid) = screen { return grid.key }
        return screen == .details ? "details|\(selectedItem?.id ?? "")" : String(describing: screen)
    }
    var navigationSection: Screen {
        func isNested(_ value: Screen) -> Bool {
            switch value { case .details, .player, .extrasGrid: return true; default: return false }
        }
        let destination = isNested(screen) ? (navigation.last { !isNested($0.screen) }?.screen ?? detailsPreviousScreen) : screen
        switch destination {
        case .genre(let kind, _): return kind == "Movie" ? .movies : .shows
        case .originalsGenre: return .originals
        case .home, .originals, .movies, .shows, .audiobooks, .collections, .mergedPersonalLibraries: return destination
        case .library(let id), .personalFolder(let id, _, _), .libraryGenre(let id, _):
            return mergedPersonalMembers.contains { $0.id == id } ? .mergedPersonalLibraries : .library(id)
        default: return .home
        }
    }
    var detailPlayable: MediaItem? {
        guard let item = selectedItem else { return nil }
        if item.kind == "Series" {
            return resume.first { $0.seriesID == item.id } ?? nextUp.first { $0.seriesID == item.id } ?? episodes.first { !$0.isPlayed } ?? episodes.first
        }
        if item.kind == "Season" { return episodes.first { $0.resumeTicks > 0 } ?? episodes.first { !$0.isPlayed } ?? episodes.first }
        return item.isPlayable ? item : nil
    }
    func setCatalogOptions(_ options: CatalogOptions, for target: Screen) {
        let old = catalogOptions[target] ?? (library(for: target)?.isPersonalMedia == true ? CatalogOptions(sort: .title) : CatalogOptions())
        catalogOptions[target] = options
        if old.genre != options.genre || old.sort != options.sort {
            catalogTasks[target]?.cancel(); catalogs[target] = CatalogBucket()
            scrollBookmarks[String(describing: target)] = .zero
            loadCatalog(target, reset: true, pageSize: catalogPageSizes[target] ?? 42)
        }
    }
    private func rememberNavigation() { navigation.append(NavigationEntry(screen: screen, item: selectedItem, seasonID: selectedSeasonID)) }

    let api: JellyfinAPI
    let player: PlayerHost
    @Published var audiobookRevision = 0
    var audiobookState = AudiobookSessionState()
    var audiobookReportTail: Task<String?, Never>?
    private var scrobbleTask: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?
    private var peopleSearchTask: Task<Void, Never>?
    private(set) var playbackTask: Task<Void, Never>?
    private(set) var presentationTask: Task<Void, Never>?
    @Published var presentationStatus = ""
    private var playbackGeneration = 0
#if PAKFLIX_SECURE_MEDIA_GATEWAY
    private var mediaSwitchTask: Task<Void, Never>?
    private var mediaSwitchID = UUID()
    private var mediaSwitchInFlight = false
#endif
    private var preparationTask: Task<Void, Never>?
    private(set) var detailTask: Task<Void, Never>?
    private var heroTask: Task<Void, Never>?
    private var progressTask: Task<Void, Never>?
    private(set) var catalogTasks: [Screen: Task<Void, Never>] = [:]
    private(set) var mutationTasks: [UUID: Task<Void, Never>] = [:]
    private var catalogPageSizes: [Screen: Int] = [:]

    private var audiobookChapterObservation: AnyCancellable?

    init(api suppliedAPI: JellyfinAPI? = nil, persistence: SessionPersisting? = nil, startBackgroundTasks: Bool = true, playerHost: PlayerHost? = nil) {
        player = playerHost ?? PlayerHost()
        api = suppliedAPI ?? JellyfinAPI()
        self.persistence = persistence ?? NativeSessionStorage.live()
        session = api.session
        if suppliedAPI == nil { restoreSavedSession() }
        api.onUnauthorized = { [weak self] owner in self?.sessionRejected(owner) }
        subtitleObservation = player.$subtitleTracks.sink { [weak self] tracks in self?.updateSubtitleState(tracks) }
        audiobookChapterObservation = player.$embeddedChapters.sink { [weak self] chapters in
            guard !chapters.isEmpty, let self, player.usesNativeAudiobook,
                  let choice = currentChoice, choice.item.isAudiobook else { return }
            audiobookChapters[choice.item.id] = chapters
            if let summary = player.embeddedAudiobookDescription { audiobookDescriptions[choice.item.id] = summary }
            saveAudiobookFileMetadata(choice)
        }
        if suppliedAPI != nil { restoreHomeCache() }
        guard startBackgroundTasks else { return }
        if let owner = api.context {
            Task { guard api.owns(owner) else { return }; await refreshHome() }
            Task { guard api.owns(owner) else { return }; await loadLibraries() }
        }
        heroTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self, !Task.isCancelled else { return }
                if self.screen == .home && !self.heroHovered && !self.previewOpen && !self.reduceMotion && NSApp.isActive && self.heroItems.count > 1 && Date() >= self.nextHeroRotation {
                    self.heroIndex = (self.heroIndex + 1) % self.heroItems.count
                    self.nextHeroRotation = Date().addingTimeInterval(7)
                    self.prefetchHero()
                }
            }
        }
        progressTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                guard let self, !Task.isCancelled else { return }
                if self.session != nil && NSApp.isActive { await self.refreshProgress() }
            }
        }
    }

    func restoreSavedSession() {
        guard session == nil else { return }
        do {
            if let saved = try persistence.load() {
                api.activate(saved); session = saved; sessionGeneration = UUID()
                authenticationNotice = ""; sessionRecovery = nil
                restoreHomeCache()
            } else {
                sessionRecovery = nil
                authenticationNotice = persistence.state == .expired ? "Your Jellyfin session has expired. Sign in again." : ""
            }
        } catch {
            authenticationNotice = error.localizedDescription; sessionRecovery = .restore
        }
    }

    func retrySessionRecovery() {
        if sessionRecovery == .signOut { signOut() }
        else { restoreSavedSession(); if session != nil { scheduleHomeRefresh(); let owner = api.context; Task { guard api.owns(owner) else { return }; await loadLibraries() } } }
    }

    func signIn(server: String, username: String, password: String) async {
        guard !authLoading else { return }
        let attempt = UUID(); authenticationAttempt = attempt
        authLoading = true
        defer { if attempt == authenticationAttempt { authLoading = false } }
        do {
            let candidate = try await api.signIn(server: server, username: username, password: password)
            guard attempt == authenticationAttempt, !Task.isCancelled else { return }
            await api.finishRetirement()
            guard attempt == authenticationAttempt, !Task.isCancelled else { return }
            try persistence.save(candidate)
            stopPlayback(report: false)
            api.retire(); resetUserState(); session = nil; sessionGeneration = UUID()
            await api.finishRetirement()
            guard attempt == authenticationAttempt, !Task.isCancelled else { return }
            api.activate(candidate); session = candidate; sessionGeneration = UUID()
            authenticationNotice = ""; sessionRecovery = nil
            screen = .home
            await loadLibraries()
            guard attempt == authenticationAttempt else { return }
            await refreshHome()
        } catch {
            guard attempt == authenticationAttempt, !(error is CancellationError) else { return }
            authenticationNotice = error.localizedDescription
            if persistence.state == .persistenceFailure { sessionRecovery = .restore }
            errorMessage = error.localizedDescription
        }
    }

    func signOut() {
        authenticationAttempt = UUID()
        stopPlayback(report: false)
        api.retire()
        resetUserState()
        session = nil; sessionGeneration = UUID(); authLoading = false
        do { try persistence.signOut(); authenticationNotice = ""; sessionRecovery = nil }
        catch {
            authenticationNotice = "Sign-out needs attention: " + error.localizedDescription
            sessionRecovery = .signOut; errorMessage = authenticationNotice
        }
    }

    private func sessionRejected(_ owner: SessionContext) {
        guard api.owns(owner) else { return }
        authenticationAttempt = UUID()
        stopPlayback(report: false); api.retire(); resetUserState()
        session = nil; sessionGeneration = UUID(); authLoading = false
        do { try persistence.expire(); sessionRecovery = nil; authenticationNotice = "Your Jellyfin session has expired. Sign in again." }
        catch { authenticationNotice = error.localizedDescription; sessionRecovery = .signOut }
        errorMessage = authenticationNotice
    }

    private func resetUserState() {
        homeGeneration += 1
        searchTask?.cancel(); searchTask = nil
        peopleSearchTask?.cancel(); peopleSearchTask = nil
        peopleSearch = CatalogBucket()
        facetTask?.cancel(); facetTask = nil; searchFacets = []; facetsLoading = false
        recommendationTask?.cancel(); recommendationTask = nil; watchRecommendations = nil
        localTrailers = []
        detailTask?.cancel(); detailTask = nil
        mutationTasks.values.forEach { $0.cancel() }; mutationTasks = [:]
        catalogTasks.values.forEach { $0.cancel() }; catalogTasks = [:]; catalogGenerations = [:]
        homePhase = .idle; librariesPhase = .idle; detailPhase = .idle; seasonPhase = .idle; extrasPhase = .idle
        refreshStatus = ""; homeRowTotals = [:]; homeRowNext = [:]; homeRowLoading = []; homeRowErrors = [:]
        navigation = []; personCreditFocus = nil; personCreditCategories = [:]; scrollBookmarks = [:]; focusBookmarks = [:]; catalogOptions = [:]; catalogPageSizes = [:]
        catalogs = [:]; resume = []; continueListening = []; latestAudiobooks = []; latestAudiobookPhase = .idle; audiobookChapters = [:]; audiobookMetadata = [:]; audiobookDescriptions = [:]; nextUp = []; latestMovies = []; latestShows = []
        showingMediaStorageSettings = false; mediaStorageRules = MediaStorageRules()
        collections = []; heroItems = []; libraries = []; navigationLayout = NavigationLayout(); customizingNavigation = false; genres = [:]; favorites = [:]; played = [:]
        selectedItem = nil; selectedSeasonDetails = nil; selectedSeasonID = nil; seasons = []; episodes = []
        specialFeatures = []; showExtras = []; showExtrasPhase = .idle
        playingExtraID = nil; extraEndReported = false; extraWasWatched = false; extraPlaybackRevisions = [:]; extraResumeTicks = [:]
        detailRevision = UUID(); seasonRevision = UUID(); extrasRequests = [:]; focusedExtra = nil
        similarItems = []; collectionItems = []; staleDestinations = []; lastRefreshDate = nil
        searchTerm = ""; focusedCardItem = nil; focusedCardAnchor = nil; searchFocusPending = false
        heroIndex = 0; heroHovered = false; previewOpen = false; nextHeroRotation = Date().addingTimeInterval(7)
        detailsPreviousScreen = .home; playerPreviousScreen = .home; screen = .home
        qualityBitrate = nil; repeatOne = false; selectedAudioIndex = nil; selectedSubtitleIndex = nil; activeSubtitleIndex = nil; subtitleFiles = [:]
        startupStage = ""; startupDetail = ""; playbackInfoSeconds = nil; mediaResponseSeconds = nil; firstFrameSeconds = nil
        presentationStatus = ""; lastReportError = nil; hasReportedPlayback = false; errorMessage = nil
    }

    private func scheduleHomeRefresh() {
        let owner = api.context
        Task { guard api.owns(owner) else { return }; await refreshHome() }
    }

    private func restoreHomeCache() {
        resume = api.cachedPage("home-resume")?.items ?? []
        nextUp = api.cachedPage("home-next-up")?.items ?? []
        latestMovies = api.cachedPage("home-movies")?.items ?? []
        latestShows = api.cachedPage("home-shows")?.items ?? []
        collections = api.cachedPage("home-collections")?.items ?? []
        updateHero()
        if !resume.isEmpty || !latestMovies.isEmpty || !latestShows.isEmpty { homePhase = .loaded }
    }

    func loadLibraries() async {
        guard let owner = api.context, api.owns(owner) else { return }
        let revision = UUID()
        libraryRevision = revision
        librariesPhase = .loading
        do {
            let views: [LibraryView]
            do { views = try await api.libraryViews(owner: owner) }
            catch {
                guard api.owns(owner), isTransient(error) else { throw error }
                try await Task.sleep(nanoseconds: 2_000_000_000)
                guard api.owns(owner) else { return }
                views = try await api.libraryViews(owner: owner)
            }
            let result = await api.supportedLibraryViews(views, previouslyConfirmed: Set(audiobookLibraries.map(\.id)), owner: owner)
            guard api.owns(owner), libraryRevision == revision, !Task.isCancelled else { return }
            if let namespace = api.cacheNamespace,
               let data = AppEnvironment.current.preferences.data(forKey: "navigationLayout|" + namespace),
               let layout = try? JSONDecoder().decode(NavigationLayout.self, from: data) {
                navigationLayout = layout
            }
            if let namespace = api.cacheNamespace,
               let data = AppEnvironment.current.preferences.data(forKey: "mediaStorage|" + namespace),
               let rules = try? JSONDecoder().decode(MediaStorageRules.self, from: data),
               rules != mediaStorageRules {
                mediaStorageRules = rules
                storageRulesRevision += 1
            }
            libraries = result
            librariesPhase = result.isEmpty ? .empty : .loaded
            let availableIDs = Set(result.filter { $0.catalogKind != nil }.map(\.id))
            func removed(_ target: Screen) -> Bool {
                switch target {
                case .mergedPersonalLibraries: return mergedPersonalMembers.isEmpty
                case .facet(_, let id?): return !availableIDs.contains(id)
                case .library(let id), .libraryGenre(let id, _), .personalFolder(let id, _, _):
                    return !availableIDs.contains(id)
                default: return false
                }
            }
            if removed(navigationSection) {
                returnHomeAfterLibraryChange()
            } else {
                navigation.removeAll { removed($0.screen) }
                if removed(playerPreviousScreen) { playerPreviousScreen = .home }
            }
            for target in Array(catalogs.keys) where removed(target) {
                catalogTasks.removeValue(forKey: target)?.cancel()
                catalogGenerations[target] = nil
                catalogs[target] = nil
            }
            await refreshHome()
            await refreshContinueListening()
            await refreshLatestAudiobooks()
        } catch { if api.owns(owner), libraryRevision == revision, !Task.isCancelled { librariesPhase = .failed(error.localizedDescription) } }
    }

    private func homeResult(_ row: String, owner: SessionContext) async -> Result<PagedItems, Error> {
        do {
            guard api.owns(owner) else { throw CancellationError() }
            let movieLibrary = libraries.first { $0.kind.lowercased() == "movies" }?.id
            let showLibrary = libraries.first { $0.kind.lowercased() == "tvshows" }?.id
            switch row {
            case "resume": return .success(try await api.resumePage(start: 0, limit: 25, owner: owner))
            case "next": return .success(try await api.nextUpPage(start: 0, limit: 25, owner: owner))
            case "movies": return .success(try await api.catalog(kind: "Movie", start: 0, limit: 25, parentID: movieLibrary, owner: owner))
            case "shows": return .success(try await api.catalog(kind: "Series", start: 0, limit: 25, parentID: showLibrary, sort: "DateLastContentAdded", owner: owner))
            default: return .success(try await api.catalog(kind: "BoxSet", start: 0, limit: 20, owner: owner))
            }
        } catch { return .failure(error) }
    }

    var homeDisplayPhase: LoadPhase {
        let hasContent = [heroItems, resume, nextUp, latestMovies, latestShows, collections,
                          continueListening, latestAudiobooks].contains { !$0.isEmpty } || !libraryDestinations.isEmpty
        switch homePhase {
        case .loading where hasContent: return .loaded
        case .loaded where !hasContent:
            // Audiobook rows finish independently of the video rows.
            if librariesPhase == .idle || librariesPhase == .loading { return .loaded }
            if !audiobookLibraries.isEmpty {
                switch latestAudiobookPhase {
                case .idle, .loading: return .loading
                case .failed: return latestAudiobookPhase
                default: break
                }
            }
            return .empty
        default: return homePhase
        }
    }

    func refreshHome() async {
        guard let owner = api.context, api.owns(owner), homePhase != .loading else { return }
        homeGeneration += 1
        let generation = homeGeneration
        recommendationTask?.cancel()
        recommendationTask = Task {
            let row = try? await api.watchRecommendations(owner: owner)
            guard api.owns(owner), generation == homeGeneration, !Task.isCancelled else { return }
            watchRecommendations = row
        }
        facetTask?.cancel()
        facetsLoading = true
        facetTask = Task {
            let facets = try? await api.searchFacets(owner: owner)
            guard api.owns(owner), !Task.isCancelled else { return }
            searchFacets = facets ?? []
            facetsLoading = false
        }
        homePhase = .loading; refreshStatus = "Refreshing content…"
        async let r = homeResult("resume", owner: owner)
        async let n = homeResult("next", owner: owner)
        async let m = homeResult("movies", owner: owner)
        async let s = homeResult("shows", owner: owner)
        async let c = homeResult("collections", owner: owner)
        let results = await [("resume", r), ("next", n), ("movies", m), ("shows", s), ("collections", c)]
        guard generation == homeGeneration, api.owns(owner) else { return }
        var failures = 0
        for (row, result) in results {
            switch result {
            case .success(let page):
                homeRowErrors[row] = nil
                let items = mergeHome(row, page: page, key: "home-" + (row == "next" ? "next-up" : row), existing: [])
                switch row {
                case "resume": resume = items
                case "next": nextUp = items
                case "movies": latestMovies = items
                case "shows": latestShows = items
                default: collections = items
                }
            case .failure(let error): failures += 1; homeRowErrors[row] = error.localizedDescription
            }
        }
        homeRowLoading = []
        updateHero()
        if failures == 0 { lastRefreshDate = Date() }
        refreshStatus = failures == 0 ? "Content updated" : "\(failures) row\(failures == 1 ? "" : "s") could not refresh — Retry"
        homePhase = failures > 0 ? .failed(refreshStatus) : .loaded
    }

    private func mergeHome(_ row: String, page: PagedItems, key: String, existing: [MediaItem]) -> [MediaItem] {
        homeRowTotals[row] = page.total
        homeRowNext[row] = page.returned
        let items = uniqueItems(page.items)
        api.cacheSnapshot(items, key: key, total: page.total, returned: page.returned)
        return items
    }

    func loadHomeMore(_ row: String) {
        guard let owner = api.context, api.owns(owner) else { return }
        guard !homeRowLoading.contains(row), homeRowErrors[row] == nil,
              (homeRowNext[row] ?? 0) < (homeRowTotals[row] ?? 0) else { return }
        homeRowLoading.insert(row)
        let start = homeRowNext[row] ?? 0
        let generation = homeGeneration
        Task {
            guard api.owns(owner) else { return }
            do {
                let movieLibrary = libraries.first { $0.kind.lowercased() == "movies" }?.id
                let showLibrary = libraries.first { $0.kind.lowercased() == "tvshows" }?.id
                let page: PagedItems
                switch row {
                case "resume": page = try await api.resumePage(start: start, limit: 25, owner: owner)
                case "next": page = try await api.nextUpPage(start: start, limit: 25, owner: owner)
                case "movies": page = try await api.catalog(kind: "Movie", start: start, limit: 25, parentID: movieLibrary, owner: owner)
                case "shows": page = try await api.catalog(kind: "Series", start: start, limit: 25, parentID: showLibrary, sort: "DateLastContentAdded", owner: owner)
                case "collections": page = try await api.catalog(kind: "BoxSet", start: start, limit: 20, owner: owner)
                default: homeRowLoading.remove(row); return
                }
                guard generation == homeGeneration, api.owns(owner) else { return }
                homeRowNext[row] = start + page.returned
                homeRowTotals[row] = page.total
                func append(_ current: [MediaItem]) -> [MediaItem] {
                    return uniqueItems(current + page.items)
                }
                switch row {
                case "resume": resume = append(resume); api.cacheSnapshot(resume, key: "home-resume", total: homeRowTotals[row], returned: homeRowNext[row])
                case "next": nextUp = append(nextUp); api.cacheSnapshot(nextUp, key: "home-next-up", total: homeRowTotals[row], returned: homeRowNext[row])
                case "movies": latestMovies = append(latestMovies); api.cacheSnapshot(latestMovies, key: "home-movies", total: homeRowTotals[row], returned: homeRowNext[row])
                case "shows": latestShows = append(latestShows); api.cacheSnapshot(latestShows, key: "home-shows", total: homeRowTotals[row], returned: homeRowNext[row])
                case "collections": collections = append(collections); api.cacheSnapshot(collections, key: "home-collections", total: homeRowTotals[row], returned: homeRowNext[row])
                default: break
                }
            } catch { if generation == homeGeneration { homeRowErrors[row] = error.localizedDescription } }
            if generation == homeGeneration { homeRowLoading.remove(row) }
        }
    }

    func retryHomeMore(_ row: String) {
        if case .failed = homePhase { scheduleHomeRefresh() }
        else { homeRowErrors[row] = nil; loadHomeMore(row) }
    }

    private func refreshProgress() async {
        guard let owner = api.context, api.owns(owner) else { return }
        guard homePhase != .loading else { return }
        let generation = homeGeneration
        async let resumeRequest = api.resumePage(start: 0, limit: 25, owner: owner)
        async let nextRequest = api.nextUpPage(start: 0, limit: 25, owner: owner)
        if let result = try? await resumeRequest, generation == homeGeneration, api.owns(owner) { resume = mergeHome("resume", page: result, key: "home-resume", existing: resume) }
        if let result = try? await nextRequest, generation == homeGeneration, api.owns(owner) { nextUp = mergeHome("next", page: result, key: "home-next-up", existing: nextUp) }
    }

    private func updateHero() {
        let movies = latestMovies.filter { $0.kind == "Movie" && $0.backdropTag != nil }
        let shows = latestShows.filter { $0.kind == "Series" && $0.backdropTag != nil }
        var selected: [MediaItem] = []
        for index in 0..<max(movies.count, shows.count) {
            if index < movies.count { selected.append(movies[index]) }
            if index < shows.count { selected.append(shows[index]) }
            if selected.count >= 10 { break }
        }
        if selected.isEmpty { selected = (latestMovies + latestShows).filter { $0.isPlayable && $0.backdropTag != nil }.prefix(10).map { $0 } }
        heroItems = selected
        if heroIndex >= selected.count { heroIndex = 0 }
        prefetchHero()
    }

    func moveHero(_ delta: Int) {
        guard !heroItems.isEmpty else { return }
        heroIndex = (heroIndex + delta + heroItems.count) % heroItems.count
        nextHeroRotation = Date().addingTimeInterval(7)
        prefetchHero()
    }

    private func prefetchHero() {
        guard !heroItems.isEmpty, let owner = api.context, let namespace = api.cacheNamespace else { return }
        let next = heroItems[(heroIndex + 1) % heroItems.count]
        for (type, width) in [("Backdrop", 1920), ("Logo", 768)] {
            if let request = api.artworkRequest(item: next, type: type, width: width) {
                Task { _ = try? await ArtworkCache.shared.data(for: request, namespace: namespace, context: owner) }
            }
        }
    }

    func show(_ target: Screen) {
        if staleDestinations.remove(target) != nil { loadCatalog(target, reset:true, pageSize:catalogPageSizes[target] ?? 42) }
        if target != screen { rememberNavigation(); clearCardFocus() }
        screen = target
        if target == .home { scheduleHomeRefresh() }
    }

    func rememberAudiobookEdition(_ edition: AudiobookMetadata, itemID: String) {
        guard let owner = api.context, let namespace = api.cacheNamespace, api.owns(owner) else { return }
        audiobookMetadata[itemID] = edition
        guard let data = try? JSONEncoder().encode(edition) else { return }
        AppEnvironment.current.preferences.set(data, forKey: "audiobookEdition|\(namespace)|\(itemID)")
    }

    func resetAudiobookEdition(itemID: String) {
        guard let namespace = api.cacheNamespace else { return }
        audiobookMetadata.removeValue(forKey: itemID)
        AppEnvironment.current.preferences.removeObject(forKey: "audiobookEdition|\(namespace)|\(itemID)")
        AppEnvironment.current.preferences.removeObject(forKey: "audiobookCover|\(namespace)|\(itemID)")
    }

    func selectAudiobookCover(_ enabled: Bool, itemID: String) {
        guard let namespace = api.cacheNamespace else { return }
        AppEnvironment.current.preferences.set(enabled, forKey: "audiobookCover|\(namespace)|\(itemID)")
        audiobookRevision += 1
    }

    func audiobookCover(_ item: MediaItem) -> URL? {
        guard item.isAudiobook, let namespace = api.cacheNamespace,
              AppEnvironment.current.preferences.bool(forKey: "audiobookCover|\(namespace)|\(item.id)") else { return nil }
        return AudiobookMetadata.approvedCover(audiobookMetadata[item.id]?.image)
    }

    func restoreAudiobookEdition(itemID: String) {
        guard audiobookMetadata[itemID] == nil, let namespace = api.cacheNamespace,
              let data = AppEnvironment.current.preferences.data(forKey: "audiobookEdition|\(namespace)|\(itemID)") else { return }
        audiobookMetadata[itemID] = try? JSONDecoder().decode(AudiobookMetadata.self, from: data)
    }

    private func refreshLatestAudiobooks() async {
        guard let owner = api.context, api.owns(owner), latestAudiobookPhase != .loading else { return }
        guard !audiobookLibraries.isEmpty else {
            latestAudiobooks = []
            latestAudiobookPhase = .idle
            return
        }
        latestAudiobookPhase = .loading
        do {
            let books = try await api.catalog(kind: "AudioBook", start: 0, limit: 16, owner: owner)
            guard api.owns(owner) else { return }
            latestAudiobooks = uniqueItems(books.items.filter(\.isAudiobook), includeAudiobooks: true)
            latestAudiobookPhase = .loaded
        } catch {
            guard api.owns(owner) else { return }
            latestAudiobookPhase = .failed("Audiobooks could not refresh.")
        }
    }

    func refreshContinueListening() async {
        guard let owner = api.context, api.owns(owner), !audiobookLibraries.isEmpty else { return }
        guard let items = try? await api.audiobookResume(owner: owner),
              api.owns(owner), !Task.isCancelled else { return }
        continueListening = uniqueItems(items.filter { $0.isAudiobook && $0.resumeTicks > 0 && !$0.isPlayed },
                                        includeAudiobooks: true)
    }

    func refreshContent() {
        staleDestinations.formUnion(catalogs.keys)
        if screen != .home { refreshVisible(); staleDestinations.remove(screen) }
        Task { await loadLibraries() }
    }
    func refreshVisible() {
        if screen == .home { scheduleHomeRefresh() }
        else if screen == .details, let item = selectedItem { openDetails(item, preservePrevious: true) }
        else if case .person = screen { personRefreshGeneration += 1 }
        else if screen == .search { updateSearch(searchTerm) }
        else if screen != .player && screen != .mergedPersonalLibraries { loadCatalog(screen, reset: true, pageSize: catalogPageSizes[screen] ?? 42) }
    }

    func loadCatalog(_ target: Screen, reset: Bool, pageSize: Int) {
        guard let owner = api.context, api.owns(owner) else { return }
        if !reset && (catalogs[target]?.loadingMore == true || catalogs[target]?.hasMore == false) { return }
        if reset { catalogTasks[target]?.cancel() }
        let size = max(12, min(60, pageSize))
        catalogPageSizes[target] = size
        let start = reset ? 0 : (catalogs[target]?.nextIndex ?? 0)
        var bucket = catalogs[target] ?? CatalogBucket()
        if reset {
            if bucket.items.isEmpty {
                let key = catalogKey(target, start: 0, limit: size)
                if let key, let cached = api.cachedPage(key) { bucket.append(cached, reset: true) }
            }
            bucket.phase = .loading
        } else { bucket.loadingMore = true; bucket.moreError = nil }
        catalogs[target] = bucket
        let requestID = UUID(); catalogGenerations[target] = requestID
        catalogTasks[target] = Task {
            guard api.owns(owner), catalogGenerations[target] == requestID else { return }
            do {
                let page = try await fetchCatalog(target, start: start, limit: size, owner: owner)
                guard api.owns(owner), catalogGenerations[target] == requestID, !Task.isCancelled else { return }
                var updated = catalogs[target] ?? CatalogBucket()
                if reset {
                    // Re-fetch the previously loaded range in server order, keeping cached UI visible.
                    var items = page.items
                    var returned = page.returned
                    let wanted = isAudiobookCatalog(target) ? page.total : min(updated.nextIndex, page.total)
                    while returned < wanted {
                        let more = try await fetchCatalog(target, start: returned, limit: size, owner: owner)
                        try Task.checkCancellation()
                        guard api.owns(owner), catalogGenerations[target] == requestID else { return }
                        if more.returned == 0 {
                            if isAudiobookCatalog(target) && returned < more.total { throw APIError.malformedResponse }
                            break
                        }
                        returned += more.returned; items += more.items
                    }
                    let displayItems = library(for: target)?.isPersonalMedia == true ? items : uniqueItems(items, includeAudiobooks: true)
                    updated.append(PagedItems(items: displayItems, total: page.total, returned: returned), reset: true)
                } else { updated.append(page, reset: false) }
                catalogs[target] = updated
                if reset { await loadGenres(for: target) }
            } catch {
                guard api.owns(owner), catalogGenerations[target] == requestID, !Task.isCancelled else { return }
                var updated = catalogs[target] ?? CatalogBucket()
                if reset { updated.phase = .failed(error.localizedDescription) }
                else { updated.loadingMore = false; updated.moreError = error.localizedDescription }
                catalogs[target] = updated
            }
        }
    }

    private func catalogKey(_ target: Screen, start: Int, limit: Int) -> String? {
        let movieLibrary = libraries.first { $0.kind.lowercased() == "movies" }?.id
        let showLibrary = libraries.first { $0.kind.lowercased() == "tvshows" }?.id
        switch target {
        case .collections: return api.catalogCacheKey(kind: "BoxSet", start: start, limit: limit, sort: "SortName")
        case .library, .libraryGenre, .personalFolder:
            guard let query = libraryQuery(target) else { return nil }
            return api.catalogCacheKey(kind: query.kind, start: start, limit: limit, parentID: query.parent, genre: query.genre, sort: query.sort.field, sortOrder: query.sort.direction, recursive: query.recursive)
        case .audiobooks: return api.catalogCacheKey(kind: "AudioBook", start: start, limit: limit, sort: audiobookSort.field, sortOrder: audiobookSort.direction)
        case .movies: return api.catalogCacheKey(kind: "Movie", start: start, limit: limit, parentID: movieLibrary, genre: catalogOptions[target]?.genre, sort: (catalogOptions[target]?.sort ?? .recent).field, sortOrder: (catalogOptions[target]?.sort ?? .recent).direction)
        case .shows: return api.catalogCacheKey(kind: "Series", start: start, limit: limit, parentID: showLibrary, genre: catalogOptions[target]?.genre, sort: (catalogOptions[target]?.sort ?? .recent).field, sortOrder: (catalogOptions[target]?.sort ?? .recent).direction)
        case .originals: return api.catalogCacheKey(kind: "Movie,Series", start: start, limit: limit, tag: "pakistan")
        case .originalsGenre(let name): return api.catalogCacheKey(kind: "Movie,Series", start: start, limit: limit, genre: name, tag: "pakistan", sort: "SortName")
        case .facet: return nil
        case .search: return api.catalogCacheKey(kind: "Movie,Series,Episode,AudioBook", start: start, limit: limit, search: searchTerm.trimmingCharacters(in: .whitespacesAndNewlines), sort: "SortName")
        case .genre(let kind, let name): return api.catalogCacheKey(kind: kind, start: start, limit: limit, parentID: kind == "Movie" ? movieLibrary : showLibrary, genre: name, sort: "SortName")
        default: return nil
        }
    }

    private func fetchCatalog(_ target: Screen, start: Int, limit: Int, owner: SessionContext) async throws -> PagedItems {
        let movieLibrary = libraries.first { $0.kind.lowercased() == "movies" }?.id
        let showLibrary = libraries.first { $0.kind.lowercased() == "tvshows" }?.id
        switch target {
        case .collections: return try await api.catalog(kind: "BoxSet", start: start, limit: limit, sort: "SortName", owner: owner)
        case .library, .libraryGenre, .personalFolder:
            guard let query = libraryQuery(target) else { throw APIError.malformedResponse }
            return try await api.catalog(kind: query.kind, start: start, limit: limit, parentID: query.parent, genre: query.genre, sort: query.sort.field, sortOrder: query.sort.direction, recursive: query.recursive, owner: owner)
        case .audiobooks: return try await api.catalog(kind: "AudioBook", start: start, limit: limit, sort: audiobookSort.field, sortOrder: audiobookSort.direction, owner: owner)
        case .movies: return try await api.catalog(kind: "Movie", start: start, limit: limit, parentID: movieLibrary, genre: catalogOptions[target]?.genre, sort: (catalogOptions[target]?.sort ?? .recent).field, sortOrder: (catalogOptions[target]?.sort ?? .recent).direction, owner: owner)
        case .shows: return try await api.catalog(kind: "Series", start: start, limit: limit, parentID: showLibrary, genre: catalogOptions[target]?.genre, sort: (catalogOptions[target]?.sort ?? .recent).field, sortOrder: (catalogOptions[target]?.sort ?? .recent).direction, owner: owner)
        case .originals: return try await api.catalog(kind: "Movie,Series", start: start, limit: limit, tag: "pakistan", owner: owner)
        case .originalsGenre(let name): return try await api.catalog(kind: "Movie,Series", start: start, limit: limit, genre: name, tag: "pakistan", sort: "SortName", owner: owner)
        case .facet(let facet, let id):
            return try await api.catalog(kind: facetItemTypes(id), start: start, limit: limit, parentID: id, genre: facet.genre, tag: facet.tag, sort: "SortName", owner: owner)
        case .search: return try await api.catalog(kind: "Movie,Series,Episode,AudioBook", start: start, limit: limit, search: searchTerm.trimmingCharacters(in: .whitespacesAndNewlines), sort: "SortName", owner: owner)
        case .genre(let kind, let name): return try await api.catalog(kind: kind, start: start, limit: limit, parentID: kind == "Movie" ? movieLibrary : showLibrary, genre: name, sort: "SortName", owner: owner)
        default: throw APIError.malformedResponse
        }
    }

    private func facetItemTypes(_ libraryID: String?) -> String {
        guard let libraryID, let library = libraries.first(where: { $0.id == libraryID }) else { return SearchFacet.itemTypes }
        return library.catalogKind == "Series" ? "Series,Episode" : library.catalogKind ?? SearchFacet.itemTypes
    }

    var matchingFacets: [SearchFacet] {
        let query = searchTerm.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        return Array(searchFacets.filter { $0.name.localizedStandardContains(query) }.sorted {
            let firstExact = $0.name.caseInsensitiveCompare(query) == .orderedSame
            let secondExact = $1.name.caseInsensitiveCompare(query) == .orderedSame
            if firstExact != secondExact { return firstExact }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }.prefix(24))
    }

    private func libraryQuery(_ target: Screen) -> (kind: String, parent: String, sort: CatalogSort, genre: String?, recursive: Bool)? {
        guard let library = library(for: target), let kind = library.catalogKind else { return nil }
        let parent: String
        if case .personalFolder(_, let folderID, _) = target { parent = folderID }
        else { parent = library.id }
        if case .libraryGenre(_, let name) = target { return (kind, parent, .title, name, true) }
        let sort = library.isAudiobookLibrary ? audiobookSort : catalogOptions[target]?.sort ?? (library.isPersonalMedia ? .title : .recent)
        return (kind, parent, sort, catalogOptions[target]?.genre, !library.isPersonalMedia)
    }

    private func loadGenres(for target: Screen) async {
        guard let owner = api.context, api.owns(owner) else { return }
        let kind: String
        if target == .originals {
            if let page = try? await api.catalog(kind: "Movie,Series", start: 0, limit: 100, tag: "pakistan", owner: owner) {
                guard api.owns(owner), !Task.isCancelled else { return }
                genres[target] = Array(Set(page.items.flatMap(\.genres))).sorted()
            }
            return
        }
        let parent: String?
        switch target {
        case .movies, .shows:
            kind = target == .movies ? "Movie" : "Series"
            parent = libraries.first { $0.catalogKind == kind }?.id
        case .library:
            guard let library = library(for: target), let type = library.catalogKind,
                  ["Movie", "Series"].contains(type) else { return }
            kind = type
            parent = library.id
        default: return
        }
        if let names = try? await api.genres(kind: kind, parentID: parent, owner: owner) {
            guard api.owns(owner), !Task.isCancelled else { return }
            genres[target] = names
        }
    }

    func updateSearch(_ term: String) {
        scrollBookmarks["search"] = .zero
        searchTerm = term
        searchTask?.cancel()
        peopleSearchTask?.cancel()
        catalogTasks[.search]?.cancel()
        catalogGenerations[.search] = UUID()

        let hasQuery = !term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        var bucket = CatalogBucket()
        if hasQuery { bucket.phase = .loading }
        catalogs[.search] = bucket
        peopleSearch = bucket

        guard hasQuery, let owner = api.context else { return }
        searchTask = Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard api.owns(owner), !Task.isCancelled else { return }
            loadCatalog(.search, reset: true, pageSize: catalogPageSizes[.search] ?? 42)
            loadPeopleSearch()
        }
    }

    func loadPeopleSearch() {
        let query = searchTerm.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, let owner = api.context else { return }
        peopleSearchTask?.cancel()
        peopleSearch.phase = .loading
        peopleSearchTask = Task {
            do {
                let page = try await api.searchPeople(query, owner: owner)
                guard api.owns(owner), !Task.isCancelled else { return }
                peopleSearch.append(page, reset: true)
            } catch {
                guard api.owns(owner), !Task.isCancelled else { return }
                peopleSearch.phase = .failed("People search is unavailable.")
            }
        }
    }

    func openGenre(kind: String, name: String) { rememberNavigation(); screen = kind == "Original" ? .originalsGenre(name) : .genre(kind, name) }

    func openExtrasGrid(_ grid: ExtrasGrid) {
        rememberNavigation()
        clearCardFocus()
        screen = .extrasGrid(grid)
    }

    func clearCardFocus() {
        focusedExtra = nil; focusedCardItem = nil; focusedCardAnchor = nil
    }

    func openDetails(_ item: MediaItem, preservePrevious: Bool = false,
                     restoreSeasonID: String? = nil, restoring: Bool = false) {
        if item.extraType != nil { playExtra(item); return }
        guard let owner = api.context, api.owns(owner) else { return }
        if !preservePrevious { rememberNavigation(); detailsPreviousScreen = screen }
        detailTask?.cancel()
        let sameItem = preservePrevious && !restoring && selectedItem?.id == item.id
        if !sameItem { clearCardFocus() }
        detailRevision = UUID()
        let revision = detailRevision
        if !sameItem { localTrailers = [] }
        selectedItem = api.cachedItem(item.id) ?? item
        if item.isAudiobook { restoreAudiobookEdition(itemID: item.id) }
        if !sameItem {
            seasons = api.cachedPage("detail-seasons|\(item.id)")?.items ?? []
            selectedSeasonID = restoreSeasonID ?? seasons.first?.id
            selectedSeasonDetails = seasons.first { $0.id == selectedSeasonID }.map { api.cachedItem($0.id) ?? $0 }
            showExtras = item.kind == "Series" ? api.cachedPage("detail-extras|\(item.id)")?.items ?? [] : []
            showExtrasPhase = .idle
            episodes = selectedSeasonID.flatMap { api.cachedPage("detail-episodes|\($0)")?.items } ?? []
            let extrasOwnerID = item.kind == "Series" ? selectedSeasonID : item.id
            specialFeatures = extrasOwnerID.flatMap { api.cachedPage("detail-extras|\($0)")?.items } ?? []
            similarItems = api.cachedPage("detail-similar|\(item.id)")?.items ?? []
            collectionItems = collectionReleaseOrder(api.cachedPage("detail-collection|\(item.id)")?.items ?? [])
        }
        detailPhase = .loading
        seasonPhase = .idle; extrasPhase = .loading
        screen = .details
        detailTask = Task {
            guard api.owns(owner) else { return }
            do {
                let full = try await api.details(item.id, owner: owner)
                guard api.owns(owner), !Task.isCancelled else { return }
                selectedItem = full
                api.cacheItem(full)
                favorites[full.id] = full.isFavorite
                played[full.id] = full.isPlayed
                if full.isAudiobook { restoreAudiobookFileMetadata(full); detailPhase = .loaded; return }
                async let trailers: [MediaItem] = (["Movie", "Series"].contains(full.kind)
                    ? (try? await api.localTrailers(for: full.id, owner: owner)) ?? [] : [])
                if full.kind == "Series" {
                    async let seriesExtras: Void = loadExtras(for: full.id, showWide: true, owner: owner, revision: revision)
                    let result = try await api.seasons(full.id, owner: owner)
                    guard api.owns(owner), !Task.isCancelled else { return }
                    seasons = result
                    api.cacheSnapshot(seasons, key: "detail-seasons|\(full.id)")
                    if let first = seasons.first(where: { $0.id == selectedSeasonID }) ?? seasons.first { await showEpisodes(first) }
                    await seriesExtras
                } else if full.kind == "BoxSet" {
                    let result = try await api.collectionTitles(full.id, owner: owner)
                    guard api.owns(owner), !Task.isCancelled else { return }
                    collectionItems = result
                    api.cacheSnapshot(collectionItems, key: "detail-collection|\(full.id)")
                } else {
                    await loadExtras(for: full.id, owner: owner, revision: revision)
                }
                guard api.owns(owner), !Task.isCancelled else { return }
                let similar = (try? await api.similar(full.id, owner: owner)) ?? []
                guard api.owns(owner), !Task.isCancelled else { return }
                let loadedTrailers = await trailers
                guard api.owns(owner), !Task.isCancelled, detailRevision == revision else { return }
                localTrailers = loadedTrailers
                similarItems = similar
                api.cacheSnapshot(similarItems, key: "detail-similar|\(full.id)")
                detailPhase = .loaded
            } catch {
                if api.owns(owner), !Task.isCancelled { detailPhase = .failed(error.localizedDescription) }
            }
        }
    }

    private func loadExtras(for id: String, showWide: Bool = false, season: Bool = false,
                            owner: SessionContext, revision: UUID, seasonRequest: UUID? = nil) async {
        func current() -> Bool {
            api.owns(owner) && !Task.isCancelled && detailRevision == revision &&
                (season ? selectedSeasonID == id && seasonRevision == seasonRequest : selectedItem?.id == id)
        }
        guard current() else { return }
        let request = UUID()
        extrasRequests[id] = request
        if showWide { showExtrasPhase = .loading } else { extrasPhase = .loading }
        do {
            let items = try await api.specialFeatures(id, owner: owner)
            guard current(), extrasRequests[id] == request else { return }
            api.cacheSnapshot(items, key: "detail-extras|\(id)")
            let phase: LoadPhase = items.isEmpty ? .empty : .loaded
            if showWide { showExtras = items; showExtrasPhase = phase }
            else { specialFeatures = items; extrasPhase = phase }
        } catch {
            guard current(), extrasRequests[id] == request else { return }
            if showWide { showExtrasPhase = .failed(error.localizedDescription) }
            else { extrasPhase = .failed(error.localizedDescription) }
        }
    }

    func retryExtras(showWide: Bool) {
        guard let owner = api.context, let item = selectedItem else { return }
        let season = item.kind == "Series" && !showWide
        guard let id = season ? selectedSeasonID : item.id else { return }
        let revision = detailRevision
        let seasonRequest = seasonRevision
        Task { await loadExtras(for: id, showWide: showWide, season: season, owner: owner,
                                revision: revision, seasonRequest: seasonRequest) }
    }

    func showEpisodes(_ season: MediaItem) async {
        guard let owner = api.context, api.owns(owner) else { return }
        let revision = detailRevision
        seasonRevision = UUID()
        let request = seasonRevision
        if selectedSeasonID != season.id { clearCardFocus() }
        selectedSeasonID = season.id
        selectedSeasonDetails = api.cachedItem(season.id) ?? season
        seasonPhase = .loading; extrasPhase = .loading
        episodes = api.cachedPage("detail-episodes|\(season.id)")?.items ?? []
        specialFeatures = api.cachedPage("detail-extras|\(season.id)")?.items ?? []
        guard let series = season.seriesID ?? selectedItem?.id else { return }
        func current() -> Bool {
            api.owns(owner) && !Task.isCancelled && detailRevision == revision && seasonRevision == request
        }
        async let seasonRequest = api.details(season.id, owner: owner)
        async let episodesRequest = api.episodes(series, seasonID: season.id, owner: owner)
        async let extrasRequest: Void = loadExtras(for: season.id, season: true, owner: owner, revision: revision, seasonRequest: request)
        do {
            let result = try await episodesRequest
            guard current() else { return }
            episodes = result; api.cacheSnapshot(result, key: "detail-episodes|\(season.id)")
            seasonPhase = result.isEmpty ? .empty : .loaded
        } catch { if current() { seasonPhase = .failed(error.localizedDescription) } }
        if let full = try? await seasonRequest, current() {
            selectedSeasonDetails = full; api.cacheItem(full)
        }
        await extrasRequest
    }

    func toggleFavorite(_ item: MediaItem) {
        guard item.extraType == nil else { return }
        guard let owner = api.context, api.owns(owner) else { return }
        let next = !(favorites[item.id] ?? item.isFavorite)
        favorites[item.id] = next
        let operation = UUID()
        mutationTasks[operation] = Task {
            defer { if api.owns(owner) { mutationTasks[operation] = nil } }
            guard api.owns(owner) else { return }
            do { try await api.setFavorite(next, itemID: item.id, owner: owner) }
            catch { guard api.owns(owner), !Task.isCancelled else { return }; favorites[item.id] = !next; errorMessage = error.localizedDescription }
        }
    }

    func togglePlayed(_ item: MediaItem) {
        guard let owner = api.context, api.owns(owner) else { return }
        let next = !(played[item.id] ?? item.isPlayed)
        extraPlaybackRevisions.removeValue(forKey: item.id)
        played[item.id] = next
        let operation = UUID()
        mutationTasks[operation] = Task {
            defer { if api.owns(owner) { mutationTasks[operation] = nil } }
            guard api.owns(owner) else { return }
            do { try await api.setPlayed(next, itemID: item.id, owner: owner); guard api.owns(owner), !Task.isCancelled else { return }; await refreshHome() }
            catch { guard api.owns(owner), !Task.isCancelled else { return }; played[item.id] = !next; errorMessage = error.localizedDescription }
        }
    }

#if PAKFLIX_GATEWAY_TEST && PAKFLIX_SECURE_MEDIA_GATEWAY
    func activateSyntheticSession(_ value: Session) {
        stopPlayback(report:false); api.activate(value); session=api.session
    }
#endif
    func playExtra(_ item: MediaItem) {
        guard item.isPlayable else { return }
        let ticks = extraResumeTicks[item.id] ?? item.resumeTicks
        play(item, startSeconds: Double(ticks) / 10_000_000, asExtra: true)
    }

    func play(_ item: MediaItem, startSeconds: Double? = nil, asExtra: Bool = false) {
        if item.isAudiobook { updateAudiobookEffects() }
        guard let owner = api.context, api.owns(owner) else { return }
        guard VideoContentPolicy.permits(item) || item.isAudiobook else { return }
        if item.isAudiobook { restoreAudiobookEdition(itemID: item.id) }
        if let active = currentChoice, active.item.isAudiobook, active.item.id == item.id,
           startSeconds == nil, !player.endedNormally, player.error.isEmpty {
            reopenAudiobook()
            return
        }
        if currentChoice?.item.isAudiobook == true || (screen == .player && item.isAudiobook) { stopPlayback() }
        audiobookState = AudiobookSessionState()
        let isExtra = asExtra || item.extraType != nil || (screen == .player && playingExtraID == item.id)
        playingExtraID = isExtra ? item.id : nil
        extraEndReported = false
        extraWasWatched = isExtra && (played[item.id] ?? item.isPlayed)
        if isExtra {
            extraPlaybackRevisions[item.id] = UUID()
            if extraWasWatched { played[item.id] = true }
        }
        clearCardFocus()
#if PAKFLIX_SECURE_MEDIA_GATEWAY
        mediaSwitchID = UUID(); mediaSwitchInFlight = false; mediaSwitchTask?.cancel(); player.stop()
#endif
        playbackTask?.cancel(); presentationTask?.cancel(); presentationStatus = ""
        retireSubtitleAttachment()
        playbackGeneration += 1
        let generation = playbackGeneration
        requestedItem = item
        hasReportedPlayback = false
        selectedAudioIndex = nil; selectedSubtitleIndex = nil; activeSubtitleIndex = nil; subtitleFiles = [:]; subtitleStatus = ""; subtitleLoading = false; subtitleTask?.cancel(); subtitleGeneration += 1
        if screen != .player { playerPreviousScreen = screen }
        screen = .player
        playbackLoading = true; showPreparation = false
        startupStage = "Getting playback info"; startupDetail = ""
        playbackInfoSeconds = nil; mediaResponseSeconds = nil; firstFrameSeconds = nil
        segments = []; nextEpisode = nil
        skippedSegmentID = nil
        preparationTask?.cancel()
        preparationTask = Task {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            if !Task.isCancelled && playbackLoading { showPreparation = true }
        }
        playbackTask = Task {
            guard api.owns(owner) else { return }
            do {
                var playable = item
                if item.kind == "Series" {
                    let all = try await api.episodes(item.id, owner: owner)
                    playable = resume.first { $0.seriesID == item.id } ?? nextUp.first { $0.seriesID == item.id } ?? all.first { !$0.isPlayed } ?? all.first ?? item
                }
                if item.kind == "Season" { playable = try await api.episodes(item.seriesID ?? item.id, seasonID: item.id, owner: owner).first ?? item }
                try Task.checkCancellation()
                guard api.owns(owner), generation == playbackGeneration else { return }
                if !playable.isPlayable { throw APIError.noPlayableSource }
                var choice: PlaybackChoice?
                let infoStarted = Date()
                let infoDeadline = Date().addingTimeInterval(60)
                for attempt in 0..<2 {
                    do { choice = try await api.playback(for: playable, maxBitrate: playable.isAudiobook ? nil : qualityBitrate, timeout: max(1, infoDeadline.timeIntervalSinceNow), owner: owner); break }
                    catch {
                        if attempt == 1 || !isTransient(error) || infoDeadline.timeIntervalSinceNow < 3 { throw error }
                        startupDetail = "Server is preparing the title. Retrying…"
                        try await Task.sleep(nanoseconds: 2_000_000_000)
                    }
                }
                // Negotiate bitmap burn-in before loading the rendition, rather
                // than changing the preference after its pixels are committed.
                if let initial = choice, !playable.isAudiobook, initial.method == "Transcode" {
                    let preferred = preferredEnglishSubtitle(initial.source.streams) ?? -1
                    if initial.source.defaultSubtitleIndex != preferred {
                        choice = try await api.playback(for: playable, maxBitrate: qualityBitrate, subtitleIndex: preferred, timeout: max(1, infoDeadline.timeIntervalSinceNow), owner: owner)
                    }
                }
                guard let choice else { throw APIError.noPlayableSource }
                guard api.owns(owner), generation == playbackGeneration else { return }
                playbackInfoSeconds = Date().timeIntervalSince(infoStarted)
                try Task.checkCancellation()
                guard api.owns(owner), generation == playbackGeneration else { return }
                if playable.isAudiobook {
                    _ = await audiobookReportTail?.value
                    guard api.owns(owner), generation == playbackGeneration, !Task.isCancelled else { return }
                    if let fresh = try? await api.details(playable.id, owner: owner) { playable = fresh }
                    guard api.owns(owner), generation == playbackGeneration, !Task.isCancelled else { return }
                }
                audiobookState.baselineTicks = playable.resumeTicks
                let start = startSeconds ?? (playable.isAudiobook ? audiobookStart(PlaybackChoice(
                    item: playable, source: choice.source, url: choice.url, method: choice.method,
                    audioIndex: choice.audioIndex, playSessionID: choice.playSessionID))
                    : Double(playable.resumeTicks) / 10_000_000)
                let cached = playable.isAudiobook ? playable : api.cachedItem(choice.item.id) ?? choice.item
                currentChoice = PlaybackChoice(item:cached,source:choice.source,url:choice.url,method:choice.method,audioIndex:choice.audioIndex,playSessionID:choice.playSessionID,subtitleIndex:choice.subtitleIndex)
                presentationTask = Task {
                    do {
                        let full = try await api.details(choice.item.id, owner: owner)
                        guard api.owns(owner), !Task.isCancelled, generation == playbackGeneration, currentChoice?.item.id == full.id else { return }
                        api.cacheItem(full)
                        currentChoice = PlaybackChoice(item:full,source:choice.source,url:choice.url,method:choice.method,audioIndex:choice.audioIndex,playSessionID:choice.playSessionID,subtitleIndex:choice.subtitleIndex)
                        presentationStatus = full.isAudiobook ? "Loaded book metadata" : "Loaded chapters and preview metadata"
                    } catch {
                        if api.owns(owner) && !Task.isCancelled && generation == playbackGeneration { presentationStatus = "Preview metadata: " + error.localizedDescription }
                    }
                }
                startupStage = "Waiting for first media response"
                let mediaStarted = Date()
                let mediaDeadline = Date().addingTimeInterval(60)
                if choice.method == "Direct Play" {
                    for attempt in 0..<2 {
                        do { try await api.firstMediaByte(choice.url, timeout: max(1, mediaDeadline.timeIntervalSinceNow), owner: owner); break }
                        catch {
                            if attempt == 1 || !isTransient(error) || mediaDeadline.timeIntervalSinceNow < 3 { throw error }
                            startupDetail = "The server is fetching media. Retrying…"
                            try await Task.sleep(nanoseconds: 2_000_000_000)
                        }
                    }
                    guard api.owns(owner), generation == playbackGeneration else { return }
                    mediaResponseSeconds = Date().timeIntervalSince(mediaStarted)
                }
                guard api.owns(owner), generation == playbackGeneration else { return }
                startupStage = playable.isAudiobook ? "Waiting for audio" : "Waiting for first frame"
                try await player.load(choice, owner: owner, start: start)
                if playable.isAudiobook {
                    let audioDeadline = mediaStarted.addingTimeInterval(120)
                    if player.usesNativeAudiobook {
                        do { try await waitForPlaybackStart(deadline: min(audioDeadline, Date().addingTimeInterval(25))) }
                        catch {
                            try Task.checkCancellation()
                            guard api.owns(owner), generation == playbackGeneration else { return }
                            startupDetail = "Trying the alternate audio player…"
                            try await player.load(choice, owner: owner, start: start, preferNativeAudiobook: false)
                            try await waitForPlaybackStart(deadline: audioDeadline, trackAudiobookProgress: true)
                        }
                    } else {
                        try await waitForPlaybackStart(deadline: audioDeadline, trackAudiobookProgress: true)
                    }
                } else {
                    for attempt in 0..<2 {
                        do { try await waitForPlaybackStart(deadline: mediaDeadline); break }
                        catch {
                            if attempt == 1 || !isTransient(error) || mediaDeadline.timeIntervalSinceNow < 3 { throw error }
                            startupDetail = "The server is fetching media. Retrying…"
                            try await player.load(choice, owner: owner, start: start)
                        }
                    }
                }
                try Task.checkCancellation()
                guard api.owns(owner), generation == playbackGeneration else { return }
                if mediaResponseSeconds == nil { mediaResponseSeconds = Date().timeIntervalSince(mediaStarted) }
                firstFrameSeconds = Date().timeIntervalSince(mediaStarted)
                if playable.isAudiobook, !player.embeddedChapters.isEmpty {
                    audiobookChapters[playable.id] = player.embeddedChapters
                }
                if playable.isAudiobook, let description = player.embeddedAudiobookDescription {
                    audiobookDescriptions[playable.id] = description
                }
                if playable.isAudiobook {
                    restoreAudiobookSpeed(playable.id)
                    saveAudiobookFileMetadata(currentChoice ?? choice)
                    recordAudiobookHistory(playable.id, started: true)
                }
                startupStage = playable.isAudiobook ? "Listening" : "Playing"
                playbackLoading = false; showPreparation = false
                if !playable.isAudiobook { selectSubtitleStream(preferredEnglishSubtitle(choice.source.streams)) }
                let reportError = await reportPlayback("start", choice: choice, ticks: Int64(start * 10_000_000), owner: owner)
                guard api.owns(owner), generation == playbackGeneration else { return }
                lastReportError = reportError; hasReportedPlayback = true
                startScrobbling(choice)
                if playable.isAudiobook { return }
                let result = (try? await api.mediaSegments(playable.id, owner: owner)) ?? []
                guard api.owns(owner), generation == playbackGeneration else { return }
                segments = result
                if let series = playable.seriesID {
                    let all = (try? await api.episodes(series, owner: owner)) ?? []
                    guard api.owns(owner), generation == playbackGeneration else { return }
                    if let index = all.firstIndex(where: { $0.id == playable.id }), index + 1 < all.count {
                        nextEpisode = all[index + 1]
                    }
                }
            } catch {
                if api.owns(owner) && generation == playbackGeneration && !(error is CancellationError) {
                    startupDetail = "\(startupStage): \(error.localizedDescription)"
                    errorMessage = startupDetail
                    stopPlayback()
                    if screen == .player { screen = playerPreviousScreen }
                }
            }
            if api.owns(owner), generation == playbackGeneration { playbackLoading = false; showPreparation = false }
        }
    }

    private func isTransient(_ error: Error) -> Bool {
        if case APIError.server(let code) = error { return [502, 503, 504].contains(code) }
        if let url = error as? URLError { return [.timedOut, .cannotConnectToHost, .networkConnectionLost, .notConnectedToInternet].contains(url.code) }
        let description = error.localizedDescription.lowercased()
        return ["timeout", "network", "loading failed", "failed to open", "connection reset"].contains { description.contains($0) }
    }

    private func waitForPlaybackStart(deadline: Date = Date().addingTimeInterval(60),
                                      trackAudiobookProgress: Bool = false) async throws {
#if PAKFLIX_SECURE_MEDIA_GATEWAY
        var received: UInt64 = 0
        var lastProgress = Date()
        var nextSample = lastProgress
#endif
        while deadline.timeIntervalSinceNow > 0 {
            try Task.checkCancellation()
            if player.playbackStarted { return }
            if !player.error.isEmpty { throw NSError(domain: "PAKFLIX", code: 1, userInfo: [NSLocalizedDescriptionKey: player.error]) }
#if PAKFLIX_SECURE_MEDIA_GATEWAY
            if trackAudiobookProgress, Date() >= nextSample {
                nextSample = Date().addingTimeInterval(1)
                if let stats = await player.delivery.current?.diagnostics(), stats.bytes > received {
                    received = stats.bytes
                    lastProgress = Date()
                }
                if Date().timeIntervalSince(lastProgress) >= 60 { break }
            }
#endif
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw NSError(domain: "PAKFLIX", code: 2, userInfo: [NSLocalizedDescriptionKey: "Media did not start before the playback timeout."])
    }

    var activeSkipSegment: MediaSegment? {
        segments.first { ["Intro", "Outro"].contains($0.type) && $0.id != skippedSegmentID && player.position >= $0.start && player.position < $0.end }
    }

    var showNextEpisode: Bool {
        nextEpisode != nil && player.duration > 0 && player.position >= max(0, player.duration - 90)
    }

    func skipSegment() {
        guard let segment = activeSkipSegment else { return }
        skippedSegmentID = segment.id
        player.seek(segment.end)
    }

    func updateSegmentPosition(_ position: Double) {
        if let skipped = segments.first(where: { $0.id == skippedSegmentID }), position < skipped.end - 5 {
            skippedSegmentID = nil
        }
    }

    func playNextEpisode() {
        guard let nextEpisode else { return }
        stopPlayback()
        play(nextEpisode)
    }

    private func refreshExtraWatchState(_ id: String, owner: SessionContext, revision: UUID,
                                        preserveWatched: Bool) async {
        func current() -> Bool { api.owns(owner) && !Task.isCancelled && extraPlaybackRevisions[id] == revision }
        guard current(), var item = try? await api.details(id, owner: owner), current() else { return }
        // Jellyfin clears Played when a resumable item starts. A short replay
        // should not erase a clip's previously confirmed watched state.
        if preserveWatched && !item.isPlayed {
            do {
                try await api.setPlayed(true, itemID: id, owner: owner)
                guard current() else { return }
                if let confirmed = try? await api.details(id, owner: owner) { item = confirmed }
            } catch {
                if current() { lastReportError = error.localizedDescription }
                return
            }
        }
        guard current() else { return }
        played[id] = item.isPlayed || preserveWatched
        extraResumeTicks[id] = item.resumeTicks
        api.cacheItem(item)
    }

    private func reportPlayback(_ event: String, choice: PlaybackChoice, ticks: Int64,
                                paused: Bool = false, owner: SessionContext) async -> String? {
        guard choice.item.isAudiobook else {
            return await api.report(event, choice: choice, ticks: ticks, paused: paused, owner: owner)
        }
        return await enqueueAudiobookReport(event, choice: choice, ticks: ticks, paused: paused, owner: owner).value
    }

    private func enqueueAudiobookReport(_ event: String, choice: PlaybackChoice, ticks: Int64,
                                        paused: Bool = false, owner: SessionContext) -> Task<String?, Never> {
        let previous = audiobookReportTail
        let api = self.api
        let task = Task { @MainActor in
            _ = await previous?.value
            guard api.owns(owner) else { return nil as String? }
            return await api.report(event, choice: choice, ticks: ticks, paused: paused, owner: owner)
        }
        audiobookReportTail = task
        return task
    }

    private func startScrobbling(_ choice: PlaybackChoice) {
        guard let owner = api.context, api.owns(owner) else { return }
        let playbackID = playbackGeneration
        scrobbleTask?.cancel()
        scrobbleTask = Task {
            var lastPosition = player.position
            var lastSample = ProcessInfo.processInfo.systemUptime
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if Task.isCancelled || !api.owns(owner) || playbackID != playbackGeneration { return }
                let ticks = Int64(player.position * 10_000_000)
                if choice.item.isAudiobook {
                    let now = ProcessInfo.processInfo.systemUptime
                    let elapsed = now - lastSample
                    let moved = player.position - lastPosition
                    if player.isPlaying, !player.isBuffering, moved > 0,
                       abs(moved - elapsed * player.speed) < 1.25 {
                        recordAudiobookHistory(choice.item.id, seconds: min(elapsed, moved / player.speed))
                    }
                    lastSample = now
                    lastPosition = player.position
                    checkpointAudiobook()
                }
                if player.endedNormally {
                    let durationTicks = Int64(player.duration * 10_000_000)
                    if choice.item.isAudiobook {
                        audiobookState.finished = true
                        cancelAudiobookTimer()
                        clearAudiobookCheckpoint(choice)
                        recordAudiobookHistory(choice.item.id, finished: true)
                    }
                    let reportError = await reportPlayback("stop", choice: choice, ticks: durationTicks, owner: owner)
                    guard api.owns(owner), playbackID == playbackGeneration, !Task.isCancelled else { return }
                    lastReportError = reportError
                    hasReportedPlayback = true
                    if playingExtraID == choice.item.id, let revision = extraPlaybackRevisions[choice.item.id] {
                        extraEndReported = reportError == nil
                        if reportError == nil {
                            played[choice.item.id] = true
                            extraResumeTicks[choice.item.id] = 0
                            await refreshExtraWatchState(choice.item.id, owner: owner, revision: revision, preserveWatched: true)
                            guard api.owns(owner), playbackID == playbackGeneration, !Task.isCancelled else { return }
                        }
                    }
                    if choice.item.isAudiobook, reportError == nil { await refreshContinueListening() }
                    if repeatOne && !choice.item.isAudiobook {
                        extraEndReported = false
                        if playingExtraID == choice.item.id { extraWasWatched = true }
                        retireSubtitleAttachment()
                        do { try await player.load(choice, owner: owner, start: 0); try await waitForPlaybackStart(); guard api.owns(owner), playbackID == playbackGeneration else { return } }
                        catch { guard api.owns(owner), playbackID == playbackGeneration else { return }; errorMessage = error.localizedDescription; return }
                        restoreTracks(for: choice)
                        let reportError = await api.report("start", choice: choice, ticks: 0, owner: owner)
                        guard api.owns(owner), playbackID == playbackGeneration, !Task.isCancelled else { return }
                        lastReportError = reportError
                        hasReportedPlayback = true
                        continue
                    }
                    return
                }
                let reportError = await reportPlayback("progress", choice: choice, ticks: ticks, paused: player.isPaused, owner: owner)
                guard api.owns(owner), playbackID == playbackGeneration, !Task.isCancelled else { return }
                if choice.item.isAudiobook, reportError == nil {
                    audiobookState.reportedTicks = ticks
                    checkpointAudiobook()
                }
                lastReportError = reportError
                hasReportedPlayback = true
            }
        }
    }

    func changeAudioOutput(_ mode: String) {
        guard let owner = api.context, api.owns(owner) else { return }
        guard mode != player.audioMode, let choice = currentChoice else { return }
#if PAKFLIX_SECURE_MEDIA_GATEWAY
        guard !mediaSwitchInFlight else { errorMessage = "Wait for the media change to finish before changing audio output."; return }
#endif
#if PAKFLIX_SECURE_MEDIA_GATEWAY
        mediaSwitchTask?.cancel(); mediaSwitchID = UUID(); player.cancelMediaPreparation()
#endif
        outputTask?.cancel(); retireSubtitleAttachment()
        let generation = playbackGeneration
        let wasPaused = player.isPaused
        let volume = player.volume
        let speed = player.speed
        player.setAudioMode(mode)
        outputTask = Task {
            do {
                try await waitForPlaybackStart()
                guard api.owns(owner), generation == playbackGeneration, screen == .player else { return }
                player.setVolume(volume); player.setSpeed(speed)
                restoreTracks(for: choice); player.finishMediaReplacement()
                if wasPaused && !player.isPaused { player.toggle() }
            } catch { if api.owns(owner) && generation == playbackGeneration && !(error is CancellationError) { errorMessage = "Audio output could not change: \(error.localizedDescription)" } }
        }
    }

    func changeQuality(_ bitrate: Int?, renegotiateSubtitles: Bool = false) {
        guard let owner = api.context, api.owns(owner) else { return }
        guard renegotiateSubtitles || bitrate != qualityBitrate else { return }
        guard let choice = currentChoice else { qualityBitrate = bitrate; return }
        let position = player.position
        guard !playbackLoading else { return }
        retireSubtitleAttachment(); player.beginMediaReplacement()
#if PAKFLIX_SECURE_MEDIA_GATEWAY
        guard !playbackLoading else { return }
        mediaSwitchTask?.cancel(); player.cancelMediaPreparation(); outputTask?.cancel(); presentationTask?.cancel()
        mediaSwitchID = UUID(); mediaSwitchInFlight = true; let operation = mediaSwitchID; let generation = playbackGeneration
 #endif
        let task = Task {
            let requestedSubtitle = selectedSubtitleIndex
            var committed = false
#if PAKFLIX_SECURE_MEDIA_GATEWAY
            defer {
                if mediaSwitchID == operation {
                    mediaSwitchInFlight = false; mediaSwitchTask = nil
                    if committed, selectedSubtitleIndex != requestedSubtitle { selectSubtitleStream(selectedSubtitleIndex) }
                }
            }
#endif
            guard api.owns(owner) else { return }
            do {
                let next = try await api.playback(for: choice.item, maxBitrate: bitrate, audioIndex: selectedAudioIndex, subtitleIndex: requestedSubtitle ?? -1, owner: owner)
#if PAKFLIX_SECURE_MEDIA_GATEWAY
                guard !Task.isCancelled, mediaSwitchID == operation, playbackGeneration == generation else { return }
#endif
                try await switchPlayback(from: choice, to: next, position: position, owner: owner)
                guard api.owns(owner) else { return }
#if PAKFLIX_SECURE_MEDIA_GATEWAY
                guard !Task.isCancelled, mediaSwitchID == operation, playbackGeneration == generation else { return }
#endif
                qualityBitrate = bitrate
                committed = true
            } catch {
                if api.owns(owner), !Task.isCancelled, !(error is CancellationError) {
                    player.finishMediaReplacement()
                    if screen == .player, player.mediaOpened { restoreTracks(for: currentChoice ?? choice) }
                    errorMessage = error.localizedDescription
                }
            }
        }
#if PAKFLIX_SECURE_MEDIA_GATEWAY
        mediaSwitchTask = task
#endif
    }

    func selectAudioStream(_ index: Int) {
        guard let owner = api.context, api.owns(owner) else { return }
        guard let choice = currentChoice else { return }
        if choice.method == "Direct Play" {
#if PAKFLIX_SECURE_MEDIA_GATEWAY
            guard !mediaSwitchInFlight else { errorMessage = "Wait for the media change to finish before selecting an embedded track."; return }
            mediaSwitchTask?.cancel(); mediaSwitchID = UUID(); player.cancelMediaPreparation()
#endif
            let ordinal = choice.source.streams.filter { $0.type == "Audio" }.firstIndex(where: { $0.index == index }) ?? 0
            player.audioSourceIndex(index, ordinal: ordinal)
            selectedAudioIndex = index
            return
        }
        let position = player.position
        guard !playbackLoading else { return }
        retireSubtitleAttachment(); player.beginMediaReplacement()
#if PAKFLIX_SECURE_MEDIA_GATEWAY
        guard !playbackLoading else { return }
        mediaSwitchTask?.cancel(); player.cancelMediaPreparation(); outputTask?.cancel(); presentationTask?.cancel()
        mediaSwitchID = UUID(); mediaSwitchInFlight = true; let operation = mediaSwitchID; let generation = playbackGeneration
 #endif
        let task = Task {
#if PAKFLIX_SECURE_MEDIA_GATEWAY
            defer { if mediaSwitchID == operation { mediaSwitchInFlight = false; mediaSwitchTask = nil } }
#endif
            guard api.owns(owner) else { return }
            do {
                let next = try await api.playback(for: choice.item, maxBitrate: qualityBitrate, audioIndex: index, subtitleIndex: selectedSubtitleIndex ?? -1, owner: owner)
#if PAKFLIX_SECURE_MEDIA_GATEWAY
                guard !Task.isCancelled, mediaSwitchID == operation, playbackGeneration == generation else { return }
#endif
                try await switchPlayback(from: choice, to: next, position: position, owner: owner)
                guard api.owns(owner) else { return }
#if PAKFLIX_SECURE_MEDIA_GATEWAY
                guard !Task.isCancelled, mediaSwitchID == operation, playbackGeneration == generation else { return }
#endif
                selectedAudioIndex = index
            } catch {
                if api.owns(owner), !Task.isCancelled, !(error is CancellationError) {
                    player.finishMediaReplacement()
                    if screen == .player, player.mediaOpened { restoreTracks(for: currentChoice ?? choice) }
                    errorMessage = error.localizedDescription
                }
            }
        }
#if PAKFLIX_SECURE_MEDIA_GATEWAY
        mediaSwitchTask = task
#endif
    }

    private func switchPlayback(from old: PlaybackChoice, to next: PlaybackChoice, position: Double, owner: SessionContext) async throws {
        guard api.owns(owner), screen == .player, currentChoice?.item.id == old.item.id else { throw CancellationError() }
#if PAKFLIX_SECURE_MEDIA_GATEWAY
        let operation = mediaSwitchID, generation = playbackGeneration
        let previousDeliveryID = player.delivery.current?.playbackID
#endif
        let wasPaused = player.isPaused
        scrobbleTask?.cancel()
        do { try await player.load(next, owner: owner, start: position); try await waitForPlaybackStart() }
        catch {
#if PAKFLIX_SECURE_MEDIA_GATEWAY
            if !Task.isCancelled, api.owns(owner), mediaSwitchID == operation, playbackGeneration == generation {
                if player.delivery.current?.playbackID == previousDeliveryID, player.mediaOpened { startScrobbling(old) }
                else { stopPlayback() }
            }
#else
            if api.owns(owner), screen == .player {
                try await player.load(old, owner: owner, start: position)
                try? await waitForPlaybackStart()
                guard api.owns(owner) else { throw CancellationError() }
                startScrobbling(old)
            }
#endif
            throw error
        }
#if PAKFLIX_SECURE_MEDIA_GATEWAY
        guard !Task.isCancelled, mediaSwitchID == operation, playbackGeneration == generation else { throw CancellationError() }
#endif
        guard api.owns(owner), screen == .player, currentChoice?.item.id == old.item.id else { throw CancellationError() }
        let stopError = await api.report("stop", choice: old, ticks: Int64(position * 10_000_000), owner: owner)
        guard api.owns(owner) else { throw CancellationError() }
#if PAKFLIX_SECURE_MEDIA_GATEWAY
        guard !Task.isCancelled, mediaSwitchID == operation, playbackGeneration == generation else { throw CancellationError() }
#endif
        lastReportError = stopError
        hasReportedPlayback = true
        currentChoice = next
        if wasPaused && !player.isPaused { player.toggle() }
        player.finishMediaReplacement()
        restoreTracks(for: next)
        let startError = await api.report("start", choice: next, ticks: Int64(position * 10_000_000), owner: owner)
        guard api.owns(owner) else { throw CancellationError() }
#if PAKFLIX_SECURE_MEDIA_GATEWAY
        guard !Task.isCancelled, mediaSwitchID == operation, playbackGeneration == generation else { throw CancellationError() }
#endif
        lastReportError = startError
        hasReportedPlayback = true
        startScrobbling(next)
    }

    /// Retire asynchronous attachment before any API/native source replacement.
    private func retireSubtitleAttachment() {
        subtitleTask?.cancel(); subtitleTask = nil; subtitleGeneration += 1
        subtitleMediaGeneration = UUID(); subtitleOperation = nil; subtitleRoute = nil
        subtitleLoading = false; subtitleStatus = ""; subtitleCanRetry = false
    }
    private func ownsSubtitle(_ operation: SubtitleOperation, owner: SessionContext) -> Bool {
        api.owns(owner) && operation.request == subtitleGeneration && operation.media == subtitleMediaGeneration &&
        operation.player == player.mediaAttemptID && operation.session == owner.id && screen == .player
    }
    func selectSubtitleStream(_ index: Int?, restoringCommittedMedia: Bool = false) {
        guard let owner = api.context, api.owns(owner) else { return }
        subtitleTask?.cancel(); subtitleGeneration += 1
        let operation = SubtitleOperation(request: subtitleGeneration, media: subtitleMediaGeneration,
                                          player: player.mediaAttemptID, session: owner.id)
        subtitleOperation = operation
        selectedSubtitleIndex = index; activeSubtitleIndex = nil
        subtitleStatus = ""; subtitleLoading = false; subtitleCanRetry = false; subtitleRoute = nil
        guard let index else {
            player.subtitleTrack(-1)
            if let choice = currentChoice, let burned = choice.source.streams.first(where: { SubtitleDeliveryRoute.resolve($0, choice: choice) == .burnedIn }) {
                subtitleRoute = .burnedIn; activeSubtitleIndex = burned.index
                if !restoringCommittedMedia, player.mediaOpened {
                    changeQuality(qualityBitrate, renegotiateSubtitles: true)
                    subtitleStatus = "Removing burned-in subtitles…"; subtitleLoading = true
                } else {
                    subtitleStatus = "Subtitles are still burned into this video. Select Off again to request a new rendition."
                    subtitleCanRetry = true
                }
            }
            return
        }
#if PAKFLIX_SECURE_MEDIA_GATEWAY
        // A user selection during replacement changes preference only. The
        // currentChoice may still describe the old native topology until commit.
        guard !mediaSwitchInFlight || restoringCommittedMedia else {
            subtitleStatus = "Waiting for media change…"; return
        }
#endif
        guard let choice = currentChoice,
              let stream = choice.source.streams.first(where: { $0.type == "Subtitle" && $0.index == index }) else {
            subtitleStatus = "The selected subtitle is unavailable in this playback response."; return
        }
        let route = SubtitleDeliveryRoute.resolve(stream, choice: choice); subtitleRoute = route
        switch route {
        case .unsupported(let message):
            if stream.deliveryMethod == .encode, choice.method != "Direct Play", !restoringCommittedMedia, player.mediaOpened {
                changeQuality(qualityBitrate, renegotiateSubtitles: true)
                subtitleStatus = "Changing subtitle rendition…"; subtitleLoading = true
            } else {
                subtitleStatus = message
                subtitleCanRetry = stream.deliveryMethod == .encode && choice.method != "Direct Play"
            }
            return
        case .burnedIn:
            // Success belongs in diagnostics/menu state, never an error banner.
            activeSubtitleIndex = index; return
        case .native, .external: break
        }
        subtitleLoading = true; subtitleStatus = "Loading subtitles…"
        subtitleTask = Task {
            do {
                if route == .external {
                    let file: URL
                    do { file = try await api.downloadSubtitle(stream, cacheKey: choice.item.id + "|" + choice.source.id + "|" + String(index), owner: owner) }
                    catch {
                        guard ownsSubtitle(operation, owner: owner), !Task.isCancelled else { return }
                        subtitleLoading = false; subtitleCanRetry = true; subtitleStatus = "Subtitle download failed — Retry"; return
                    }
                    try Task.checkCancellation()
                    guard ownsSubtitle(operation, owner: owner) else { return }
                    subtitleFiles[index] = file
                    if let loaded = player.subtitleTracks.first(where: { subtitleFileMatches($0["external-filename"] as? String, file: file) }), let id = loaded["id"] as? NSNumber {
                        player.subtitleTrack(id.intValue)
                    } else { try player.addSessionSubtitle(file, owner: owner) }
                }
                // Track-list publication updates activation immediately. Bounded
                // backoff also re-attempts native selection if discovery is late.
                let deadline = ProcessInfo.processInfo.systemUptime + 5
                var delay: UInt64 = 100_000_000
                while ownsSubtitle(operation, owner: owner), !Task.isCancelled,
                      ProcessInfo.processInfo.systemUptime < deadline {
                    // A track-list event may already have confirmed activation
                    // while the discovery backoff was sleeping. Do not reselect it.
                    if activeSubtitleIndex == index { return }
                    if route == .native {
                        let nativeStreams = choice.source.streams.filter { $0.type == "Subtitle" && SubtitleDeliveryRoute.resolve($0, choice: choice) == .native }
                        let ordinal = nativeStreams.firstIndex(where: { $0.index == index }) ?? 0
                        _ = player.trySubtitleSourceIndex(index, ordinal: ordinal, rendition: choice.method != "Direct Play")
                    }
                    guard ownsSubtitle(operation, owner: owner), !Task.isCancelled else { return }
                    updateSubtitleState(player.subtitleTracks)
                    if activeSubtitleIndex == index { return }
                    if !player.subtitleError.isEmpty {
                        if route == .external { discardFailedSubtitle(index, owner: owner) }
                        subtitleLoading = false; subtitleCanRetry = true; subtitleStatus = player.subtitleError + " — Retry"; return
                    }
                    try await Task.sleep(nanoseconds: delay)
                    delay = min(400_000_000, delay * 2)
                }
                guard ownsSubtitle(operation, owner: owner), !Task.isCancelled else { return }
                if route == .external { discardFailedSubtitle(index, owner: owner) }
                subtitleLoading = false; subtitleCanRetry = true
                subtitleStatus = route == .native ? "Native subtitle track was not discovered — Retry" : "Local subtitle did not activate — Retry"
            } catch {
                guard ownsSubtitle(operation, owner: owner), !Task.isCancelled, !(error is CancellationError) else { return }
                if route == .external { discardFailedSubtitle(index, owner: owner) }
                subtitleLoading = false; subtitleCanRetry = true; subtitleStatus = "Local subtitle attachment failed — Retry"
            }
        }
    }
    private func discardFailedSubtitle(_ index: Int, owner: SessionContext) {
        guard api.owns(owner), let file = subtitleFiles.removeValue(forKey: index) else { return }
        let folder = owner.subtitleFolder.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        guard file.isFileURL, file.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(folder) else { return }
        try? FileManager.default.removeItem(at: file)
    }
    private func subtitleFileMatches(_ name: String?, file: URL) -> Bool {
        guard let name else { return false }
        let candidate = name.hasPrefix("file:") ? URL(string: name) : URL(fileURLWithPath: name)
        return candidate?.resolvingSymlinksInPath().path == file.resolvingSymlinksInPath().path
    }
    private func updateSubtitleState(_ tracks: [[String: Any]]) {
        guard let owner = api.context, let operation = subtitleOperation, ownsSubtitle(operation, owner: owner),
              let choice = currentChoice, let route = subtitleRoute else { return }
        if route == .burnedIn { return }
        guard route == .native || route == .external else { return }
        let track = tracks.first { ($0["selected"] as? NSNumber)?.boolValue == true }
        var actual: Int?
        if let track {
            if (track["external"] as? NSNumber)?.boolValue == true {
                actual = subtitleFiles.first { subtitleFileMatches(track["external-filename"] as? String, file: $0.value) }?.key
            } else if choice.method == "Direct Play", let index = track["ff-index"] as? NSNumber {
                actual = index.intValue
            } else if let id = track["id"] as? NSNumber,
                      let ordinal = tracks.filter({ ($0["external"] as? NSNumber)?.boolValue != true }).firstIndex(where: { ($0["id"] as? NSNumber) == id }) {
                actual = choice.source.streams.filter { $0.type == "Subtitle" && SubtitleDeliveryRoute.resolve($0, choice: choice) == .native }[safe: ordinal]?.index
            }
        }
        if activeSubtitleIndex != actual { activeSubtitleIndex = actual }
        if actual == selectedSubtitleIndex && actual != nil { subtitleLoading = false; subtitleStatus = ""; subtitleCanRetry = false }
    }

    private func restoreTracks(for choice: PlaybackChoice) {
        if choice.method == "Direct Play", let selectedAudioIndex {
            let ordinal = choice.source.streams.filter { $0.type == "Audio" }.firstIndex(where: { $0.index == selectedAudioIndex }) ?? 0
            player.audioSourceIndex(selectedAudioIndex, ordinal: ordinal)
        }
        selectSubtitleStream(selectedSubtitleIndex, restoringCommittedMedia: true)
    }

    func stopPlayback(report: Bool = true) {
        if activeAudiobook != nil { checkpointAudiobook(); cancelAudiobookTimer() }
        let audiobookFinished = audiobookState.finished
        audiobookState = AudiobookSessionState()
#if PAKFLIX_SECURE_MEDIA_GATEWAY
        mediaSwitchID = UUID(); mediaSwitchInFlight = false; mediaSwitchTask?.cancel(); mediaSwitchTask = nil
#endif
        let owner = api.context
        outputTask?.cancel(); retireSubtitleAttachment(); subtitleLoading = false; subtitleStatus = ""; activeSubtitleIndex = nil
        retireSubtitleAttachment()
        playbackGeneration += 1
        playbackTask?.cancel(); playbackTask = nil; presentationTask?.cancel(); presentationTask = nil
        preparationTask?.cancel(); preparationTask = nil
        scrobbleTask?.cancel(); scrobbleTask = nil
        let ended = player.endedNormally
        let stoppedGeneration = playbackGeneration
        if report, let choice = currentChoice,
           (!choice.item.isAudiobook || hasReportedPlayback || player.audioStarted),
           !ended || (choice.item.isAudiobook && !audiobookFinished) || (playingExtraID == choice.item.id && !extraEndReported) {
            let ticks = Int64((ended ? player.duration : player.position) * 10_000_000)
            let extraRevision = playingExtraID == choice.item.id ? extraPlaybackRevisions[choice.item.id] : nil
            let preserveWatched = extraWasWatched || ended
            if extraRevision != nil, player.firstFrame { extraResumeTicks[choice.item.id] = ended ? 0 : ticks }
            if ended && choice.item.isAudiobook {
                clearAudiobookCheckpoint(choice)
                recordAudiobookHistory(choice.item.id, finished: true)
            }
            let audiobookStop = owner.flatMap { owner in
                choice.item.isAudiobook ? enqueueAudiobookReport("stop", choice: choice, ticks: ticks, owner: owner) : nil
            }
            Task {
                guard let owner, api.owns(owner) else { return }
                let result: String?
                if let audiobookStop { result = await audiobookStop.value }
                else { result = await reportPlayback("stop", choice: choice, ticks: ticks, owner: owner) }
                guard api.owns(owner) else { return }
                if playbackGeneration == stoppedGeneration { lastReportError = result; hasReportedPlayback = true }
                if choice.item.isAudiobook, result == nil { await refreshContinueListening() }
                if let extraRevision, result == nil {
                    if preserveWatched, extraPlaybackRevisions[choice.item.id] == extraRevision { played[choice.item.id] = true }
                    await refreshExtraWatchState(choice.item.id, owner: owner, revision: extraRevision, preserveWatched: preserveWatched)
                }
            }
        }
        playingExtraID = nil; extraEndReported = false; extraWasWatched = false
        player.stop(); currentChoice = nil
        requestedItem = nil
        playbackLoading = false; showPreparation = false
        segments = []; nextEpisode = nil
        skippedSegmentID = nil
    }

    func back() {
        if screen == .player {
            if (currentChoice?.item ?? requestedItem)?.isAudiobook == true {
                screen = playerPreviousScreen
                return
            }
            stopPlayback()
            screen = playerPreviousScreen
            if screen == .details, let item = selectedItem { openDetails(item, preservePrevious: true) }
            scheduleHomeRefresh()
        }
        else if let previous = navigation.popLast() {
            clearCardFocus()
            if previous.screen == .details, let item = previous.item {
                openDetails(item, preservePrevious: true,
                            restoreSeasonID: previous.seasonID, restoring: true)
            } else {
                detailTask?.cancel(); detailRevision = UUID()
                screen = previous.screen
                selectedItem = previous.item
                selectedSeasonID = previous.seasonID
            }
        } else { screen = .home; selectedItem = nil }
    }
}
