import AppKit
import Combine
import SwiftUI

@MainActor
final class AppCommandRouter: NSObject, NSMenuItemValidation, NSMenuDelegate {
    let model: AppModel
    weak var window: NSWindow?
    weak var audiobookControls: AudiobookMacControls?
    private let releaseUpdater = ReleaseUpdater()
    private weak var destinationsMenu: NSMenu?
    let preview: HoverPreview
    init(model: AppModel, preview: HoverPreview) { self.model = model; self.preview = preview }
    @objc func destination(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let tab = model.navigationTabs.first(where: { $0.id == id }) else { return }
        preview.dismiss()
        model.show(tab.screen)
    }
    @objc func search(_ sender: Any?) { preview.dismiss(); model.searchFocusPending = true; model.show(.search); model.searchFocusGeneration += 1 }
    @objc func back(_ sender: Any?) { preview.dismiss(); model.back() }
    @objc func fullscreen(_ sender: Any?) { window?.toggleFullScreen(nil) }
    @objc func toggle(_ sender: Any?) { if model.activeAudiobook != nil { model.toggleAudiobook() } else { model.player.toggle() } }
    @objc func rewind(_ sender: Any?) { if model.activeAudiobook != nil { model.audiobookSkip(backward: true) } else { model.player.seekBy(-10) } }
    @objc func forward(_ sender: Any?) { if model.activeAudiobook != nil { model.audiobookSkip(backward: false) } else { model.player.seekBy(10) } }
    @objc func floatingAudiobook(_ sender: Any?) { audiobookControls?.showFloatingPlayer() }
    @objc func volumeDown(_ sender: Any?) { model.player.adjustKeyboardVolume(by: -5) }
    @objc func volumeUp(_ sender: Any?) { model.player.adjustKeyboardVolume(by: 5) }
    @objc func toggleMute(_ sender: Any?) { model.player.toggleKeyboardMute() }
    @objc func diagnostics(_ sender: Any?) { NotificationCenter.default.post(name: .pakflixDiagnostics, object: nil) }
    @objc func refresh(_ sender: Any?) { model.refreshNavigation() }
    @objc func configureMediaStorage(_ sender: Any?) { preview.dismiss(); model.showingMediaStorageSettings = true }
    @objc func customizeNavigation(_ sender: Any?) { preview.dismiss(); model.customizingNavigation = true }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === destinationsMenu else { return }
        menu.removeAllItems()
        for (index, tab) in model.navigationTabs.enumerated() {
            let item = NSMenuItem(title: tab.name, action: #selector(destination(_:)), keyEquivalent: index < 9 ? String(index + 1) : "")
            item.target = self
            item.representedObject = tab.id
            item.state = model.isSelectedTab(tab.screen) ? .on : .off
            menu.addItem(item)
        }
    }
    @objc func showAbout(_ sender: Any?) {
        let credits = NSMutableAttributedString(string: "Developed by Aanish Farrukh (")
        credits.append(NSAttributedString(string: "sudoaanish", attributes: [
            .link: URL(string: "https://github.com/sudoaanish")!
        ]))
        credits.append(NSAttributedString(string: ")"))

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        credits.addAttributes([
            .paragraphStyle: paragraph,
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        ], range: NSRange(location: 0, length: credits.length))
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
    }

    @objc func help(_ sender: Any?) {
        let alert = NSAlert(); alert.messageText = "Welcome to PAKFLIX"
        alert.informativeText = "Command-F searches your library. The Go To menu lists navigation shortcuts. In the video player, Space plays or pauses, Left and Right skip ten seconds, F toggles fullscreen, and I opens diagnostics. Up and Down adjust player volume, and M toggles mute in video and audiobook playback. Tab moves between video controls. Escape closes a preview, exits fullscreen, or returns to browsing."
        if let window { alert.beginSheetModal(for: window) }
    }
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if [#selector(volumeUp(_:)), #selector(volumeDown(_:)), #selector(toggleMute(_:))].contains(item.action) {
            return model.screen == .player && model.player.mediaOpened && !model.playbackLoading
        }
        if item.action == #selector(diagnostics(_:)) { return model.screen == .player && model.activeAudiobook == nil }
        if item.action == #selector(floatingAudiobook(_:)) { return model.activeAudiobook != nil }
        if [#selector(toggle(_:)), #selector(rewind(_:)), #selector(forward(_:))].contains(item.action) { return (model.screen == .player || model.activeAudiobook != nil) && model.player.mediaOpened && !model.playbackLoading }
        if item.action == #selector(destination(_:)) || item.action == #selector(search(_:)) || item.action == #selector(customizeNavigation(_:)) || item.action == #selector(configureMediaStorage(_:)) {
            return model.session != nil && model.screen != .player
        }
        return true
    }
    func installMenus() {
        let main = NSMenu()
        func section(_ name: String) -> NSMenu { let parent = NSMenuItem(title: name, action: nil, keyEquivalent: ""); let menu = NSMenu(title: name); parent.submenu = menu; main.addItem(parent); return menu }
        @discardableResult func command(_ menu: NSMenu, _ title: String, _ action: Selector, _ key: String = "", modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key); item.target = self; item.keyEquivalentModifierMask = modifiers; menu.addItem(item); return item
        }
        let name = AppEnvironment.current.displayName
        let app = section(name)
        command(app, "About \(name)", #selector(showAbout(_:)))
        releaseUpdater?.addMenuItem(to: app)
        app.addItem(.separator())
        app.addItem(withTitle: "Hide \(name)", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let others = app.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h"); others.keyEquivalentModifierMask = [.command, .option]
        app.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        app.addItem(.separator()); app.addItem(withTitle: "Quit \(name)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let edit = section("Edit")
        for (name, selector, key) in [("Undo", "undo:", "z"), ("Redo", "redo:", "Z"), ("Cut", "cut:", "x"), ("Copy", "copy:", "c"), ("Paste", "paste:", "v"), ("Select All", "selectAll:", "a")] { edit.addItem(withTitle: name, action: NSSelectorFromString(selector), keyEquivalent: key) }
        let view = section("View")
        command(view, "Back", #selector(back(_:)), "[")
        command(view, "Search", #selector(search(_:)), "f")
        command(view, "Refresh", #selector(refresh(_:)), "r")
        view.addItem(.separator())
        command(view, "Customize Navigation Bar…", #selector(customizeNavigation(_:)))
        command(view, "Media Storage…", #selector(configureMediaStorage(_:)))
        let destinations = NSMenu(title: "Go To")
        destinations.delegate = self
        destinationsMenu = destinations
        view.addItem(withTitle: "Go To", action: nil, keyEquivalent: "").submenu = destinations
        view.addItem(.separator()); command(view, "Enter Full Screen", #selector(fullscreen(_:)), "f", modifiers: [.control, .command])
        let playback = section("Playback")
        command(playback, "Play / Pause", #selector(toggle(_:)), " ", modifiers: [])
        command(playback, "Skip Back (← in video player)", #selector(rewind(_:)))
        command(playback, "Skip Forward (→ in video player)", #selector(forward(_:)))
        playback.addItem(.separator())
        command(playback, "Raise Volume (↑)", #selector(volumeUp(_:)))
        command(playback, "Lower Volume (↓)", #selector(volumeDown(_:)))
        command(playback, "Mute / Unmute (M)", #selector(toggleMute(_:)))
        command(playback, "Toggle Fullscreen (F in video player)", #selector(fullscreen(_:)))
        command(playback, "Playback Diagnostics (I)", #selector(diagnostics(_:)))
        let windows = section("Window")
        windows.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windows.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windows.addItem(withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        command(windows, "Audiobook Mini-Player", #selector(floatingAudiobook(_:)))
        NSApp.windowsMenu = windows
        let helpMenu = section("Help"); command(helpMenu, "PAKFLIX Help", #selector(help(_:)))
        NSApp.helpMenu = helpMenu; NSApp.mainMenu = main
    }
}

struct FloatingNavigation: View {
    @ObservedObject var model: AppModel
    let router: AppCommandRouter
    let width: CGFloat
    var body: some View {
        GlassGroup {
            NavigationToolbarLayout(spacing: 12) {
                ToolbarBrand(model: model, router: router)
                    .padding(.horizontal, 12).frame(height: 52).modifier(FloatingSurface())
                ToolbarNavigation(model: model)
                    .padding(.horizontal, 16).frame(height: 52).modifier(FloatingSurface())
                ToolbarAccount(model: model, router: router)
                    .padding(.horizontal, 10).frame(height: 52).modifier(FloatingSurface())
            }
        }.padding(.horizontal, width < 940 ? 20 : 32).padding(.vertical, 10).frame(height: 72)
    }
}

private struct NavigationToolbarLayout: Layout {
    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        return CGSize(width: proposal.width ?? sizes.reduce(2 * spacing) { $0 + $1.width },
                      height: sizes.map(\.height).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 3 else { return }
        let leadingWidth = subviews[0].sizeThatFits(.unspecified).width
        let trailingWidth = subviews[2].sizeThatFits(.unspecified).width
        let left = bounds.minX + leadingWidth + spacing
        let right = bounds.maxX - trailingWidth - spacing
        let available = ProposedViewSize(width: max(0, right - left), height: bounds.height)
        let navigationWidth = subviews[1].sizeThatFits(available).width
        let origin = max(left, min(bounds.midX - navigationWidth / 2, right - navigationWidth))
        subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading, proposal: .unspecified)
        subviews[1].place(at: CGPoint(x: origin, y: bounds.midY), anchor: .leading, proposal: available)
        subviews[2].place(at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing, proposal: .unspecified)
    }
}

private struct ToolbarBrand: View {
    @ObservedObject var model: AppModel
    let router: AppCommandRouter
    var body: some View {
        HStack(spacing: 6) {
            Button { router.back(nil) } label: { Image(systemName: "chevron.left") }
                .buttonStyle(ToolbarIconStyle()).disabled(model.screen == .home).help("Back (⌘[)").accessibilityLabel("Back")
            Button { model.show(.home) } label: { Text("PAKFLIX").font(.system(size:17,weight:.semibold)).tracking(0.5).padding(.horizontal,6).frame(height:44) }.buttonStyle(QuietButtonStyle()).help("Home")
        }.frame(height: 44)
    }
}
private struct ToolbarNavigation: View {
    @ObservedObject var model: AppModel
    private var tabs: [NavigationTab] { model.navigationTabs }
    var body: some View {
        ViewThatFits(in: .horizontal) {
            tabStrip
            compactMenu(title: tabs.first { model.isSelectedTab($0.screen) }?.name ?? "More")
            compactMenu(title: "More")
        }.frame(height: 44)
    }

    private func compactMenu(title: String) -> some View {
        Menu {
            ForEach(tabs) { tab in
                Button(tab.name) { model.show(tab.screen) }
            }
        } label: {
            Text(title)
                .font(.system(size: 14, weight: .semibold)).lineLimit(1)
        }
        .menuStyle(.borderlessButton).fixedSize(horizontal: true, vertical: false)
    }

    private var tabStrip: some View {
        HStack(spacing: 5) {
            ForEach(tabs) { tab in
                Button { model.show(tab.screen) } label: {
                    let selected = model.isSelectedTab(tab.screen)
                    Text(tab.name).font(.system(size: 13, weight: .semibold))
                        .padding(.horizontal, 10).frame(height: 36)
                        .background(Capsule().fill(selected ? Color.white.opacity(0.13) : .clear))
                        .overlay(alignment: .bottom) {
                            if selected { Capsule().fill(Brand.green).frame(width: 18, height: 2) }
                        }
                }.buttonStyle(QuietButtonStyle()).help(tab.name)
            }
        }.fixedSize()
    }
}
private struct ToolbarAccount: View {
    @ObservedObject var model: AppModel
    let router: AppCommandRouter
    @State private var account = false
    private var connectionStatus: String {
        let phase = model.screen == .details ? model.detailPhase : model.screen == .home ? model.homePhase : model.catalogs[model.screen]?.phase ?? .loaded
        if phase == .loading { return "Refreshing content…" }
        if case .failed = phase { return "Refresh failed — Retry" }
        return !model.refreshStatus.isEmpty ? model.refreshStatus : "Connected"
    }
    var body: some View {
        HStack(spacing: 2) {
            Button { router.search(nil) } label: { Image(systemName: "magnifyingglass") }
                .buttonStyle(ToolbarIconStyle()).help("Search (⌘F)").accessibilityLabel("Search")
            Button { account.toggle() } label: {
                ArtworkView(api: model.api, item: nil, width: 96, userID: model.session?.userId,
                            fallbackText: String((model.session?.userName ?? "P").prefix(1)).uppercased())
                    .frame(width: 30, height: 30).clipShape(Circle())
            }.buttonStyle(ToolbarIconStyle()).accessibilityLabel("Account: \(model.session?.userName ?? "Profile")")
                .popover(isPresented: $account, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 12) {
                            ArtworkView(api: model.api, item: nil, width: 128, userID: model.session?.userId, fallbackText: String((model.session?.userName ?? "P").prefix(1)).uppercased()).frame(width: 44, height: 44).clipShape(Circle())
                            VStack(alignment: .leading, spacing: 4) {
                                Text(model.session?.userName ?? "Profile").font(.headline)
                                Text(model.session?.serverName ?? "Jellyfin").font(Brand.metadata).foregroundColor(Brand.muted)
                            }
                        }
                        Text(model.session?.serverUrl ?? "").font(Brand.metadata).foregroundColor(Brand.muted).lineLimit(1).truncationMode(.middle)
                        if model.session?.serverUrl.lowercased().hasPrefix("http://") == true {
                            Text("Unencrypted HTTP connection").font(Brand.metadata).foregroundColor(.orange)
                        }
                        Label(connectionStatus, systemImage: "network").font(Brand.metadata)
                        if let date = model.lastRefreshDate { Text("Updated " + date.formatted(date:.omitted,time:.shortened)).font(Brand.metadata).foregroundColor(Brand.muted) }
                        Divider()
                        GlassGroup { VStack(alignment:.leading,spacing:12) {
                        Button("Refresh Content") { model.refreshContent() }.buttonStyle(ActionStyle())
                        Button("Sign Out") { account = false; model.signOut() }.buttonStyle(ActionStyle())
                        } }
                    }.padding(18).frame(width: 240, alignment: .leading).preferredColorScheme(.dark)
                }
        }
    }
}
