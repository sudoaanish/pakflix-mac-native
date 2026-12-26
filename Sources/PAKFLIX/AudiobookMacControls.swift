import AppKit
import Combine
import MediaPlayer
import SwiftUI

@MainActor
final class AudiobookMacControls: NSObject {
    private let model: AppModel
    private var subscription: AnyCancellable?
    private var status: NSStatusItem?
    private let popover = NSPopover()
    private var showMenuBarPlayer: Bool {
        model.audiobookMenuBarEnabled
    }
    private var panel: NSPanel?
    private var commands: [(MPRemoteCommand, Any)] = []
    private var published = false

    init(model: AppModel) {
        self.model = model
        super.init()
        popover.behavior = .transient
        subscription = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()
            .sink { [weak self] _ in Task { @MainActor in self?.refresh() } }
    }

    @objc func showFloatingPlayer(_ sender: Any? = nil) {
        guard let item = model.activeAudiobook else { return }
        if panel == nil {
            let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 490, height: 76),
                                 styleMask: [.titled, .closable, .utilityWindow, .nonactivatingPanel],
                                 backing: .buffered, defer: false)
            window.title = "PAKFLIX Now Playing"
            window.isFloatingPanel = true
            window.hidesOnDeactivate = false
            window.isReleasedWhenClosed = false
            window.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
            window.center()
            panel = window
        }
        panel?.contentView = host(item)
        panel?.orderFrontRegardless()
    }

    @objc private func showPopover() {
        guard let button = status?.button, let item = model.activeAudiobook else { return }
        if popover.isShown { popover.performClose(nil); return }
        popover.contentViewController = NSHostingController(rootView:
            VStack(alignment: .trailing, spacing: 8) {
                AudiobookMiniControls(model: model, player: model.player, item: item)
                Button("Open Floating Player") { [weak self] in
                    self?.popover.performClose(nil)
                    self?.showFloatingPlayer()
                }.buttonStyle(QuietButtonStyle())
            }.padding(14).frame(width: 500).preferredColorScheme(.dark))
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }

    private func host(_ item: MediaItem) -> NSView {
        NSHostingView(rootView: AudiobookMiniControls(model: model, player: model.player, item: item)
            .padding(5).preferredColorScheme(.dark))
    }

    private var itemID: String?
    private var infoSignature: String?
    private func refresh() {
        guard let item = model.activeAudiobook, model.player.audioStarted, !model.player.endedNormally else {
            if let status { NSStatusBar.system.removeStatusItem(status); self.status = nil }
            if published {
                MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
                for (command, target) in commands { command.removeTarget(target) }
                commands.removeAll()
                published = false
            }
            infoSignature = nil
            if model.activeAudiobook == nil {
                popover.performClose(nil)
                panel?.orderOut(nil)
                itemID = nil
            }
            return
        }
        if !showMenuBarPlayer, let status {
            popover.performClose(nil)
            NSStatusBar.system.removeStatusItem(status)
            self.status = nil
        }
        if showMenuBarPlayer, status == nil {
            let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            status.button?.image = NSImage(systemSymbolName: "headphones", accessibilityDescription: "PAKFLIX Now Playing")
            status.button?.target = self
            status.button?.action = #selector(showPopover)
            self.status = status
        }
        if itemID != item.id {
            itemID = item.id
            if panel?.isVisible == true { panel?.contentView = host(item) }
            if popover.isShown { popover.performClose(nil) }
        }
        if !published { attachRemoteCommands(); published = true }
        let player = model.player
        let center = MPRemoteCommandCenter.shared()
        center.skipBackwardCommand.preferredIntervals = [NSNumber(value: model.skipInterval(backward: true))]
        center.skipForwardCommand.preferredIntervals = [NSNumber(value: model.skipInterval(backward: false))]
        let expectedRate = player.isPlaying && !player.isBuffering ? player.speed : 0
        let localCover = model.audiobookLocalCoverURL(item)
        let localRevision = try? localCover?.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        let artKey = "\(item.id)|\(model.audiobookCover(item)?.absoluteString ?? "")|\(localRevision?.timeIntervalSinceReferenceDate ?? 0)"
        if coverItemID != artKey {
            coverItemID = artKey
            cover = nil
            loadCover(item, key: artKey)
        }
        let signature = "\(artKey)|\(Int(player.position))|\(expectedRate)|\(Int(player.duration))"
        if infoSignature != signature {
            infoSignature = signature
            var info: [String: Any] = [
                MPMediaItemPropertyTitle: item.name,
                MPMediaItemPropertyArtist: item.artists.joined(separator: ", "),
                MPMediaItemPropertyPlaybackDuration: player.duration,
                MPNowPlayingInfoPropertyElapsedPlaybackTime: player.position,
                MPNowPlayingInfoPropertyPlaybackRate: expectedRate,
                MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue
            ]
            if let cover { info[MPMediaItemPropertyArtwork] = cover }
            MPNowPlayingInfoCenter.default().nowPlayingInfo = info
            MPNowPlayingInfoCenter.default().playbackState = expectedRate > 0 ? .playing : .paused
        }
    }

    private var coverItemID: String?
    private var cover: MPMediaItemArtwork?
    private func loadCover(_ item: MediaItem, key: String) {
        guard let owner = model.api.context, let namespace = model.api.cacheNamespace,
              let request = model.api.artworkRequest(item: item, type: "Primary", width: 256) else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let custom = model.audiobookCover(item)
            var data = model.audiobookLocalCoverURL(item).flatMap { try? Data(contentsOf: $0) }
            if data == nil, let custom {
                data = try? await ArtworkCache.shared.data(for: URLRequest(url: custom), namespace: "audible-cover")
            }
            if data == nil {
                data = try? await ArtworkCache.shared.data(for: request, namespace: namespace, context: owner)
            }
            guard let data, let image = NSImage(data: data), model.api.owns(owner), coverItemID == key else { return }
            cover = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
            infoSignature = nil
        }
    }

    private func attachRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        bind(center.togglePlayPauseCommand) { $0.toggleAudiobook() }
        bind(center.playCommand) { if $0.player.isPaused { $0.toggleAudiobook() } }
        bind(center.pauseCommand) { if !$0.player.isPaused { $0.toggleAudiobook() } }
        bind(center.skipBackwardCommand) { $0.audiobookSkip(backward: true) }
        bind(center.skipForwardCommand) { $0.audiobookSkip(backward: false) }
        bind(center.stopCommand) { $0.stopAudiobook() }
        let command = center.changePlaybackPositionCommand
        command.isEnabled = true
        let target = command.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let position = event.positionTime
            Task { @MainActor in
                guard let self, self.model.activeAudiobook != nil else { return }
                self.model.seekAudiobook(position)
            }
            return .success
        }
        commands.append((command, target))
    }

    private func bind(_ command: MPRemoteCommand, action: @escaping @MainActor (AppModel) -> Void) {
        command.isEnabled = true
        let target = command.addTarget { [weak self] _ in
            Task { @MainActor in
                guard let self, self.model.activeAudiobook != nil else { return }
                action(self.model)
            }
            return .success
        }
        commands.append((command, target))
    }
}
