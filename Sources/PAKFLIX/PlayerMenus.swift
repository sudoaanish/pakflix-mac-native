import AppKit
import SwiftUI

/// Menus are constructed once per opening, independently of timeline/render updates.
struct NativePlayerMenu: NSViewRepresentable {
    enum Kind { case audio, subtitles, settings }
    let kind: Kind
    let model: AppModel
    let player: PlayerHost
    let interaction: PlayerInteractionController
    var focused: Bool

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSButton {
        let symbol = kind == .audio ? "waveform" : kind == .subtitles ? "captions.bubble" : "gearshape"
        let button = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil)!, target: context.coordinator, action: #selector(Coordinator.open(_:)))
        button.focusRingType = .none; button.isBordered = false; button.imageScaling = .scaleProportionallyDown
        button.contentTintColor = .white; button.wantsLayer = true; button.layer?.cornerRadius = 10
        button.setAccessibilityLabel(kind == .audio ? "Audio track" : kind == .subtitles ? "Subtitles" : "Playback settings")
        button.toolTip = kind == .audio ? "Audio track" : kind == .subtitles ? "Subtitles" : "Playback settings"
        button.appearance = NSAppearance(named: .darkAqua)
        return button
    }
    func updateNSView(_ button: NSButton, context: Context) {
        context.coordinator.owner = self
        button.layer?.borderWidth = focused && InputModality.shared.keyboard ? 2 : 0
        button.layer?.borderColor = NSColor(red:56/255,green:176/255,blue:0,alpha:1).cgColor
        if focused && !context.coordinator.wasFocused && !interaction.isMenuTracking { button.window?.makeFirstResponder(button) }; context.coordinator.wasFocused = focused
    }

    @MainActor final class Coordinator: NSObject {
        var owner: NativePlayerMenu
        init(_ owner: NativePlayerMenu) { self.owner = owner }
        var wasFocused = false
        private var callbacks: [() -> Void] = []
        private func item(_ menu: NSMenu, _ title: String, checked: Bool = false, action: @escaping () -> Void) {
            let item = NSMenuItem(title: title, action: #selector(invoke(_:)), keyEquivalent: "")
            item.target = self; item.tag = callbacks.count; callbacks.append(action)
            item.state = checked ? .on : .off; menu.addItem(item)
        }
        private func text(_ menu: NSMenu, _ title: String) { let item = NSMenuItem(title: title, action: nil, keyEquivalent: ""); item.isEnabled = false; menu.addItem(item) }
        private func submenu(_ menu: NSMenu, _ title: String, build: (NSMenu) -> Void) {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let child = NSMenu(title: title); child.autoenablesItems = false; build(child); item.submenu = child; menu.addItem(item)
        }
        @objc func invoke(_ sender: NSMenuItem) { callbacks[sender.tag]() }
        @objc func open(_ sender: NSButton) {
            let model = owner.model, player = owner.player, interaction = owner.interaction
            callbacks = []
            let menu = NSMenu(); menu.autoenablesItems = false
            switch owner.kind {
            case .audio:
                for stream in model.currentChoice?.source.streams.filter({ $0.type == "Audio" }) ?? [] {
                    let active = player.audioTracks.first { ($0["selected"] as? NSNumber)?.boolValue == true }
                    let index = model.currentChoice?.method == "Direct Play" ? (active?["ff-index"] as? NSNumber)?.intValue : model.selectedAudioIndex ?? model.currentChoice?.audioIndex
                    item(menu, stream.title.isEmpty ? "\(stream.language) \(stream.codec)" : stream.title, checked: index == stream.index) { model.selectAudioStream(stream.index) }
                }
            case .subtitles:
                if let choice = model.currentChoice, let index = model.activeSubtitleIndex,
                   let stream = choice.source.streams.first(where: { $0.type == "Subtitle" && $0.index == index }),
                   SubtitleDeliveryRoute.resolve(stream, choice: choice) == .burnedIn {
                    text(menu, "Rendered by server (burned in)")
                }
                if !model.subtitleStatus.isEmpty {
                    text(menu, model.subtitleStatus)
                    if model.subtitleCanRetry { item(menu, "Retry Subtitle") { model.selectSubtitleStream(model.selectedSubtitleIndex) } }
                    menu.addItem(.separator())
                }
                item(menu, "Off", checked: model.selectedSubtitleIndex == nil) { model.selectSubtitleStream(nil) }
                for stream in model.currentChoice?.source.streams.filter({ $0.type == "Subtitle" }) ?? [] {
                    let title = (stream.title.isEmpty ? "\(stream.language) \(stream.codec)" : stream.title) + (model.subtitleLoading && model.selectedSubtitleIndex == stream.index ? " — Loading…" : "")
                    item(menu, title, checked: model.selectedSubtitleIndex == stream.index) { model.selectSubtitleStream(stream.index) }
                }
            case .settings:
                submenu(menu, "Audio Output") { child in
                    text(child, "Using: \(player.activeOutput)"); child.addItem(.separator())
                    for mode in ["Automatic", "AVFoundation", "CoreAudio"] { item(child, mode, checked: player.audioMode == mode) { model.changeAudioOutput(mode) } }
                }
                submenu(menu, "Quality") { child in
                    item(child, "Original", checked: model.qualityBitrate == nil) { model.changeQuality(nil) }
                    for rate in [20, 10, 5] { item(child, "\(rate) Mbps", checked: model.qualityBitrate == rate * 1_000_000) { model.changeQuality(rate * 1_000_000) } }
                }
                submenu(menu, "Speed") { child in
                    for speed in [0.75, 1.0, 1.25, 1.5, 2.0] { item(child, String(format: "%.2g×", speed), checked: player.speed == speed) { player.setSpeed(speed) } }
                }
                item(menu, "Repeat One", checked: model.repeatOne) { model.repeatOne.toggle() }
                item(menu, "Playback Diagnostics") { NotificationCenter.default.post(name: .pakflixDiagnostics, object: nil) }
            }
            interaction.menuTracking(true)
            defer { interaction.menuTracking(false) }
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 6), in: sender)
        }
    }
}

extension Notification.Name { static let pakflixDiagnostics = Notification.Name("PAKFLIX.ShowDiagnostics") }
