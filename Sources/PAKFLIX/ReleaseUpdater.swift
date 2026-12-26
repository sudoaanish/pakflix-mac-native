#if canImport(Sparkle)
import AppKit
import Sparkle

@MainActor
final class ReleaseUpdater {
    private let controller: SPUStandardUpdaterController

    init?() {
        guard Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") is String,
              Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") is String else { return nil }
        controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
    }

    func addMenuItem(to menu: NSMenu) {
        let item = NSMenuItem(title: "Check for Updates…",
                              action: #selector(SPUStandardUpdaterController.checkForUpdates(_:)),
                              keyEquivalent: "")
        item.target = controller
        menu.addItem(item)
    }
}
#else
import AppKit

@MainActor
final class ReleaseUpdater {
    init?() { return nil }
    func addMenuItem(to menu: NSMenu) {}
}
#endif
