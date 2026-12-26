import AppKit
import SwiftUI

enum ResourceBundle {
    static var current: Bundle {
        Bundle.main.url(forResource: "app_logo", withExtension: "png") != nil ? .main : .module
    }
}

final class PAKFLIXApplicationDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow?
    private var router: AppCommandRouter?
    private var model: AppModel?
    private var audiobookControls: AudiobookMacControls?
    private var waitingForAudiobookStop = false
#if PAKFLIX_GATEWAY_TEST && PAKFLIX_SECURE_MEDIA_GATEWAY
    private var synthetic: GatewaySyntheticDriver?
#endif

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSLog("PAKFLIX: creating main window")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = AppEnvironment.current.displayName
        window.titlebarAppearsTransparent = true
        window.backgroundColor = NSColor(red: 11/255, green: 14/255, blue: 12/255, alpha: 1)
        window.styleMask.insert(.fullSizeContentView)
        window.minSize = NSSize(width: 760, height: 520)
        window.collectionBehavior = [.fullScreenPrimary]
        window.acceptsMouseMovedEvents = true
        let model: AppModel
#if PAKFLIX_GATEWAY_TEST && PAKFLIX_SECURE_MEDIA_GATEWAY
        if GatewaySyntheticDriver.requested { let driver=GatewaySyntheticDriver(); synthetic=driver; model=driver.model }
        else { model=AppModel() }
#else
        model=AppModel()
#endif
        model.window = window
        let preview = HoverPreview()
        let router = AppCommandRouter(model: model, preview: preview)
        router.window = window
        self.model = model; self.router = router
        audiobookControls = AudiobookMacControls(model: model)
        router.audiobookControls = audiobookControls
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = NSHostingView(rootView: RootView(model: model, preview: preview, router: router))
        window.titleVisibility = .visible
        router.installMenus()
        window.center()
        window.makeKeyAndOrderFront(nil)
        self.window = window
        NSApp.activate(ignoringOtherApps: true)
#if PAKFLIX_GATEWAY_TEST && PAKFLIX_SECURE_MEDIA_GATEWAY
        if let synthetic { Task { await synthetic.run() } }
#endif
        NSLog("PAKFLIX: window ready, visible=%d count=%d", window.isVisible ? 1 : 0, NSApp.windows.count)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            NSLog("PAKFLIX: active=%d hidden=%d key=%d frame=%@", NSApp.isActive ? 1 : 0, NSApp.isHidden ? 1 : 0, window.isKeyWindow ? 1 : 0, NSStringFromRect(window.frame))
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if waitingForAudiobookStop { return .terminateLater }
        guard let model, model.activeAudiobook != nil else { return .terminateNow }
        model.stopPlayback()
        guard let report = model.audiobookReportTail else { return .terminateNow }
        waitingForAudiobookStop = true
        Task { @MainActor in
            _ = await report.value
            finishTermination(sender)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            self?.finishTermination(sender)
        }
        return .terminateLater
    }

    private func finishTermination(_ sender: NSApplication) {
        guard waitingForAudiobookStop else { return }
        waitingForAudiobookStop = false
        sender.reply(toApplicationShouldTerminate: true)
    }

    func applicationWillTerminate(_ notification: Notification) { model?.stopPlayback() }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main
enum PAKFLIXApp {
    private static let delegate = PAKFLIXApplicationDelegate()

    static func main() {
        let app = NSApplication.shared
        do {
            try AppEnvironment.current.validateLaunch(info: Bundle.main.infoDictionary ?? [:])
            try AppEnvironment.current.recordQADiagnostics(info: Bundle.main.infoDictionary ?? [:])
        } catch {
            let alert = NSAlert(); alert.messageText = "PAKFLIX could not start safely"
            alert.informativeText = error.localizedDescription; alert.runModal()
            return
        }
        app.setActivationPolicy(.regular)
        app.delegate = delegate
        NSLog("PAKFLIX: application delegate installed")
        app.run()
    }
}
