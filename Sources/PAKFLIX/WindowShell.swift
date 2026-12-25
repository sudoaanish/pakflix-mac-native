import AppKit
import Combine
import SwiftUI

@MainActor
final class AppCommandRouter: NSObject, NSMenuItemValidation {
    let model: AppModel
    weak var window: NSWindow?
    let preview: HoverPreview
    init(model: AppModel, preview: HoverPreview) { self.model = model; self.preview = preview }
    @objc func destination(_ sender: NSMenuItem) { preview.dismiss(); model.show([Screen.home, .originals, .movies, .shows][sender.tag]) }
    @objc func search(_ sender: Any?) { preview.dismiss(); model.searchFocusPending = true; model.show(.search); model.searchFocusGeneration += 1 }
    @objc func back(_ sender: Any?) { preview.dismiss(); model.back() }
    @objc func fullscreen(_ sender: Any?) { window?.toggleFullScreen(nil) }
    @objc func toggle(_ sender: Any?) { model.player.toggle() }
    @objc func rewind(_ sender: Any?) { model.player.seekBy(-10) }
    @objc func forward(_ sender: Any?) { model.player.seekBy(10) }
    @objc func refresh(_ sender: Any?) { model.refreshVisible() }
    @objc func help(_ sender: Any?) {
        let alert = NSAlert(); alert.messageText = "Welcome to PAKFLIX"
        alert.informativeText = "Command-F searches your library. Command-1 through Command-4 switch sections. Click video to play or pause; double-click it for fullscreen. Space plays or pauses, and arrow keys seek ten seconds. Escape closes a preview, exits fullscreen, or returns to browsing."
        if let window { alert.beginSheetModal(for: window) }
    }
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if [#selector(toggle(_:)), #selector(rewind(_:)), #selector(forward(_:))].contains(item.action) { return model.screen == .player && model.player.mediaOpened && !model.playbackLoading }
        if item.action == #selector(destination(_:)) || item.action == #selector(search(_:)) { return model.session != nil && model.screen != .player }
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
        let about = NSMenuItem(title: "About \(name)", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: ""); app.addItem(about)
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
        for (i, name) in ["Home", "Originals", "Movies", "TV Shows"].enumerated() { command(view, name, #selector(destination(_:)), String(i + 1)).tag = i }
        view.addItem(.separator()); command(view, "Enter Full Screen", #selector(fullscreen(_:)), "f", modifiers: [.control, .command])
        let playback = section("Playback")
        command(playback, "Play / Pause", #selector(toggle(_:)), " ", modifiers: [])
        command(playback, "Back 10 Seconds", #selector(rewind(_:)))
        command(playback, "Forward 10 Seconds", #selector(forward(_:)))
        let windows = section("Window")
        windows.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windows.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windows.addItem(withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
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
        GlassGroup { ZStack {
            HStack {
                ToolbarBrand(model:model,router:router).padding(.horizontal,12).frame(height:52).modifier(FloatingSurface())
                Spacer()
                ToolbarAccount(model:model,router:router).padding(.horizontal,10).frame(height:52).modifier(FloatingSurface())
            }
            ToolbarNavigation(model:model,compact:width < 940)
                .padding(.horizontal,16).frame(height:52).modifier(FloatingSurface())
        } }.padding(.horizontal,width < 940 ? 20 : 32).padding(.vertical,10).frame(height:72)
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
    let compact: Bool
    private let destinations: [Screen] = [.home, .originals, .movies, .shows]
    private let names = ["Home", "Originals", "Movies", "TV Shows"]
    var body: some View {
        Group {
            if compact {
                Menu {
                    ForEach(0..<4) { i in Button(names[i]) { model.show(destinations[i]) } }
                } label: { Text(names[destinations.firstIndex(of: model.navigationSection) ?? 0]).font(.system(size: 14, weight: .semibold)) }
                .menuStyle(.borderlessButton).frame(width: 155)
            } else {
                HStack(spacing: 5) {
                    ForEach(0..<4) { i in
                        Button { model.show(destinations[i]) } label: {
                            Text(names[i]).font(.system(size: 13, weight: .semibold)).padding(.horizontal, 10).frame(height: 36)
                                .background(Capsule().fill(model.navigationSection == destinations[i] ? Color.white.opacity(0.13) : .clear))
                                .overlay(alignment: .bottom) { if model.navigationSection == destinations[i] { Capsule().fill(Brand.green).frame(width: 18, height: 2) } }
                        }.buttonStyle(QuietButtonStyle()).help("\(names[i]) (⌘\(i + 1))")
                    }
                }
            }
        }.fixedSize().frame(height:44)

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
