import AppKit
import SwiftUI

struct RootView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var preview: HoverPreview
    let router: AppCommandRouter
    @ObservedObject private var input = InputModality.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var keyMonitor: Any?
    @State private var pointerMonitor: Any?
    @State private var menuTracking = false
    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .topLeading) {
                Brand.background.ignoresSafeArea()
                Group {
                    if model.session == nil { LoginView(model: model) }
                    else {
                        switch model.screen {
                        case .home: HomeView(model: model)
                        case .originals, .movies, .shows, .genre, .originalsGenre, .audiobooks: CatalogView(model: model, target: model.screen)
                        case .library, .libraryGenre, .personalFolder:
                            if model.library(for: model.screen)?.isPersonalMedia == true {
                                PersonalMediaView(model: model, target: model.screen).id(model.screen)
                            } else { CatalogView(model: model, target: model.screen).id(model.screen) }
                        case .mergedPersonalLibraries: MergedPersonalLibrariesView(model: model)
                        case .person(let person): PersonPage(model: model, person: person).id(person.id)
                        case .facet: CatalogView(model: model, target: model.screen).id(model.screen)
                        case .collections: CatalogView(model: model, target: .collections)
                        case .search: SearchView(model: model)
                        case .details:
                            if let item = model.selectedItem, item.isAudiobook {
                                AudiobookDetailsView(model: model, item: item).id(item.id)
                            } else { DetailsView(model: model).id(model.bookmarkKey) }
                        case .extrasGrid(let grid): ExtrasGridView(model: model, grid: grid).id(grid.key)
                        case .player:
                            if let item = model.currentChoice?.item ?? model.requestedItem, item.isAudiobook {
                                AudiobookPlayerView(model: model, player: model.player, item: item).id(item.id)
                            } else { PlayerView(model: model) }
                        }
                    }
                }.id(model.sessionGeneration).frame(maxWidth: .infinity, maxHeight: .infinity)
                 .padding(.top,model.session != nil && model.screen != .player && model.screen != .home ? 72 : 0)
                 .padding(.bottom, model.screen != .player && model.activeAudiobook != nil ? 76 : 0)
                 .animation(Brand.spring(reduced: reduceMotion), value: model.screen)
                if model.session != nil && model.screen != .player, let book = model.activeAudiobook {
                    VStack { Spacer(); AudiobookMiniControls(model: model, player: model.player, item: book) }
                        .padding(.horizontal, 28).padding(.bottom, 16).zIndex(25)
                }
                if model.session != nil && model.screen != .player { FloatingNavigation(model:model,router:router,width:geometry.size.width).id(model.sessionGeneration).zIndex(30) }
                if let item = preview.item, model.session != nil, preview.sessionGeneration == model.sessionGeneration {
                    let width: CGFloat = item.isAudiobook
                        ? min(292, max(180, geometry.size.height - 190))
                        : min(380, max(300, preview.bounds.width * 1.15))
                    let height = (width - 32) * 9 / 16 + 200
                    let x = min(max(12, preview.bounds.midX - width / 2), max(12, geometry.size.width - width - 12))
                    let y = min(max(12, preview.bounds.minY - 12), max(12, geometry.size.height - height - 12))
                    ExpandedPreview(model:model,item:item,source:preview.bounds,target:CGRect(x:x,y:y,width:width,height:height),browserHeight:geometry.size.height)
                        .zIndex(20)
                }
            }.environment(\.browserWidth, geometry.size.width).environment(\.browserHeight, geometry.size.height)
             .coordinateSpace(name: "browser")
             .onAppear { preview.browserOrigin = geometry.frame(in: .global).origin }
             .onChange(of: geometry.frame(in: .global).origin) { preview.browserOrigin = $0 }
             .onPreferenceChange(CardBoundsKey.self) { preview.updateAnchors($0) }
        }
        .environmentObject(preview).modifier(NoNativeFocusRing()).preferredColorScheme(.dark).font(Brand.body)
        .frame(minWidth: 760, minHeight: 440)
        .sheet(isPresented: $model.customizingNavigation) { NavigationCustomizationView(model: model) }
        .sheet(isPresented: $model.showingMediaStorageSettings) { MediaStorageSettings(model: model) }
        .onChange(of: model.screen) { _ in preview.dismiss() }
        .onChange(of: model.sessionGeneration) { _ in preview.dismiss(); preview.anchors = [:]; preview.items = [:]; preview.sessionGeneration = model.sessionGeneration; model.previewOpen = false }
        .onChange(of: preview.item) { model.previewOpen = $0 != nil }
        .onChange(of: reduceMotion) { model.reduceMotion = $0 }
        .onAppear {
            preview.sessionGeneration = model.sessionGeneration
            model.reduceMotion = reduceMotion
            pointerMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged, .leftMouseDown, .scrollWheel]) { event in
                if event.type == .leftMouseDown { input.keyboard = false }
                guard model.screen != .player, event.window === NSApp.keyWindow else { return event }
                if event.type == .scrollWheel { preview.dismiss() }
                else if let view = event.window?.contentView {
                    let local = view.convert(event.locationInWindow, from: nil)
                    let topY = view.isFlipped ? local.y : view.bounds.height - local.y
                    preview.trackPointer(CGPoint(x: local.x - preview.browserOrigin.x, y: topY - preview.browserOrigin.y))
                }
                return event
            }
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                guard model.screen != .player, event.window === model.window, model.window?.attachedSheet == nil, !menuTracking else { return event }
                // Preserve immediate typing while SwiftUI installs the search field's responder.
                if model.screen == .search && model.searchFocusPending {
                    if NSApp.keyWindow?.firstResponder is NSTextView { model.searchFocusPending = false }
                    else if !event.modifierFlags.contains(.command) && !event.modifierFlags.contains(.control) {
                        if event.keyCode == 51 { model.updateSearch(String(model.searchTerm.dropLast())); return nil }
                        if let characters = event.characters, characters.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) && $0.value < 0xF700 }) {
                            model.updateSearch(model.searchTerm + characters); return nil
                        }
                    }
                }
                let modifiers = event.modifierFlags.intersection([.command, .option, .shift, .control])
                if modifiers == .command,
                   let digit = event.charactersIgnoringModifiers.flatMap(Int.init),
                   (1...9).contains(digit), let tab = model.navigationTabs[safe: digit - 1] {
                    model.show(tab.screen)
                    return nil
                }
                if event.keyCode == 48 { input.keyboard = true }
                preview.pointerInput = false
                if event.keyCode == 53 {
                    if preview.item != nil { let keyboard = preview.keyboardOpened; preview.dismiss(); if keyboard { model.focusRestorationGeneration += 1 } }
                    else if NSApp.keyWindow?.styleMask.contains(.fullScreen) == true { NSApp.keyWindow?.toggleFullScreen(nil) }
                    else { model.back() }
                    return nil
                }
                if event.keyCode == 36, preview.item == nil, !(NSApp.keyWindow?.firstResponder is NSTextView),
                   let extra = model.focusedExtra, extra.page == model.bookmarkKey {
                    extra.action(); return nil
                }
                if event.keyCode == 36, preview.item == nil, !(NSApp.keyWindow?.firstResponder is NSTextView), let focused = model.focusedCardItem {
                    if focused.isAudiobook, model.focusBookmarks[model.bookmarkKey] == "Continue Listening|" + focused.id {
                        model.play(focused)
                    } else {
                        model.openDetails(focused)
                    }
                    return nil
                }
                if event.keyCode == 49, !(NSApp.keyWindow?.firstResponder is NSTextView), let focused = model.focusedCardItem {
                    if preview.item == nil, let anchor = model.focusedCardAnchor { preview.enter(focused, anchor: anchor, keyboard: true); return nil }
                }
                return event
            }
        }
        .onDisappear { model.stopPlayback(); if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }; if let pointerMonitor { NSEvent.removeMonitor(pointerMonitor) } }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { _ in menuTracking = true; model.clearCardFocus(); preview.dismiss() }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) { _ in menuTracking = false }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in model.refreshVisible() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in preview.dismiss() }
        .alert("PAKFLIX", isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) {
            Button("OK", role: .cancel) { model.errorMessage = nil }
        } message: { Text(model.errorMessage ?? "") }
    }
}

private struct LoginView: View {
    @ObservedObject var model: AppModel
    @State private var server = ""
    @State private var username = ""
    @State private var password = ""
    var body: some View {
        VStack(spacing: 22) {
            Wordmark(width: 300)
            Text("Your cinema, in one place").font(.title3).foregroundColor(Brand.muted)
            VStack(spacing: 12) {
                TextField("Server URL", text: $server)
                if server.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("http://") {
                    Text("HTTP is unencrypted. Your password and session token can be read on this network. Use only a network you trust.")
                        .font(.system(size: 12)).foregroundColor(.orange).fixedSize(horizontal: false, vertical: true)
                }
                TextField("Username", text: $username)
                SecureField("Password", text: $password)
                Button("Connect") { Task { await model.signIn(server: server, username: username, password: password) } }
                    .buttonStyle(ActionStyle(prominent: true))
                    .disabled(server.isEmpty || username.isEmpty || model.authLoading)
            }.textFieldStyle(.plain).padding(20).modifier(FloatingSurface()).frame(width: 380)
            if model.authLoading { ProgressView().tint(Brand.green) }
            if !model.authenticationNotice.isEmpty { Text(model.authenticationNotice).font(Brand.metadata).multilineTextAlignment(.center).frame(maxWidth: 420) }
            if let recovery = model.sessionRecovery {
                Button(recovery == .signOut ? "Retry Sign Out" : "Retry Saved Session") { model.retrySessionRecovery() }.buttonStyle(ActionStyle())
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

enum CardStyle { case poster, landscape, discovery }

struct MediaCard: View {
    @ObservedObject var model: AppModel
    @EnvironmentObject private var preview: HoverPreview
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let item: MediaItem
    let style: CardStyle
    let width: CGFloat
    var context = "catalog"
    @State private var anchorID = UUID().uuidString
    @State private var hovered = false
    @State private var sessionGeneration: UUID?
    @FocusState private var focused: Bool
    private var artworkType: String {
        if style == .poster || item.isAudiobook || item.kind == "Episode" { return "Primary" }
        return item.wideArtworkOrder.first ?? "Primary"
    }
    private var artworkFallbacks: [String] {
        style == .poster || item.isAudiobook || item.kind == "Episode" ? [] : Array(item.wideArtworkOrder.dropFirst())
    }
    private var artworkHeight: CGFloat { item.isAudiobook ? width : style == .poster ? width * 1.5 : width * 9 / 16 }
    private var bookmark: String { context + "|" + item.id }
    var body: some View {
        Button {
            model.focusBookmarks[model.bookmarkKey] = bookmark
            preview.dismiss()
            if item.isAudiobook && context == "Continue Listening" { model.play(item) }
            else { model.openDetails(item) }
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                ZStack(alignment: .bottomLeading) {
                    ArtworkView(api: model.api, item: item, type: artworkType, width: Int(width * 2), coverOverride: model.audiobookCover(item), localCover: model.audiobookLocalCoverURL(item), fallbackTypes: artworkFallbacks)
                        .frame(width: width, height: artworkHeight).clipped().cornerRadius(Brand.cardRadius)
                    if (style == .landscape || item.isAudiobook) && item.runtimeTicks > 0 && item.resumeTicks > 0 {
                        VStack { Spacer(); WatchProgress(fraction: Double(item.resumeTicks) / Double(item.runtimeTicks))
                            .padding(.horizontal, 8).padding(.bottom, 6) }.frame(width: width, height: artworkHeight)
                    }
                }.overlay(RoundedRectangle(cornerRadius: Brand.cardRadius).stroke(focused && !preview.pointerInput ? Brand.green : Color.white.opacity(hovered ? 0.5 : 0), lineWidth: focused && !preview.pointerInput ? 2 : 1))
                Text(item.kind == "Episode" ? (item.seriesName ?? item.name) : item.name)
                    .font(.system(size: 14, weight: .semibold)).lineLimit(1)
                if context == "Recently Added Shows", let label = item.recentShowLabel {
                    Text(label).font(.system(size: 11, weight: .semibold)).foregroundColor(Brand.muted)
                }
                if item.kind == "Episode" {
                    Text("\(item.seasonNumber.map { "S\($0):" } ?? "")\(item.indexNumber.map { "E\($0) · " } ?? "")\(item.name)")
                        .font(Brand.metadata).foregroundColor(Brand.muted).lineLimit(1)
                } else if item.isAudiobook {
                    let number = item.seriesName != nil ? item.indexNumber.map(String.init)
                        : model.audiobookMetadata[item.id]?.seriesPrimary?.position
                    if let number { Text("Book " + number).font(Brand.metadata).foregroundColor(Brand.muted) }
                    if item.runtimeTicks > 0 {
                        Text(audiobookDuration(Double(item.runtimeTicks) / 10_000_000))
                            .font(Brand.metadata).foregroundColor(Brand.muted)
                    }
                } else if let year = item.year { Text(String(year)).font(Brand.metadata).foregroundColor(Brand.muted) }
                if style == .landscape && item.runtimeTicks > item.resumeTicks && item.resumeTicks > 0 {
                    Text("\(max(1, Int((item.runtimeTicks - item.resumeTicks) / 600_000_000))) min remaining").font(.system(size: 12)).foregroundColor(Brand.muted)
                }
            }.frame(width: width, alignment: .leading)
        }.buttonStyle(QuietButtonStyle()).focusable().focused($focused).modifier(NoNativeFocusRing()).help(item.name)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(item.kind == "Episode" ? "\(item.seriesName ?? item.name), \(item.episodeLabel)" : item.name)
        .accessibilityValue(item.resumeTicks > 0 && item.runtimeTicks > 0 ? "\(Int(min(100, Double(item.resumeTicks) / Double(item.runtimeTicks) * 100))) percent watched" : "")
        .background(GeometryReader { geo in Color.clear.preference(key: CardBoundsKey.self, value: [anchorID: geo.frame(in: .named("browser"))]) })
        .opacity(preview.anchorID == anchorID && preview.item != nil ? 0 : 1)
        .onHover { hovered = $0 }
        .onAppear {
            sessionGeneration = model.sessionGeneration; preview.items[anchorID] = item
            if item.isAudiobook { model.restoreAudiobookEdition(itemID: item.id) }
        }
        .onDisappear {
            preview.items.removeValue(forKey: anchorID)
            if model.focusedCardAnchor == anchorID { model.focusedCardItem = nil; model.focusedCardAnchor = nil }
        }
        .onChange(of: focused) { value in
            guard sessionGeneration == model.sessionGeneration else { return }
            if value { model.focusedCardItem = item; model.focusedCardAnchor = anchorID; model.focusBookmarks[model.bookmarkKey] = bookmark }
            else if model.focusedCardAnchor == anchorID { model.focusedCardItem = nil; model.focusedCardAnchor = nil }
        }
        .onAppear { if model.focusBookmarks[model.bookmarkKey] == bookmark { focused = true } }
        .onChange(of: model.focusRestorationGeneration) { _ in if model.focusBookmarks[model.bookmarkKey] == bookmark { focused = true } }
        .contextMenu {
            Button(item.resumeTicks > 0 ? "Resume" : item.isAudiobook ? "Listen" : "Play") { preview.dismiss(); model.play(item) }
            if item.extraType == nil {
                Button("More Info") { preview.dismiss(); model.openDetails(item) }
                Divider()
                Button((model.favorites[item.id] ?? item.isFavorite) ? "Remove from Favorites" : "Add to Favorites") { model.toggleFavorite(item) }
            }
            Button((model.played[item.id] ?? item.isPlayed) ? "Mark Unwatched" : "Mark Watched") { model.togglePlayed(item) }
        }
    }
}

private struct ExpandedPreview: View {
    @ObservedObject var model: AppModel
    let item: MediaItem
    let source: CGRect
    let target: CGRect
    let browserHeight: CGFloat
    @EnvironmentObject private var preview: HoverPreview
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var expanded = false
    @State private var measuredHeight: CGFloat = 0

    private var panelBounds: CGRect {
        let height = min(measuredHeight > 0 ? measuredHeight : target.height, max(1, browserHeight - 84))
        let y = min(max(72, source.minY - 12), max(72, browserHeight - height - 12))
        return CGRect(x: target.minX, y: y, width: target.width, height: height)
    }

    var body: some View {
        let w = expanded ? target.width : source.width
        let sourcePoster = source.height > source.width * 1.3
        let artHeight = expanded
            ? min(item.isAudiobook ? min(150, w - 32) : (w - 32) * 9 / 16, max(72, (browserHeight - 84) * 0.42))
            : source.width * (item.isAudiobook ? 1 : sourcePoster ? 1.5 : 9 / 16)
        let bounds = panelBounds
        let h = expanded ? bounds.height : artHeight
        HoverPanel(model: model, item: item, artworkWidth: expanded ? w - 32 : w,
                   artworkHeight: artHeight, sourcePoster: sourcePoster && !expanded)
            .frame(width: expanded ? w - 32 : w)
            .fixedSize(horizontal: false, vertical: true)
            .padding(expanded ? 16 : 0)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
                if expanded { measuredHeight = height }
            }
            .frame(width: w, height: h, alignment: .top)
            .clipped()
            .modifier(FloatingSurface()).shadow(color: .black.opacity(0.4), radius: 18, y: 8)
            .position(x: expanded ? bounds.midX : source.midX, y: expanded ? bounds.midY : source.minY + h / 2)
            .onAppear {
                preview.panelBounds = bounds
                withAnimation(reduced ? .easeOut(duration: 0.12) : .interactiveSpring(response: 0.25, dampingFraction: 1)) { expanded = true }
            }
            .onChange(of: bounds) { _, value in preview.panelBounds = value }
            .onHover { preview.panelHover($0) }
    }
}

private struct HoverPanel: View {
    @ObservedObject var model: AppModel
    let item: MediaItem
    let artworkWidth: CGFloat
    let artworkHeight: CGFloat
    let sourcePoster: Bool
    @EnvironmentObject private var preview: HoverPreview
    private enum PreviewAction { case play, info }
    @FocusState private var focusedAction: PreviewAction?
    @State private var keyMonitor: Any?
    @State private var loadedArtworkType: String?
    private var landscapeTypes: [String] {
        item.isAudiobook || sourcePoster || item.kind == "Episode" ? ["Primary"] : item.wideArtworkOrder
    }
    var body: some View {
        VStack(alignment: .center, spacing: 10) {
            ArtworkView(api: model.api, item: item, type: landscapeTypes.first ?? "Primary", width: 600,
                        contentMode: item.isAudiobook ? .fit : nil, coverOverride: model.audiobookCover(item),
                        localCover: model.audiobookLocalCoverURL(item), fallbackTypes: Array(landscapeTypes.dropFirst()),
                        fitPortraitArtwork: !sourcePoster && !item.isAudiobook,
                        onArtworkType: { loadedArtworkType = $0 })
                .frame(width: item.isAudiobook ? artworkHeight : nil, height: artworkHeight)
                .frame(maxWidth: .infinity).background(Brand.surface).clipped()
                .overlay(alignment: .bottomLeading) {
                    if loadedArtworkType == "Backdrop", item.hasLogo, !sourcePoster, !item.isAudiobook {
                        ArtworkView(api: model.api, item: item, type: "Logo", width: 512, silentPlaceholder: true)
                            .frame(width: artworkWidth * 0.49, height: min(48, artworkHeight * 0.3), alignment: .bottomLeading)
                            .padding(10).shadow(color: .black.opacity(0.85), radius: 5)
                    }
                }.cornerRadius(6)
            Text(item.name).font(.headline).lineLimit(2).multilineTextAlignment(.center)
            HStack(spacing: 8) {
                if let year = item.year { Text(String(year)) }
                if !item.rating.isEmpty { Text(item.rating) }
                if item.runtimeMinutes > 0 { Text(item.isAudiobook ? audiobookDuration(Double(item.runtimeTicks) / 10_000_000) : "\(item.runtimeMinutes) min") }
            }.font(.caption).foregroundColor(Brand.muted)
            if let synopsis = item.isAudiobook ? model.audiobookSummary(item) : item.overview {
                Text(synopsis).font(.caption).multilineTextAlignment(.center).lineLimit(3).foregroundColor(Brand.muted)
            }
            GlassGroup { HStack {
                if item.isPlayable || item.kind == "Series" || item.kind == "Season" {
                    Button(item.resumeTicks > 0 ? "Resume" : item.isAudiobook ? "Listen" : "Play") { showingPlay() }
                        .buttonStyle(ActionStyle(prominent: true)).focusable().focused($focusedAction, equals: .play)
                }
                if item.extraType == nil {
                    Button("More Info") { preview.dismiss(); model.openDetails(item) }.buttonStyle(ActionStyle()).focusable().focused($focusedAction, equals: .info)
                }
            } }
        }.task(id: item.id) { if item.isAudiobook { model.restoreAudiobookEdition(itemID: item.id) }; if preview.keyboardOpened { try? await Task.sleep(nanoseconds: 100_000_000); focusedAction = .play } }
        .onAppear {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                guard preview.keyboardOpened, event.window === model.window else { return event }
                if event.keyCode == 36, let focusedAction {
                    if focusedAction == .play { showingPlay() } else { preview.dismiss(); model.openDetails(item) }
                    return nil
                }
                guard event.keyCode == 48 else { return event }
                if item.extraType == nil && focusedAction == .play && !event.modifierFlags.contains(.shift) { focusedAction = .info; return nil }
                if focusedAction == .info && event.modifierFlags.contains(.shift) { focusedAction = .play; return nil }
                return event // Leave the preview normally; it is never a focus trap.
            }
        }.onDisappear { if let keyMonitor { NSEvent.removeMonitor(keyMonitor) } }
    }
    private func showingPlay() { preview.dismiss(); model.play(item) }
}

private struct ExtraCard: View {
    @ObservedObject var model: AppModel
    let item: MediaItem
    let width: CGFloat
    let context: String
    @FocusState private var focused: Bool
    @State private var hovered = false
    @State private var focusID = UUID().uuidString
    private var bookmark: String { context + "|" + item.id }

    private var watched: Bool { model.played[item.id] ?? item.isPlayed }

    private func play() {
        model.focusBookmarks[model.bookmarkKey] = bookmark
        model.playExtra(item)
    }

    var body: some View {
        Button(action: play) {
            VStack(alignment: .leading, spacing: 8) {
                ArtworkView(api: model.api, item: item, width: Int(width * 2), ownArtworkOnly: true)
                    .frame(width: width, height: width * 9 / 16).clipped().cornerRadius(Brand.cardRadius)
                    .overlay(alignment: .bottomTrailing) {
                        if watched {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundColor(Brand.green)
                                .background(Circle().fill(Brand.background))
                                .padding(8)
                                .accessibilityHidden(true)
                        }
                    }
                    .overlay(RoundedRectangle(cornerRadius: Brand.cardRadius)
                        .stroke(focused ? Brand.green : .white.opacity(hovered ? 0.5 : 0), lineWidth: focused ? 2 : 1))
                Text(item.name).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                if let duration = item.extraDuration { Text(duration).font(Brand.metadata).foregroundColor(Brand.muted).monospacedDigit() }
            }.frame(width: width, alignment: .leading)
        }.buttonStyle(QuietButtonStyle()).focusable().focused($focused).modifier(NoNativeFocusRing())
            .disabled(!item.isPlayable)
            .help(item.name)
            .accessibilityLabel([item.name, item.extraCategory.clipLabel, item.extraDuration].compactMap { $0 }.joined(separator: ", "))
            .accessibilityValue(watched ? "Watched" : "Unwatched")
            .onHover { hovered = $0 }
            .onChange(of: focused) { value in
                if value {
                    model.clearCardFocus()
                    model.focusedExtra = (focusID, model.bookmarkKey, play)
                    model.focusBookmarks[model.bookmarkKey] = bookmark
                } else { clearFocus() }
            }
            .onAppear { if model.focusBookmarks[model.bookmarkKey] == bookmark { focused = true } }
            .onDisappear { clearFocus() }
            .contextMenu {
                Button(watched ? "Mark Unwatched" : "Mark Watched") { model.togglePlayed(item) }
            }
    }

    private func clearFocus() {
        if model.focusedExtra?.key == focusID { model.focusedExtra = nil }
    }
}

private struct ExtrasGridView: View {
    @ObservedObject var model: AppModel
    let grid: ExtrasGrid
    @Environment(\.browserWidth) private var width
    var body: some View {
        let margin = Brand.margin(width)
        let available = max(1, width - 2 * margin - 16)
        let count = max(1, Int((available + Brand.gap) / (216 + Brand.gap)))
        let cardWidth = (available - CGFloat(count - 1) * Brand.gap) / CGFloat(count)
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text(grid.category.title).font(Brand.page).accessibilityAddTraits(.isHeader)
                Text(grid.origin.label).foregroundColor(Brand.muted)
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(cardWidth), spacing: Brand.gap, alignment: .topLeading), count: count),
                          alignment: .leading, spacing: 24) {
                    ForEach(grid.items) { item in
                        ExtraCard(model: model, item: item, width: cardWidth, context: grid.key)
                    }
                }
            }.padding(.horizontal, margin).padding(.vertical, 24)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(ScrollBookmark(model: model, key: grid.key))
        }
    }
}

private struct ContentRail: View {
    @ObservedObject var model: AppModel
    let title: String
    let items: [MediaItem]
    let style: CardStyle
    var destination: Screen?
    var inset: CGFloat?
    var loading = false
    var error: String?
    var loadMore: (() -> Void)?
    var retry: (() -> Void)?
    var extras: ExtrasGrid? = nil
    private var railKey: String { model.bookmarkKey + "|rail|" + (extras?.key ?? title) }
    @FocusState private var seeAllFocused: Bool
    private var seeAllBookmark: String { (extras?.key ?? title) + "|see-all" }
    @State private var seeAllFocusID = UUID().uuidString

    private func openAll(_ grid: ExtrasGrid) {
        model.focusBookmarks[model.bookmarkKey] = seeAllBookmark
        model.openExtrasGrid(grid)
    }

    private func clearSeeAllFocus() {
        if model.focusedExtra?.key == seeAllFocusID { model.focusedExtra = nil }
    }
    @Environment(\.browserWidth) private var windowWidth
    @State private var hovered = false
    @State private var start = 0
    @State private var previousIDs: [String] = []
    private enum RailArrow { case previous, next }
    @FocusState private var arrowFocus: RailArrow?
    private var margin: CGFloat { inset ?? Brand.margin(windowWidth) }
    private var width: CGFloat { style == .poster ? 158 : min(300, max(240, (windowWidth - margin * 2 - 48) / 4.3)) }
    var body: some View {
        if !items.isEmpty {
            ScrollViewReader { proxy in
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 8) {
                        if !title.isEmpty { Text(title).font(Brand.section) }
                        Spacer()
                        HStack(spacing: 0) {
                            Button {
                                let current = Int((model.scrollBookmarks[railKey]?.x ?? 0) / (width + Brand.gap))
                                start = max(0, current - 3)
                                withAnimation(Brand.spring(reduced: model.reduceMotion)) { proxy.scrollTo(items[start].id, anchor: .leading) }
                            } label: { Image(systemName: "chevron.left") }.help("Previous titles").accessibilityLabel("Previous titles").focused($arrowFocus,equals:.previous).modifier(NoNativeFocusRing()).disabled((model.scrollBookmarks[railKey]?.x ?? 0) < 1)
                            Button {
                                let current = Int((model.scrollBookmarks[railKey]?.x ?? 0) / (width + Brand.gap))
                                start = min(items.count - 1, current + 3)
                                withAnimation(Brand.spring(reduced: model.reduceMotion)) { proxy.scrollTo(items[start].id, anchor: .leading) }
                            } label: { Image(systemName: "chevron.right") }.help("Next titles").accessibilityLabel("Next titles").focused($arrowFocus,equals:.next).modifier(NoNativeFocusRing())
                        }.buttonStyle(IconStyle()).modifier(NoNativeFocusRing())
                        if let extras, extras.items.count > items.count {
                            Button("See All") { openAll(extras) }.buttonStyle(QuietButtonStyle()).font(.system(size: 13, weight: .semibold)).frame(height: 44)
                                .focusable().focused($seeAllFocused)
                                .onAppear { if model.focusBookmarks[model.bookmarkKey] == seeAllBookmark { seeAllFocused = true } }
                                .onChange(of: seeAllFocused) { value in
                                    if value {
                                        model.clearCardFocus()
                                        model.focusedExtra = (seeAllFocusID, model.bookmarkKey, { openAll(extras) })
                                    } else { clearSeeAllFocus() }
                                }
                                .onDisappear { clearSeeAllFocus() }
                                .accessibilityLabel("See all \(extras.category.title)")
                        } else if let destination {
                            Button("See All") { model.show(destination) }.buttonStyle(QuietButtonStyle()).font(.system(size: 13, weight: .semibold)).frame(height: 44)
                        }
                    }.padding(.horizontal, margin)
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(alignment: .top, spacing: Brand.gap) {
                            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                                Group {
                                    if let extras {
                                        ExtraCard(model: model, item: item, width: width, context: extras.key)
                                    } else {
                                        MediaCard(model: model, item: item, style: style, width: width, context: title)
                                    }
                                }.id(item.id).onAppear { if index >= items.count - 4 { loadMore?() } }
                            }
                            if loading { ProgressView().frame(width: 100, height: 130) }
                            if error != nil { Button("Retry") { retry?() }.buttonStyle(ActionStyle()).frame(width: 100, height: 130) }
                        }.padding(.horizontal, margin).padding(.vertical, 4)
                            .background(ScrollBookmark(model: model, key: railKey).id(railKey))
                    }
                }.contentShape(Rectangle()).onHover { hovered = $0 }
                .onAppear { previousIDs = items.map(\.id) }
                .onChange(of: items.map(\.id)) { ids in
                    let x = model.scrollBookmarks[railKey]?.x ?? 0
                    let index = Int(x / (width + Brand.gap))
                    if x > width, let id = previousIDs[safe: index], ids.contains(id) { proxy.scrollTo(id, anchor: .leading) }
                    previousIDs = ids
                }
            }
        }
    }
}
private struct MediaRail: View {
    @ObservedObject var model: AppModel
    let title: String
    let items: [MediaItem]
    let style: CardStyle
    var destination: Screen? = nil
    var rowKey: String? = nil
    var inset: CGFloat? = nil
    var body: some View {
        ContentRail(model: model, title: title, items: items, style: style, destination: destination, inset: inset,
                    loading: rowKey.map { model.homeRowLoading.contains($0) } ?? false,
                    error: rowKey.flatMap { model.homeRowErrors[$0] },
                    loadMore: { if let rowKey { model.loadHomeMore(rowKey) } },
                    retry: { if let rowKey { model.retryHomeMore(rowKey) } })
    }
}
private struct GenreRail: View {
    @ObservedObject var model: AppModel
    let kind: String
    let name: String
    var inset: CGFloat? = nil
    var parentID: String? = nil
    private var target: Screen {
        if let parentID { return .libraryGenre(libraryID: parentID, name: name) }
        return kind == "Original" ? .originalsGenre(name) : .genre(kind, name)
    }
    private var bucket: CatalogBucket { model.catalogs[target] ?? CatalogBucket() }
    @Environment(\.browserWidth) private var width
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if bucket.items.isEmpty && (bucket.phase == .idle || bucket.phase == .loading) {
                VStack(alignment: .leading, spacing: 12) {
                    Text(name).font(Brand.section)
                    ProgressView("Loading titles…").font(Brand.metadata)
                }.padding(.horizontal, inset ?? Brand.margin(width))
            }
            if case .failed = bucket.phase, !bucket.items.isEmpty { PhaseMessage(phase: bucket.phase) { model.loadCatalog(target, reset: true, pageSize: 18) } }
            ContentRail(model: model, title: name, items: bucket.items, style: .discovery, destination: target, inset: inset,
                        loading: bucket.loadingMore, error: bucket.moreError,
                        loadMore: { if bucket.hasMore && bucket.moreError == nil { model.loadCatalog(target, reset: false, pageSize: 18) } },
                        retry: { model.loadCatalog(target, reset: false, pageSize: 18) })
        }.task(id: target) { if bucket.phase == .idle { model.loadCatalog(target, reset: true, pageSize: 18) } }
    }
}

private struct PhaseMessage: View {
    let phase: LoadPhase
    let retry: () -> Void
    var body: some View {
        switch phase {
        case .loading: ProgressView("Loading titles…").tint(Brand.green).padding(40)
        case .empty: Text("No titles found.").foregroundColor(Brand.muted).padding(40)
        case .failed(let message): VStack(spacing: 12) { Text(message).foregroundColor(Brand.muted); Button("Retry", action: retry).buttonStyle(ActionStyle()) }.padding(40)
        default: EmptyView()
        }
    }
}

private struct HomeView: View {
    @ObservedObject var model: AppModel
    @Environment(\.browserWidth) private var width
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                if !model.heroItems.isEmpty { HeroView(model: model) }
                PhaseMessage(phase: model.homeDisplayPhase) { model.refreshContent() }
                MediaRail(model: model, title: "Continue Watching", items: model.resume, style: .landscape, rowKey: "resume")
                MediaRail(model: model, title: "Continue Listening", items: model.continueListening, style: .poster)
                MediaRail(model: model, title: "Next Up", items: model.nextUp, style: .landscape, rowKey: "next")
                if let row = model.watchRecommendations {
                    MediaRail(model: model, title: "Because you watched \(row.seed.name)",
                              items: row.items.filter { model.played[$0.id] != true }, style: .discovery)
                }
                MediaRail(model: model, title: "Recently Added Movies", items: model.latestMovies, style: .discovery, destination: .movies, rowKey: "movies")
                MediaRail(model: model, title: "Recently Added Shows", items: model.latestShows, style: .discovery, destination: .shows, rowKey: "shows")
                MediaRail(model: model, title: "Audiobooks", items: model.latestAudiobooks, style: .poster,
                          destination: model.audiobookLibraries.isEmpty ? nil : .audiobooks)
                MediaRail(model: model, title: "Collections", items: model.collections, style: .discovery, rowKey: "collections")
                if !model.libraryDestinations.isEmpty {
                    VStack(alignment: .leading, spacing: 16) {
                        Text("Libraries").font(Brand.section)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 180), spacing: 16)], spacing: 16) {
                            ForEach(model.libraryDestinations) { destination in
                                Button { model.show(destination.screen) } label: {
                                    Text(destination.name)
                                        .multilineTextAlignment(.leading)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }.buttonStyle(ActionStyle())
                            }
                        }
                    }.padding(.horizontal, Brand.margin(width))
                }
            }.padding(.top, model.heroItems.isEmpty ? 72 : 0)
                .padding(.bottom, 48).background(ScrollBookmark(model: model, key: "home"))
        }
    }
}

private struct HeroView: View {
    @ObservedObject var model: AppModel
    @Environment(\.browserWidth) private var width
    @Environment(\.browserHeight) private var height
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pointerInside = false
    @FocusState private var heroFocused: Bool
    var body: some View {
        if let item = model.heroItems[safe: model.heroIndex] {
            ZStack(alignment: .bottomLeading) {
                ZStack(alignment: .bottomLeading) {
                    GeometryReader { geo in
                        ArtworkView(api: model.api, item: item, type: "Backdrop", width: Int(geo.size.width * 2))
                            .frame(width: geo.size.width, height: geo.size.height).clipped()
                    }
                    LinearGradient(colors: [.clear, Brand.background.opacity(0.7), Brand.background], startPoint: .top, endPoint: .bottom)
                    LinearGradient(colors: [Brand.background.opacity(0.75), .clear], startPoint: .leading, endPoint: .trailing)
                    VStack(alignment: .leading, spacing: 12) {
                        Text("FEATURED ON PAKFLIX").font(.system(size: 11, weight: .semibold)).tracking(2).foregroundColor(Brand.muted)
                        if item.hasLogo {
                            ArtworkView(api: model.api, item: item, type: "Logo", width: 768)
                                .frame(width: 320, height: 110, alignment: .leading)
                                .accessibilityHidden(false).accessibilityLabel(item.name).accessibilityAddTraits(.isHeader)
                        } else { Text(item.name).font(.system(size: 36, weight: .bold)).lineLimit(2).frame(maxWidth: 480, alignment: .leading) }
                        HStack(spacing: 10) {
                            if let year = item.year { Text(String(year)) }
                            if !item.rating.isEmpty { Text(item.rating) }
                            if item.runtimeMinutes > 0 { Text("\(item.runtimeMinutes) min") }
                        }.font(Brand.metadata).foregroundColor(Brand.muted)
                        Text(item.overview).font(Brand.body).lineSpacing(3).lineLimit(height < 650 ? 2 : 3).frame(maxWidth: 480, alignment: .leading)
                        HStack(spacing: 12) {
                            Button { model.play(item) } label: { Label(item.resumeTicks > 0 || (item.kind == "Series" && model.resume.contains { $0.seriesID == item.id }) ? "Resume" : "Play", systemImage: "play.fill").frame(minWidth: 86) }
                                .buttonStyle(ActionStyle(prominent: true)).focusable().focused($heroFocused)
                            Button { model.openDetails(item) } label: { Label("More Info", systemImage: "info.circle") }.buttonStyle(ActionStyle()).focusable().focused($heroFocused)
                        }
                    }.padding(Brand.margin(width)).padding(.top,72).padding(.bottom, 8)
                }.id(item.id).transition(.opacity)
                HStack(spacing: 0) {
                    Button { model.moveHero(-1) } label: { Image(systemName: "chevron.left") }.accessibilityLabel("Previous featured title")
                    Text("\(model.heroIndex + 1) / \(model.heroItems.count)").font(Brand.metadata.monospacedDigit()).frame(width: 48)
                    Button { model.moveHero(1) } label: { Image(systemName: "chevron.right") }.accessibilityLabel("Next featured title")
                }.buttonStyle(IconStyle()).modifier(FloatingSurface())
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing).padding(Brand.margin(width))
            }.frame(height: min(440, max(360, height * 0.52)))
             .animation(.easeInOut(duration: reduceMotion ? Brand.pressDuration : Brand.heroDuration), value: model.heroIndex)
             .onHover { pointerInside = $0; model.heroHovered = $0 || heroFocused }
             .onChange(of: heroFocused) { model.heroHovered = $0 || pointerInside }
             .onDisappear { model.heroHovered = false }
        }
    }
}

private struct CatalogView: View {
    @ObservedObject var model: AppModel
    let target: Screen
    @State private var pageSize = 42
    @State private var folderNames: [String: String] = [:]
    @State private var collectionNames: [String: [String]] = [:]
    @State private var narrator: String?
    private var isAudiobook: Bool { model.isAudiobookCatalog(target) }
    private var videoKind: String? {
        if target == .movies { return "Movie" }
        if target == .shows { return "Series" }
        return model.library(for: target)?.catalogKind
    }
    private var hasVideoFilters: Bool {
        if case .libraryGenre = target { return false }
        return videoKind == "Movie" || videoKind == "Series"
    }
    private var grouping: AudiobookGrouping { isAudiobook ? model.audiobookGrouping : .title }
    private var title: String {
        if case .libraryGenre(_, let name) = target { return name }
        if case .facet(let facet, _) = target { return facet.title }
        if let destination = model.libraryDestinations.first(where: { $0.screen == target }) { return destination.name }
        switch target { case .collections: return "Collections"; case .audiobooks: return "Audiobooks"; case .movies: return "Movies"; case .shows: return "TV Shows"; case .originals: return "PAKFLIX Originals"; case .genre(_, let name), .originalsGenre(let name): return name; case .search: return "Search Results"; default: return "Titles" }
    }
    private var narrators: [String] { Array(Set(bucket.items.flatMap { model.audiobookNarrators($0) })).sorted() }
    private var bucket: CatalogBucket { model.catalogs[target] ?? CatalogBucket() }
    private var options: CatalogOptions { model.catalogOptions[target] ?? CatalogOptions() }
    var body: some View {
        GeometryReader { geometry in
            let margin = Brand.margin(geometry.size.width)
            let columns = max(3, Int((geometry.size.width - margin * 2 + 16) / 184))
            let cardWidth = (geometry.size.width - margin * 2 - CGFloat(columns - 1) * 16) / CGFloat(columns)
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    if target != .search {
                        HStack {
                            Text(title).font(Brand.page)
                            Spacer()
                            if isAudiobook {
                                audiobookFilters
                            } else if bucket.total > 0 { Text("\(bucket.total) titles").font(Brand.metadata).foregroundColor(Brand.muted) }
                        }
                    }
                    if case .facet(let facet, let currentID) = target {
                        Menu {
                            Button("All Libraries") { model.show(.facet(facet, libraryID: nil)) }
                            ForEach(model.libraries.filter { $0.catalogKind != nil && !$0.isPersonalMedia }) { library in
                                Button(library.name) { model.show(.facet(facet, libraryID: library.id)) }
                            }
                        } label: {
                            MenuLabel(title: model.libraries.first { $0.id == currentID }?.name ?? "All Libraries",
                                      symbol: "line.3.horizontal.decrease")
                        }.menuStyle(.borderlessButton).fixedSize()
                    }
                    if hasVideoFilters {
                        HStack(spacing: 16) {
                            HStack(spacing: 4) {
                                ForEach([false, true], id: \.self) { discover in
                                    Button { var next = options; next.discover = discover; model.setCatalogOptions(next, for: target) } label: {
                                        Text(discover ? "Discover" : "All Titles").padding(.horizontal, 14).frame(height: 34)
                                            .background(Capsule().fill(options.discover == discover ? Color.white.opacity(0.18) : .clear))
                                    }.buttonStyle(QuietButtonStyle()).focusable().accessibilityAddTraits(options.discover == discover ? .isSelected : [])
                                }
                            }.padding(4).modifier(FloatingSurface())
                            Spacer()
                            if !options.discover {
                                Menu {
                                    Toggle("All Genres", isOn: Binding(get: { options.genre == nil }, set: { if $0 { var next = options; next.genre = nil; model.setCatalogOptions(next, for: target) } }))
                                    ForEach(model.genres[target] ?? [], id: \.self) { genre in
                                        Toggle(genre, isOn: Binding(get: { options.genre == genre }, set: { if $0 { var next = options; next.genre = genre; model.setCatalogOptions(next, for: target) } }))
                                    }
                                } label: { MenuLabel(title: options.genre ?? "All Genres", symbol: "line.3.horizontal.decrease") }.menuStyle(.borderlessButton).padding(.horizontal, 12).frame(height: 40).modifier(FloatingSurface()).fixedSize().accessibilityLabel("Genre")
                                Menu {
                                    ForEach(CatalogSort.allCases, id: \.self) { sort in
                                        Toggle(sort.rawValue, isOn: Binding(get: { options.sort == sort }, set: { if $0 { var next = options; next.sort = sort; model.setCatalogOptions(next, for: target) } }))
                                    }
                                } label: { MenuLabel(title: options.sort.rawValue, symbol: "arrow.up.arrow.down") }.menuStyle(.borderlessButton).padding(.horizontal, 12).frame(height: 40).modifier(FloatingSurface()).fixedSize().accessibilityLabel("Sort")
                            }
                        }.font(Brand.metadata)
                    }
                    if options.discover, let videoKind, hasVideoFilters {
                        ForEach(model.genres[target] ?? [], id: \.self) { GenreRail(model: model, kind: videoKind, name: $0, inset: 0, parentID: model.library(for: target)?.id) }
                    } else {
                        if target == .originals {
                            MediaRail(model: model, title: "Featured Originals", items: Array(bucket.items.prefix(10)), style: .discovery, inset: 0)
                            MediaRail(model: model, title: "Original Movies", items: bucket.items.filter { $0.kind == "Movie" }, style: .discovery, inset: 0)
                            MediaRail(model: model, title: "Original Shows", items: bucket.items.filter { $0.kind == "Series" }, style: .discovery, inset: 0)
                            ForEach(Array((model.genres[.originals] ?? []).prefix(5)), id: \.self) { GenreRail(model: model, kind: "Original", name: $0, inset: 0) }
                            Text("All Originals").font(Brand.section)
                        }
                        if target == .search {
                            if !model.matchingFacets.isEmpty {
                                VStack(alignment: .leading, spacing: 12) {
                                    Text("Genres and Tags").font(Brand.section).accessibilityAddTraits(.isHeader)
                                    ForEach(model.matchingFacets) { facet in
                                        Button(facet.title) { model.show(.facet(facet, libraryID: nil)) }.buttonStyle(ActionStyle())
                                    }
                                }
                            }
                            peopleResults
                            if !bucket.items.isEmpty { Text("Titles").font(Brand.section).accessibilityAddTraits(.isHeader) }
                            if bucket.phase == .empty && model.peopleSearch.phase == .empty && model.matchingFacets.isEmpty && !model.facetsLoading {
                                Text("No titles, people, genres, or tags found.").foregroundStyle(Brand.muted)
                            }
                        } else if bucket.phase == .empty {
                            PhaseMessage(phase: bucket.phase) {}
                        }
                        if case .failed = bucket.phase {
                            PhaseMessage(phase: bucket.phase) { model.loadCatalog(target, reset: true, pageSize: pageSize) }
                        }
                        if bucket.phase == .loading { ProgressView(bucket.items.isEmpty ? "Loading titles…" : "Refreshing…").font(Brand.metadata).frame(maxWidth: .infinity) }
                        ForEach(AudiobookGrouping.sections(bucket.items.filter { item in narrator.map { model.audiobookNarrators(item).contains($0) } ?? true }, by: grouping, folders: folderNames, collections: collectionNames)) { section in
                            if grouping != .title { Text(section.name).font(Brand.section) }
                            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 16), count: columns), alignment: .leading, spacing: 24) {
                                ForEach(section.items) { item in
                                    MediaCard(model: model, item: item, style: .poster, width: cardWidth, context: grouping == .title ? "catalog" : section.name)
                                        .onAppear {
                                            if !isAudiobook, bucket.items.suffix(columns * 2).contains(where: { $0.id == item.id }),
                                               bucket.hasMore && bucket.moreError == nil {
                                                model.loadCatalog(target, reset: false, pageSize: pageSize)
                                            }
                                        }
                                }
                            }
                        }
                        if bucket.loadingMore { ProgressView("Loading more…").frame(maxWidth: .infinity).padding() }
                        if let error = bucket.moreError { HStack { Text(error).foregroundColor(Brand.muted); Button("Retry") { model.loadCatalog(target, reset: false, pageSize: pageSize) }.buttonStyle(ActionStyle()) } }
                    }
                }.padding(margin).background(ScrollBookmark(model: model, key: String(describing: target) + (isAudiobook ? "|\(grouping.rawValue)|\(model.audiobookSort.rawValue)" : options.discover ? "|discover" : "")))
            }
            .id("\(target)|\(options.discover)|\(options.genre ?? "")|\(options.sort)|\(grouping)|\(isAudiobook ? model.audiobookSort.rawValue : "")")
            .task(id: AudiobookGrouping.requestKey(grouping, ids: bucket.items.map(\.id))) {
                guard isAudiobook, let owner = model.api.context else { return }
                if grouping == .folder {
                    for id in Set(bucket.items.compactMap(\.audiobookParentID)).subtracting(folderNames.keys) {
                        guard let folder = try? await model.api.details(id, owner: owner), model.api.owns(owner), !Task.isCancelled else { continue }
                        folderNames[id] = folder.name
                    }
                } else if grouping == .collection, let memberships = try? await model.api.audiobookCollections(owner: owner),
                          model.api.owns(owner), !Task.isCancelled {
                    collectionNames = memberships
                }
            }
            .task(id: target) {
                pageSize = max(12, min(60, columns * max(3, Int(geometry.size.height / (cardWidth * 1.7)) * 2)))
                if bucket.phase == .idle { model.loadCatalog(target, reset: true, pageSize: pageSize) }
            }
        }
    }
    @ViewBuilder private var peopleResults: some View {
        let people = model.peopleSearch
        if !people.items.isEmpty {
            VStack(alignment: .leading, spacing: 16) {
                Text("People").font(Brand.section).accessibilityAddTraits(.isHeader)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 116), spacing: 16, alignment: .topLeading)],
                          alignment: .leading, spacing: 20) {
                    ForEach(people.items) { item in
                        PersonPortrait(model: model, person: MediaPerson(searchResult: item), section: "peopleSearch")
                    }
                }
            }
        }
        if case .failed = people.phase {
            PhaseMessage(phase: people.phase) { model.loadPeopleSearch() }
        } else if people.phase == .loading {
            ProgressView("Searching people…").font(Brand.metadata)
        }
    }

    private var audiobookFilters: some View {
        HStack(spacing: 10) {
            if !narrators.isEmpty {
                Menu {
                    Button("All Narrators") { narrator = nil }
                    ForEach(narrators, id: \.self) { name in Button(name) { narrator = name } }
                } label: { MenuLabel(title: narrator ?? "Narrator", symbol: "person") }
                    .menuStyle(.borderlessButton).padding(.horizontal, 12).frame(height: 40).modifier(FloatingSurface())
            }
            Menu {
                ForEach(AudiobookGrouping.allCases) { option in
                    Button { model.setAudiobookGrouping(option) } label: {
                        if grouping == option { Label(option.rawValue, systemImage: "checkmark") }
                        else { Text(option.rawValue) }
                    }
                }
            } label: { MenuLabel(title: "Group by " + grouping.rawValue, symbol: "line.3.horizontal.decrease") }
                .menuStyle(.borderlessButton).padding(.horizontal, 12).frame(height: 40).modifier(FloatingSurface())
            Menu {
                ForEach(CatalogSort.allCases, id: \.self) { option in
                    Button { model.setAudiobookSort(option) } label: {
                        if model.audiobookSort == option { Label(option.rawValue, systemImage: "checkmark") }
                        else { Text(option.rawValue) }
                    }
                }
            } label: { MenuLabel(title: model.audiobookSort.rawValue, symbol: "arrow.up.arrow.down") }
                .menuStyle(.borderlessButton).padding(.horizontal, 12).frame(height: 40).modifier(FloatingSurface())
        }.fixedSize()
    }

}

private struct SearchView: View {
    @ObservedObject var model: AppModel
    @Environment(\.browserWidth) private var width
    @FocusState private var searchFocused: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Search").font(Brand.page)
                Spacer()
                let total = (model.catalogs[.search]?.total ?? 0) + model.peopleSearch.total
                if total > 0 { Text(total == 1 ? "1 result" : "\(total) results").font(Brand.metadata).foregroundColor(Brand.muted) }
            }
                .padding(.horizontal, Brand.margin(width)).padding(.top, 24)
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(Brand.muted)
                    .accessibilityHidden(true)
                GlassSearchField(
                    text: Binding(get: { model.searchTerm }, set: { model.updateSearch($0) }),
                    focus: searchFocused, focusGeneration: model.searchFocusGeneration
                ).frame(height: 24)
                if !model.searchTerm.isEmpty {
                    Button {
                        model.updateSearch("")
                        model.searchFocusGeneration += 1
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(Brand.muted)
                    }.buttonStyle(.plain).accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 16).frame(height: 48).modifier(FloatingSurface())
            .frame(maxWidth: 680).frame(maxWidth: .infinity).padding(.horizontal, Brand.margin(width))
            if model.searchTerm.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { Spacer() }
            else { CatalogView(model: model, target: .search) }
        }.task { try? await Task.sleep(nanoseconds: 100_000_000); searchFocused = true }
        .onChange(of: model.searchFocusGeneration) { _ in DispatchQueue.main.async { searchFocused = true } }
    }
}

private struct DetailsView: View {
    @ObservedObject var model: AppModel
    @Environment(\.browserWidth) private var width
    @State private var synopsisExpanded = false
    private var margin: CGFloat { Brand.margin(width) }
    var body: some View {
        ScrollView {
            if let item = model.selectedItem {
                VStack(alignment: .leading, spacing: 32) {
                    detailHero(item)
                    VStack(alignment: .leading, spacing: 32) {
                        if case .failed = model.detailPhase { PhaseMessage(phase: model.detailPhase) { model.openDetails(item, preservePrevious: true) } }
                        metadata(item)
                        DetailFacets(model: model, item: item)
                        if !item.overview.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(item.overview).font(Brand.body).lineSpacing(4).lineLimit(synopsisExpanded ? nil : 4).frame(maxWidth: 760, alignment: .leading)
                                if item.overview.count > 260 { Button(synopsisExpanded ? "Show Less" : "Read More") { withAnimation(Brand.spring(reduced: model.reduceMotion)) { synopsisExpanded.toggle() } }.buttonStyle(QuietButtonStyle()).font(.system(size: 13, weight: .semibold)) }
                            }
                        }
                        if !item.sources.isEmpty || item.isPlayable || item.kind == "Series" {
                            VStack(alignment: .leading, spacing: 6) {
                                if !item.sources.isEmpty { SourceSummary(item: item) }
                                if item.isPlayable || item.kind == "Series" { MediaStorageLabel(model: model, item: item) }
                            }
                        }
                        if !item.externalLinks.isEmpty { HStack { ForEach(item.externalLinks, id: \.url) { link in Link(link.name,destination:link.url).buttonStyle(ActionStyle()) } } }
                        if !item.studios.isEmpty { Text("Studio  ·  \(item.studios.joined(separator: ", "))").font(Brand.metadata).foregroundColor(Brand.muted) }
                        if !model.episodes.isEmpty || !model.seasons.isEmpty { episodeSection }
                        if !model.collectionItems.isEmpty { MediaRail(model: model, title: "Titles in Collection", items: model.collectionItems, style: .discovery, inset: 0) }
                        if !item.people.isEmpty { peopleSection(item) }
                        if !item.chapters.isEmpty { chapterSection(item) }
                        extraSections(item)
                        if !model.similarItems.isEmpty { MediaRail(model: model, title: "You May Also Like", items: model.similarItems, style: .discovery, inset: 0) }
                    }.padding(.horizontal, margin).padding(.bottom, 48)
                }.background(ScrollBookmark(model: model, key: model.bookmarkKey))
            }
        }.onChange(of: model.selectedItem?.id) { _ in synopsisExpanded = false }
    }
    @ViewBuilder private func extraSections(_ item: MediaItem) -> some View {
        let isSeries = item.kind == "Series"
        let season = isSeries ? model.selectedSeasonDetails : nil
        let seasonIDs = Set(model.specialFeatures.map(\.id))
        let wide = isSeries ? model.showExtras.filter { !seasonIDs.contains($0.id) } : []
        let scoped = model.specialFeatures
        let scopedOrigin = ExtraOrigin(ownerID: season?.id ?? item.id,
                                      label: season.map { "\(item.name) · \($0.name)" } ?? item.name)
        let both = !wide.isEmpty && !scoped.isEmpty
        let hasError = [model.extrasPhase, model.showExtrasPhase].contains { if case .failed = $0 { return true }; return false }
        if !wide.isEmpty || !scoped.isEmpty || hasError {
            VStack(alignment: .leading, spacing: 20) {
                Text("Special Features").font(Brand.section).accessibilityAddTraits(.isHeader)
                if case .failed = model.showExtrasPhase {
                    Text("Show extras could not be loaded.").foregroundColor(Brand.muted)
                    Button("Retry Show Extras") { model.retryExtras(showWide: true) }.buttonStyle(ActionStyle())
                }
                if !wide.isEmpty {
                    if both { Text("Show Extras").font(.headline) }
                    extraRows(wide, origin: ExtraOrigin(ownerID: item.id, label: item.name))
                }
                if case .failed = model.extrasPhase {
                    Text(isSeries ? "Season extras could not be loaded." : "Special features could not be loaded.").foregroundColor(Brand.muted)
                    Button("Retry Special Features") { model.retryExtras(showWide: false) }.buttonStyle(ActionStyle())
                }
                if !scoped.isEmpty {
                    if both { Text(season?.name ?? "Season Extras").font(.headline) }
                    extraRows(scoped, origin: scopedOrigin)
                }
            }
        }
    }

    private func extraRows(_ items: [MediaItem], origin: ExtraOrigin) -> some View {
        let groups = Dictionary(grouping: uniqueItems(items), by: \.extraCategory)
        return ForEach(ExtraCategory.allCases, id: \.self) { category in
            if let clips = groups[category], !clips.isEmpty {
                let grid = ExtrasGrid(origin: origin, category: category, items: clips)
                ContentRail(model: model, title: category.title,
                            items: Array(clips.prefix(8)), style: .discovery, inset: 0, extras: grid).id(grid.key)
            }
        }
    }

    private func detailStateActions(_ item: MediaItem) -> some View {
        Group {
            Button { model.toggleFavorite(item) } label: { Label((model.favorites[item.id] ?? item.isFavorite) ? "Favorited" : "Add to Favorites", systemImage: (model.favorites[item.id] ?? item.isFavorite) ? "heart.fill" : "heart") }.buttonStyle(ActionStyle())
            Button { model.togglePlayed(item) } label: { Label((model.played[item.id] ?? item.isPlayed) ? "Watched" : "Mark Watched", systemImage: (model.played[item.id] ?? item.isPlayed) ? "checkmark.circle.fill" : "checkmark.circle") }.buttonStyle(ActionStyle())
        }
    }

    private func detailHero(_ item: MediaItem) -> some View {
        ZStack(alignment: .bottomLeading) {
            GeometryReader { geo in
                ArtworkView(api: model.api, item: item, type: !item.hasBackdrop ? "Primary" : "Backdrop", width: Int(geo.size.width * 2))
                    .frame(width: geo.size.width, height: geo.size.height).clipped()
            }
            LinearGradient(colors: [.clear, Brand.background.opacity(0.75), Brand.background], startPoint: .top, endPoint: .bottom)
            LinearGradient(colors: [Brand.background.opacity(0.65), .clear], startPoint: .leading, endPoint: .trailing)
            VStack(alignment: .leading, spacing: 16) {
                if item.hasLogo { ArtworkView(api: model.api, item: item, type: "Logo", width: 768).frame(width: 320, height: 110, alignment: .leading)
                                .accessibilityHidden(false).accessibilityLabel(item.name).accessibilityAddTraits(.isHeader) }
                else { Text(item.name).font(.system(size: 36, weight: .bold)).lineLimit(2).frame(maxWidth: 600, alignment: .leading) }
                if let tagline = item.taglines.first { Text(tagline).font(Brand.metadata.italic()).foregroundColor(Brand.muted) }
                if let playable = model.detailPlayable {
                    Button { model.play(playable) } label: { Label(playable.actionLabel, systemImage: "play.fill") }
                        .buttonStyle(ActionStyle(prominent: true))
                } else if item.kind == "Series" && model.detailPhase.isLoading { ProgressView("Finding your next episode…").font(Brand.metadata) }
                HStack(spacing: 12) {
                    if let trailer = model.localTrailers.first {
                        Button { model.playExtra(trailer) } label: { Label("Trailer", systemImage: "film") }.buttonStyle(ActionStyle())
                    } else if ["Movie", "Series"].contains(item.kind), let url = item.trailerLinks.first {
                        Link(destination: url) { Label("Trailer", systemImage: "arrow.up.right") }.buttonStyle(ActionStyle())
                    }
                    detailStateActions(item)
                }
            }.padding(margin)
        }.frame(height: width < 940 ? 320 : 380)
    }
    private func metadata(_ item: MediaItem) -> some View {
        var parts: [String] = []
        if let year = item.year { parts.append(String(year)) }
        if !item.rating.isEmpty { parts.append(item.rating) }
        if item.runtimeMinutes > 0 { parts.append("\(item.runtimeMinutes) min") }
        if let score = item.communityRating { parts.append(String(format: "★ %.1f", score)) }
        if let score = item.criticRating { parts.append(String(format:"Critics %.0f%%", score)) }
        return Text(parts.joined(separator: "  ·  ")).font(Brand.metadata).foregroundColor(Brand.muted)
    }
    private var episodeSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Episodes").font(Brand.section)
                Spacer()
                if !model.seasons.isEmpty {
                    Menu {
                        ForEach(model.seasons) { season in
                            Toggle(season.name, isOn: Binding(get: { model.selectedSeasonID == season.id }, set: { if $0 { Task { await model.showEpisodes(season) } } }))
                        }
                    } label: { MenuLabel(title: model.seasons.first(where: { $0.id == model.selectedSeasonID })?.name ?? "Choose Season", symbol: "rectangle.stack") }
                    .menuStyle(.borderlessButton).padding(.horizontal, 12).frame(height: 40).modifier(FloatingSurface()).fixedSize().accessibilityLabel("Season")
                }
            }
            if let season = model.selectedSeasonDetails {
                HStack(alignment:.top,spacing:16) {
                    ArtworkView(api:model.api,item:season,width:256).frame(width:72,height:108).clipped().cornerRadius(8)
                    VStack(alignment:.leading,spacing:8) {
                        Text("\(season.name) · \(season.childCount ?? model.episodes.count) episodes\(season.unplayedCount.map { " · \($0) unwatched" } ?? "")").font(.headline)
                        Text(season.overview).font(Brand.metadata).lineLimit(4)
                    }
                }
            }
            if model.seasonPhase == .loading { ProgressView("Loading episodes…").font(Brand.metadata) }
            if case .failed = model.seasonPhase { PhaseMessage(phase: model.seasonPhase) { if let season = model.seasons.first(where: { $0.id == model.selectedSeasonID }) { Task { await model.showEpisodes(season) } } } }
            if model.seasonPhase == .empty { Text("No episodes in this season.").foregroundColor(Brand.muted) }
            ForEach(model.episodes) { episode in
                Button { model.play(episode) } label: {
                    HStack(alignment: .top, spacing: 16) {
                        ArtworkView(api: model.api, item: episode, width: 512)
                            .frame(width: width < 940 ? 160 : 192, height: width < 940 ? 90 : 108).clipped().cornerRadius(Brand.cardRadius)
                        VStack(alignment: .leading, spacing: 7) {
                            HStack {
                                Text("\(episode.indexNumber.map(String.init) ?? ""). \(episode.name)").font(.system(size: 15, weight: .semibold)).lineLimit(2)
                                Spacer()
                                if model.played[episode.id] ?? episode.isPlayed { Label("Watched", systemImage: "checkmark.circle.fill").labelStyle(.iconOnly).foregroundColor(Brand.green) }
                            }
                            HStack(spacing: 12) {
                                if episode.runtimeMinutes > 0 { Text("\(episode.runtimeMinutes) min") }
                                if let score = episode.communityRating { Text(String(format: "★ %.1f", score)) }
                                if episode.resumeTicks > 0 { Text("Resume").fontWeight(.semibold) }
                            }.font(Brand.metadata).foregroundColor(Brand.muted)
                            Text(episode.overview).font(Brand.metadata).foregroundColor(Brand.muted).lineLimit(3)
                            if episode.runtimeTicks > 0 && episode.resumeTicks > 0 { WatchProgress(fraction: Double(episode.resumeTicks) / Double(episode.runtimeTicks)) }
                        }
                    }.padding(12).modifier(FloatingSurface())
                }.buttonStyle(QuietButtonStyle()).help(episode.actionLabel)
                 .contextMenu {
                    Button("More Info") { model.openDetails(episode) }
                    Button((model.played[episode.id] ?? episode.isPlayed) ? "Mark Unwatched" : "Mark Watched") { model.togglePlayed(episode) }
                 }
            }
        }
    }
    private func peopleSection(_ item: MediaItem) -> some View {
        VStack(alignment: .leading, spacing: 28) {
            portraits("Cast", people: item.cast)
            portraits("Guest Stars", people: item.guestStars)
            portraits("Crew", people: item.crew)
        }
    }
    @ViewBuilder private func portraits(_ title: String, people: [MediaPerson]) -> some View {
        if !people.isEmpty {
            VStack(alignment: .leading, spacing: 16) {
                Text(title).font(Brand.section)
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 16) {
                        ForEach(people) { person in
                            PersonPortrait(model: model, person: person, section: title)
                        }
                    }.background(ScrollBookmark(model: model, key: model.bookmarkKey + "|people|" + title))
                }
            }
        }
    }
    private func chapterSection(_ item: MediaItem) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Chapters").font(Brand.section)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 16) {
                    ForEach(item.chapters) { chapter in
                        Button { model.play(item, startSeconds: chapter.start) } label: {
                            VStack(alignment: .leading, spacing: 8) {
                                RemoteImage(request:model.api.imageRequest(path:"/Items/\(item.id)/Images/Chapter/\(chapter.index)?maxWidth=384&tag=\(chapter.imageTag ?? "")"), key:"\(item.id)|chapter|\(chapter.index)|\(chapter.imageTag ?? "")", namespace:model.api.cacheNamespace ?? "",context:model.api.context).frame(width:192,height:108).clipped().cornerRadius(8)
                                Text(chapter.name).font(.system(size: 14, weight: .semibold)).lineLimit(2)
                                Text(playbackTime(chapter.start)).font(Brand.metadata.monospacedDigit()).foregroundColor(Brand.muted)
                            }.frame(width:192,alignment:.leading).padding(12).modifier(FloatingSurface())
                        }.buttonStyle(QuietButtonStyle()).accessibilityLabel("Play chapter \(chapter.name) at \(playbackTime(chapter.start))")
                    }
                }.background(ScrollBookmark(model: model, key: model.bookmarkKey + "|chapters"))
            }
        }
    }
}

private struct PlayerView: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var player: PlayerHost
    @State private var showDiagnostics = false
    @State private var seeking = false
    @State private var controlsHovered = false
    @State private var seekValue = 0.0
    @State private var hoverTime: Double?
    @StateObject private var interaction = PlayerInteractionController()
    private enum PlayerControl: Hashable { case position, rewind, play, forward, volume, audio, subtitles, settings }
    @FocusState private var focusedControl: PlayerControl?
    @ObservedObject private var input = InputModality.shared
    private var controlFocused: Bool { focusedControl != nil && input.keyboard }
    @State private var keyMonitor: Any?
    @State private var pointerMonitor: Any?

    private var showsControls: Bool { interaction.visible || player.isPaused || model.playbackLoading || seeking || controlFocused }

    init(model: AppModel) { self.model = model; player = model.player }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            PlayerSurface(host: player).ignoresSafeArea()
            if let feedback = interaction.feedback {
                Text(feedback).font(.system(size: 18, weight: .semibold)).padding(.horizontal, 22).padding(.vertical, 14)
                    .background(.black.opacity(0.65)).cornerRadius(Brand.controlRadius).allowsHitTesting(false)
            }
            Color.clear.contentShape(Rectangle())
                .gesture(TapGesture(count: 2).exclusively(before: TapGesture(count: 1)).onEnded { gesture in
                    showControlsTemporarily()
                    focusedControl = nil
                    switch gesture {
                    case .first: player.view.window?.toggleFullScreen(nil)
                    case .second: player.toggle(); interaction.flash(player.isPaused ? "Paused" : "Playing")
                    }
                })
                .allowsHitTesting(!model.playbackLoading)
            if model.playbackLoading {
                VStack(spacing: 13) {
                    ProgressView().controlSize(.large).tint(Brand.green)
                    Text(model.showPreparation ? "Preparing media on server…" : "Opening title…").font(.headline)
                    Text(model.startupStage).font(.caption).foregroundColor(Brand.muted)
                    if !model.startupDetail.isEmpty { Text(model.startupDetail).font(.caption).foregroundColor(Brand.muted) }
                    if model.showPreparation {
                        HStack {
                            Button("Cancel") { model.back() }.buttonStyle(ActionStyle())
                            Button("Retry") {
                                if let item = model.requestedItem { model.play(item) }
                            }.buttonStyle(ActionStyle(prominent: true))
                        }
                    }
                }.padding(25).modifier(FloatingSurface())
            } else if player.isBuffering { ProgressView().controlSize(.large).tint(Brand.green) }
            VStack {
                HStack(spacing: 16) {
                    Button { model.back() } label: { Image(systemName: "chevron.left").font(.title2) }.buttonStyle(IconStyle()).help("Back to browsing").accessibilityLabel("Back to browsing")
                    VStack(alignment: .leading) {
                        Text(model.currentChoice?.item.name ?? "Loading…").font(.headline)
                        if let item = model.currentChoice?.item, let series = item.seriesName {
                            Text(item.kind == "Episode" && !item.episodeLabel.isEmpty ? "\(series) | \(item.episodeLabel)" : series)
                                .font(.caption).foregroundColor(Brand.muted)
                        }
                    }
                    Spacer()
                    Button { showDiagnostics.toggle() } label: { Image(systemName: "info.circle") }.buttonStyle(IconStyle()).help("Playback diagnostics").accessibilityLabel("Playback diagnostics")
                    Button { showControlsTemporarily(); NSApp.keyWindow?.toggleFullScreen(nil) } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }.buttonStyle(IconStyle()).help("Toggle fullscreen").accessibilityLabel("Toggle fullscreen")
                }.padding(24).background(LinearGradient(colors: [.black.opacity(0.8), .clear], startPoint: .top, endPoint: .bottom))
                    .opacity(showsControls ? 1 : 0).allowsHitTesting(showsControls).accessibilityHidden(!showsControls)
                if showDiagnostics { diagnostics.frame(maxWidth: .infinity, alignment: .trailing).padding(.trailing, 24) }
                Spacer()
                if !model.subtitleStatus.isEmpty {
                    HStack(spacing: 8) {
                        if model.subtitleLoading { ProgressView().controlSize(.small) }
                        Text(model.subtitleStatus).font(Brand.metadata).lineLimit(2)
                        if model.subtitleCanRetry { Button("Retry") { model.selectSubtitleStream(model.selectedSubtitleIndex) }.buttonStyle(ActionStyle()) }
                    }.padding(12).modifier(FloatingSurface()).frame(maxWidth: 520).padding(.horizontal, 24)
                }
                if let segment = model.activeSkipSegment {
                    Button(segment.type == "Intro" ? "Skip Intro" : "Skip Outro") { model.skipSegment() }
                        .buttonStyle(ActionStyle(prominent: true))
                        .frame(maxWidth: .infinity, alignment: .trailing).padding(24)
                }
                if model.showNextEpisode, let next = model.nextEpisode {
                    Button("Play Next: \(next.name)") { model.playNextEpisode() }
                        .buttonStyle(ActionStyle(prominent: true))
                        .frame(maxWidth: .infinity, alignment: .trailing).padding(24)
                }
                if !player.error.isEmpty { Text(player.error).foregroundColor(.red).padding(10).background(.black.opacity(0.8)).cornerRadius(8) }
                controls.opacity(showsControls ? 1 : 0).allowsHitTesting(showsControls).accessibilityHidden(!showsControls)
            }
        }
        .modifier(PlaybackVolumeOverlay(player: player))
        .onHover { inside in
            if inside { showControlsTemporarily() }
            else { interaction.leave() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .pakflixDiagnostics)) { _ in showDiagnostics.toggle(); updateControlHold(); showControlsTemporarily() }
        .onChange(of: model.screen) { screen in if screen != .player { interaction.stop() } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in if model.screen == .player { showControlsTemporarily() } }
        .onChange(of: player.mediaAttemptID) { _, _ in
            hoverTime = nil
            seeking = false
            updateControlHold()
        }
        .onChange(of: player.position) { model.updateSegmentPosition($0) }
        .onChange(of: model.subtitleStatus) { _ in updateControlHold(); showControlsTemporarily() }
        .onChange(of: player.isPaused) { _ in showControlsTemporarily() }
        .onChange(of: model.playbackLoading) { _ in showControlsTemporarily() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { _ in showControlsTemporarily() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { _ in showControlsTemporarily() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in hoverTime = nil; seeking = false; updateControlHold(); interaction.suspend() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in hoverTime = nil; seeking = false; updateControlHold(); interaction.suspend() }
         .onChange(of: controlFocused) { focused in updateControlHold(); interaction.activity() }
        .onChange(of: seeking) { value in updateControlHold(); interaction.activity() }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { _ in hoverTime = nil; seeking = false; updateControlHold(); interaction.menuTracking(true) }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) { _ in interaction.menuTracking(false) }
        .onAppear {
            interaction.window = player.view.window
            interaction.canHide = { model.screen == .player && !player.isPaused && !model.playbackLoading }
            interaction.start()
            installKeys(); installPointerMonitor(); showControlsTemporarily()
        }
        .onDisappear {
            hoverTime = nil; seeking = false; controlsHovered = false; focusedControl = nil
            interaction.stop()
            if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }; keyMonitor = nil
            if let pointerMonitor { NSEvent.removeMonitor(pointerMonitor) }; pointerMonitor = nil
        }
    }

    private var displayedPosition: Double { seeking ? seekValue : player.position }
    private var chapterName: String? { model.currentChoice?.item.chapters.filter { $0.start <= displayedPosition }.max { $0.start < $1.start }?.name }
    private var controls: some View {
        VStack(spacing: 8) {
            Timeline(value:displayedPosition,duration:player.duration,focused:input.keyboard && focusedControl == .position,
                     changed:{ seekValue = $0; seeking = true; updateControlHold() },
                     committed:{ player.seek($0); seeking = false; hoverTime = nil; updateControlHold(); showControlsTemporarily() },
                     hovered:{ hoverTime = $0; updateControlHold(); showControlsTemporarily() })
                .frame(height:28)
            HStack(spacing: 4) {
                Text(playbackTime(displayedPosition)).font(Brand.metadata.monospacedDigit()).frame(minWidth: 55)
                Button { player.seekBy(-10); interaction.flash("−10 seconds") } label: { Image(systemName: "gobackward.10") }
                    .help("Back 10 seconds (←)").accessibilityLabel("Back 10 seconds").focusable().focused($focusedControl, equals: .rewind).modifier(NoNativeFocusRing())
                Button { player.toggle(); interaction.flash(player.isPaused ? "Paused" : "Playing") } label: { Image(systemName: player.isPaused ? "play.fill" : "pause.fill").font(.title2) }
                    .help("Play / Pause (Space)").accessibilityLabel(player.isPaused ? "Play" : "Pause").focusable().focused($focusedControl, equals: .play).modifier(NoNativeFocusRing())
                Button { player.seekBy(10); interaction.flash("+10 seconds") } label: { Image(systemName: "goforward.10") }
                    .help("Forward 10 seconds (→)").accessibilityLabel("Forward 10 seconds").focusable().focused($focusedControl, equals: .forward).modifier(NoNativeFocusRing())
                Text("−" + playbackTime(max(0, player.duration - displayedPosition))).font(Brand.metadata.monospacedDigit()).frame(minWidth: 60).accessibilityLabel("Time remaining").accessibilityValue(playbackTime(max(0, player.duration - displayedPosition)))
                Spacer(minLength: 12)
                Image(systemName: "speaker.wave.2").accessibilityHidden(true).padding(.trailing, 4)
                Slider(value: Binding(get: { Double(player.volume) }, set: { player.setVolume(Int($0)) }), in: 0...100).frame(width: 80).tint(Brand.green)
                    .focusable().focused($focusedControl, equals: .volume).modifier(NoNativeFocusRing()).accessibilityLabel("Volume")
                NativePlayerMenu(kind: .audio, model: model, player: player, interaction: interaction, focused: focusedControl == .audio).frame(width: 44, height: 44)
                NativePlayerMenu(kind: .subtitles, model: model, player: player, interaction: interaction, focused: focusedControl == .subtitles).frame(width: 44, height: 44)
                NativePlayerMenu(kind: .settings, model: model, player: player, interaction: interaction, focused: focusedControl == .settings).frame(width: 44, height: 44)
            }.buttonStyle(IconStyle()).font(.system(size: 17))
        }.padding(.horizontal, 18).padding(.vertical, 12).modifier(FloatingSurface())
            .overlay(alignment:.topLeading) {
                if let target = hoverTime, let choice = model.currentChoice {
                    GeometryReader { geometry in
                        SeekArtwork(api:model.api,choice:choice,seconds:target)
                            .frame(width:260)
                            .offset(x:min(max(0,18 + (geometry.size.width-36) * target / max(1,player.duration)-130),max(0,geometry.size.width-260)))
                    }.allowsHitTesting(false).accessibilityHidden(true)
                }
            }

            .frame(maxWidth: 920).padding(.horizontal, 24).padding(.bottom, 24)
            .background(LinearGradient(colors: [.clear, .black.opacity(0.85)], startPoint: .top, endPoint: .bottom))
            .onHover { inside in controlsHovered = inside; updateControlHold(); interaction.activity() }
    }

    private var diagnostics: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Playback Diagnostics").font(.headline).foregroundColor(Brand.green)
            Text("Startup milestone: \(model.startupStage)")
            Text("Preview metadata: \(model.presentationStatus.isEmpty ? "Loading" : model.presentationStatus)")
            Text("PlaybackInfo: \(model.playbackInfoSeconds.map { String(format: "%.1fs", $0) } ?? "—")")
            Text("Media response: \(model.mediaResponseSeconds.map { String(format: "%.1fs", $0) } ?? "—")")
            Text("First frame: \(model.firstFrameSeconds.map { String(format: "%.1fs", $0) } ?? "—")")
            Text("Method: \(model.currentChoice?.method ?? "—")")
            Text("Source: \(model.currentChoice?.source.id ?? "—")")
            Text("Container: \(model.currentChoice?.source.container ?? "—")")
            Text("Video: \(player.videoCodec.isEmpty ? "—" : player.videoCodec)")
            Text("Pixel format: \(player.pixelFormat.isEmpty ? "—" : player.pixelFormat)")
            Text("Hardware decoding: \(player.hardwareDecoder.isEmpty || player.hardwareDecoder == "no" ? "No" : player.hardwareDecoder)")
            Text("Audio output: \(player.activeOutput.isEmpty ? "—" : player.activeOutput)")
            Text("Decoded layout: \(player.inputChannels.isEmpty ? "—" : player.inputChannels)")
            Text("mpv output layout: \(player.outputChannels.isEmpty ? "—" : player.outputChannels)")
            Text("Dropped frames: \(player.droppedFrames)")
            Text("Subtitle requested: \(model.selectedSubtitleIndex.map(String.init) ?? "Off") · active: \(model.activeSubtitleIndex.map(String.init) ?? "Off")")
            if let choice = model.currentChoice, choice.method == "Transcode" {
                Text("Transcode reasons: " + (choice.source.transcodeReasons.isEmpty ? "Not provided by server" : choice.source.transcodeReasons.joined(separator: ", ")))
                if let index = model.activeSubtitleIndex,
                   let stream = choice.source.streams.first(where: { $0.type == "Subtitle" && $0.index == index }),
                   SubtitleDeliveryRoute.resolve(stream, choice: choice) == .burnedIn { Text("Subtitle delivery: Server burn-in") }
            }
            Text("Display sleep prevention: \(player.sleepPrevention)")
            Text("Intent: \(player.playbackIntent) · transport: \(player.transportState)")
            Text("Power: \(player.powerTransitionReason)")
            Text("OS playback assertions: \(PlaybackPowerController.processAssertionCount().map(String.init) ?? "Unavailable")")
            Text("Jellyfin reporting: \(model.hasReportedPlayback ? model.lastReportError ?? "OK" : "Pending")")
        }.font(.system(size: 12, design: .monospaced)).padding(14).background(.black.opacity(0.82)).cornerRadius(9)
    }

    private func installKeys() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.window === player.view.window, !interaction.isMenuTracking, player.view.window?.attachedSheet == nil else { return event }
            showControlsTemporarily()
            if event.keyCode == 48 {
                let order: [PlayerControl] = [.position, .rewind, .play, .forward, .volume, .audio, .subtitles, .settings]
                let step = event.modifierFlags.contains(.shift) ? -1 : 1
                let index = focusedControl.flatMap { order.firstIndex(of: $0) } ?? (step > 0 ? -1 : 0)
                input.keyboard = true
                focusedControl = order[(index + step + order.count) % order.count]
                return nil
            }
            if controlFocused && event.keyCode != 53 { return event }
            if handleVolumeKey(event, player: player) { return nil }
            let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
            guard modifiers.isEmpty, !(event.window?.firstResponder is NSTextView) else { return event }
            switch event.keyCode {
            case 3:
                if !event.isARepeat { event.window?.toggleFullScreen(nil) }
                return nil
            case 34:
                if !event.isARepeat { showDiagnostics.toggle(); updateControlHold() }
                return nil
            case 49: player.toggle(); interaction.flash(player.isPaused ? "Paused" : "Playing"); return nil
            case 123: player.seekBy(-10); interaction.flash("−10 seconds"); return nil
            case 124: player.seekBy(10); interaction.flash("+10 seconds"); return nil
            case 53:
                if showDiagnostics { showDiagnostics = false }
                else if player.view.window?.styleMask.contains(.fullScreen) == true { player.view.window?.toggleFullScreen(nil) }
                else { model.back() }
                return nil
            default: return event
            }
        }
    }

    private func installPointerMonitor() {
        pointerMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged, .leftMouseDown, .scrollWheel]) { event in
            if event.window === player.view.window {
                if event.type == .leftMouseDown { input.keyboard = false; focusedControl = nil; updateControlHold() }
                showControlsTemporarily()
            }
            return event
        }
    }

    private func updateControlHold() { interaction.hold = seeking || hoverTime != nil || controlsHovered || controlFocused || showDiagnostics || !model.subtitleStatus.isEmpty }

    private func showControlsTemporarily() {
        interaction.window = player.view.window
        interaction.activity()
    }
}
