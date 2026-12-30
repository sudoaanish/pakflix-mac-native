import AppKit
import SwiftUI

@MainActor final class InputModality: ObservableObject {
    static let shared = InputModality()
    @Published var keyboard = false
}

// Verified against Android TV res/values/colors.xml (the base PAKFLIX theme).
enum Brand {
    static let background = Color(red: 11/255, green: 14/255, blue: 12/255)
    static let surface = Color(red: 28/255, green: 38/255, blue: 32/255)
    static let elevated = Color(red: 38/255, green: 51/255, blue: 43/255)
    static let green = Color(red: 56/255, green: 176/255, blue: 0)
    static let muted = Color(nsColor: .secondaryLabelColor)
    static let body = Font.system(size: 15)
    static let metadata = Font.system(size: 13)
    static let section = Font.system(size: 22, weight: .bold)
    static let page = Font.system(size: 30, weight: .bold)
    static let cardRadius: CGFloat = 10
    static let controlRadius: CGFloat = 10
    static let panelRadius: CGFloat = 16
    static let pressDuration = 0.12
    static let previewDuration = 0.18
    static let heroDuration = 0.35
    static let navigationDuration = 0.3
    static let gap: CGFloat = 16
    static let sectionGap: CGFloat = 32
    static func margin(_ width: CGFloat) -> CGFloat { width < 940 ? 20 : width < 1500 ? 32 : 40 }
    static func spring(reduced: Bool) -> Animation { reduced ? .easeOut(duration: Brand.pressDuration) : .interactiveSpring(response: navigationDuration, dampingFraction: 1, blendDuration: 0.1) }
}

struct Wordmark: View {
    var width: CGFloat = 120
    var body: some View {
        if let url = ResourceBundle.current.url(forResource: "app_logo", withExtension: "png"), let image = NSImage(contentsOf: url) {
            Image(nsImage: image).resizable().scaledToFit().frame(width: width, height: width / 3.5)
                .accessibilityLabel("PAKFLIX")
        }
    }
}

struct ActionStyle: ButtonStyle {
    var prominent = false
    func makeBody(configuration: Configuration) -> some View { ActionChrome(configuration: configuration, prominent: prominent) }
}
private struct ActionChrome: View {
    let configuration: ButtonStyle.Configuration
    let prominent: Bool
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @ObservedObject private var input = InputModality.shared
    @Environment(\.isFocused) private var focused
    @State private var hovered = false
    var body: some View {
        configuration.label.font(.system(size: 14, weight: .semibold))
            .foregroundColor(prominent ? Color.black : Color.primary)
            .padding(.horizontal, 18).frame(height: 40)
            .modifier(ActionSurface(prominent: prominent, highlighted: configuration.isPressed || hovered))
            .overlay(RoundedRectangle(cornerRadius: Brand.controlRadius, style: .continuous)
                .stroke(Color.white.opacity(contrast == .increased ? 0.65 : hovered ? 0.3 : 0.12), lineWidth: 1))
            .overlay(RoundedRectangle(cornerRadius:Brand.controlRadius).stroke(input.keyboard && focused ? Brand.green : .clear,lineWidth:2))
            .opacity(enabled ? 1 : 0.4)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.98 : 1)
            .frame(minHeight: 44).contentShape(Rectangle()).onHover { hovered = $0 }
            .animation(.easeOut(duration: Brand.pressDuration), value: configuration.isPressed)
            .animation(.easeOut(duration: Brand.pressDuration), value: hovered)
    }
}

struct IconStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { IconChrome(configuration: configuration) }
}
private struct IconChrome: View {
    let configuration: ButtonStyle.Configuration
    @Environment(\.isEnabled) private var enabled
    @ObservedObject private var input = InputModality.shared
    @Environment(\.isFocused) private var focused
    @State private var hovered = false
    var body: some View {
        configuration.label.frame(width: 44, height: 44).contentShape(Rectangle())
            .background(Circle().fill(Color.white.opacity(configuration.isPressed ? 0.2 : hovered ? 0.1 : 0)))
            .overlay(RoundedRectangle(cornerRadius:Brand.controlRadius).stroke(input.keyboard && focused ? Brand.green : .clear,lineWidth:2))
            .opacity(enabled ? 1 : 0.4).onHover { hovered = $0 }
            .animation(.easeOut(duration: Brand.pressDuration), value: configuration.isPressed)
            .animation(.easeOut(duration: Brand.pressDuration), value: hovered)
    }
}

struct FloatingSurface: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduced
    @Environment(\.colorSchemeContrast) private var contrast
    @ViewBuilder func body(content: Content) -> some View {
        if reduced || contrast == .increased {
            content.background(RoundedRectangle(cornerRadius: Brand.panelRadius).fill(Brand.surface))
                .overlay(RoundedRectangle(cornerRadius: Brand.panelRadius).stroke(.white.opacity(0.65)))
        } else if #available(macOS 26, *) {
            content.glassEffect(.regular, in: RoundedRectangle(cornerRadius: Brand.panelRadius, style: .continuous))
        } else {
            content.background(RoundedRectangle(cornerRadius: Brand.panelRadius).fill(.regularMaterial))
                .overlay(RoundedRectangle(cornerRadius: Brand.panelRadius).stroke(.white.opacity(0.14)))
        }
    }
}

struct CardBoundsKey: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) { value.merge(nextValue(), uniquingKeysWith: { _, new in new }) }
}

@MainActor
final class HoverPreview: ObservableObject {
    enum Phase { case idle, opening, open, closing }
    @Published var item: MediaItem?
    @Published var anchorID: String?
    @Published var bounds: CGRect = .zero
    @Published var keyboardOpened = false
    @Published var phase: Phase = .idle
    @Published var pointerInput = true
    var sessionGeneration: UUID?
    var anchors: [String: CGRect] = [:]
    var items: [String:MediaItem] = [:]
    private var pendingAnchor: String?
    var panelBounds = CGRect.zero
    var browserOrigin: CGPoint = .zero
    private var opening: Task<Void,Never>?
    private var closing: Task<Void,Never>?
    private var pointer = CGPoint(x: -1000,y: -1000)
    func enter(_ item: MediaItem, anchor: String, keyboard: Bool = false) {
        if self.item != nil { return }
        if pendingAnchor == anchor && phase == .opening { return }
        opening?.cancel(); closing?.cancel(); pendingAnchor = anchor; phase = .opening
        opening = Task {
            if !keyboard { try? await Task.sleep(nanoseconds:350_000_000) }
            guard !Task.isCancelled, let rect = anchors[anchor] else { return }
            bounds = rect; anchorID = anchor; keyboardOpened = keyboard; self.item = item; phase = .open
        }
    }
    func leave() { if item == nil { opening?.cancel(); phase = .idle } }
    func panelHover(_ inside: Bool) { if inside { closing?.cancel(); phase = .open } }
    func trackPointer(_ point: CGPoint) {
        pointerInput = true; pointer = point
        if item == nil {
            if let source = anchors.first(where: { items[$0.key] != nil && $0.value.contains(point) }), let media = items[source.key] { enter(media,anchor:source.key) }
            else { opening?.cancel(); pendingAnchor = nil; phase = .idle }
            return
        }
        guard !keyboardOpened else { return }
        if bounds.contains(point) || panelBounds.insetBy(dx:-4,dy:-4).contains(point) { closing?.cancel(); phase = .open }
        else if phase != .closing {
            phase = .closing
            closing = Task { try? await Task.sleep(nanoseconds:150_000_000); if !Task.isCancelled { dismiss() } }
        }
    }
    func updateAnchors(_ next: [String:CGRect]) {
        anchors = next
        if let anchorID, let rect = next[anchorID], abs(rect.minY-bounds.minY)>2 || abs(rect.minX-bounds.minX)>2 { dismiss() }
    }
    func dismiss() { opening?.cancel(); closing?.cancel(); item = nil; pendingAnchor = nil; anchorID = nil; keyboardOpened = false; phase = .idle; panelBounds = .zero }
}

struct GlassGroup<Content: View>: View {
    @ViewBuilder var content: () -> Content
    var body: some View { if #available(macOS 26, *) { GlassEffectContainer(spacing:16) { content() } } else { content() } }
}

struct GlassSearchField: NSViewRepresentable {
    @Binding var text: String
    let focus: Bool
    var focusGeneration = 0
    var placeholder = "Movies, shows, episodes, audiobooks"
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(); field.placeholderString = placeholder; field.isBezeled = false; field.isBordered = false; field.drawsBackground = false
        field.cell?.usesSingleLineMode = true
        field.font = .systemFont(ofSize:16); field.textColor = .labelColor; field.focusRingType = .none
        field.delegate = context.coordinator; field.setAccessibilityLabel("Search library"); return field
    }
    func updateNSView(_ view: NSTextField, context: Context) {
        context.coordinator.parent = self
        if view.stringValue != text { view.stringValue = text }
        if focus && (context.coordinator.lastFocus != focusGeneration) { context.coordinator.lastFocus = focusGeneration; DispatchQueue.main.async { view.window?.makeFirstResponder(view) } }
    }
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: GlassSearchField
        var lastFocus: Int?
        init(_ parent: GlassSearchField) { self.parent = parent }
        func controlTextDidChange(_ obj: Notification) { if let view = obj.object as? NSTextField { parent.text = view.stringValue } }
    }
}

/// Native scroll bookmarks preserve both rails and vertical browsing without synthesizing gestures.
struct ScrollBookmark: NSViewRepresentable {
    let model: AppModel
    let key: String
    func makeNSView(context: Context) -> BookmarkView { BookmarkView(model: model, key: key) }
    func updateNSView(_ view: BookmarkView, context: Context) { view.attach() }
    static func dismantleNSView(_ view: BookmarkView, coordinator: ()) { view.detach() }
}
final class BookmarkView: NSView {
    weak var model: AppModel?
    let bookmarkKey: String
    let sessionGeneration: UUID
    private weak var scroll: NSScrollView?
    private var observer: NSObjectProtocol?
    private var restoring = false
    init(model: AppModel, key: String) { self.model = model; bookmarkKey = key; sessionGeneration = model.sessionGeneration; super.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError() }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); attach() }
    func attach() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.model?.sessionGeneration == self.sessionGeneration, self.observer == nil, let scroll = self.enclosingScrollView else { return }
            self.scroll = scroll; self.restoring = true
            if let point = self.model?.scrollBookmarks[self.bookmarkKey] {
                scroll.contentView.scroll(to: point); scroll.reflectScrolledClipView(scroll.contentView)
            }
            scroll.contentView.postsBoundsChangedNotifications = true
            self.observer = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: scroll.contentView, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.restoring, let scroll = self.scroll,
                          self.model?.sessionGeneration == self.sessionGeneration else { return }
                    self.model?.scrollBookmarks[self.bookmarkKey] = scroll.contentView.bounds.origin
                }
            }
            self.restoring = false
        }
    }
    func detach() { if let observer { NotificationCenter.default.removeObserver(observer) }; observer = nil }
    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }
}

enum CatalogSort: String, CaseIterable { case recent = "Recently Added", title = "Title A–Z", year = "Release Year"; var field: String { self == .recent ? "DateCreated" : self == .title ? "SortName" : "ProductionYear" }; var direction: String { self == .title ? "Ascending" : "Descending" } }
struct CatalogOptions: Equatable { var discover = false; var genre: String?; var sort: CatalogSort = .recent }

@MainActor
final class PlayerInteractionController: ObservableObject {
    @Published var visible = true
    @Published var feedback: String?
    var hold = false
    private(set) var active = false
    private var cursorHidden = false
    private var task: Task<Void, Never>?
    private var feedbackTask: Task<Void, Never>?
    private var menuDepth = 0
    private var generation = 0
    private let idleNanoseconds: UInt64
    private let setCursorHidden: (Bool) -> Void
    private let eligibleWindow: (() -> Bool)?
    var isMenuTracking: Bool { menuDepth > 0 }
    weak var window: NSWindow?
    var canHide: () -> Bool = { false }
    init(idleNanoseconds: UInt64 = 2_500_000_000,
         setCursorHidden: ((Bool) -> Void)? = nil,
         eligibleWindow: (() -> Bool)? = nil) {
        self.idleNanoseconds = idleNanoseconds
        self.setCursorHidden = setCursorHidden ?? { NSCursor.setHiddenUntilMouseMoves($0) }
        self.eligibleWindow = eligibleWindow
    }
    private var windowAllowsHide: Bool {
        if let eligibleWindow { return eligibleWindow() }
        guard NSApp.isActive, let window, window.isKeyWindow, let content = window.contentView else { return false }
        return content.bounds.contains(content.convert(window.mouseLocationOutsideOfEventStream, from: nil))
    }
    func start() { active = true; activity() }
    func activity() {
        guard active else { return }
        suspend()
        let token = generation
        task = Task { [weak self] in
            guard let delay = self?.idleNanoseconds else { return }
            do { try await Task.sleep(nanoseconds: delay) } catch { return }
            guard let self, !Task.isCancelled, self.active, self.generation == token,
                  !self.hold, self.menuDepth == 0, self.canHide(), self.windowAllowsHide else { return }
            withAnimation(.easeOut(duration: 0.2)) { self.visible = false }
            self.setCursorHidden(true); self.cursorHidden = true
        }
    }
    func menuTracking(_ tracking: Bool) {
        guard active else { return }
        menuDepth = max(0, menuDepth + (tracking ? 1 : -1)); activity()
    }
    func flash(_ text: String) {
        guard active else { return }
        feedbackTask?.cancel(); feedback = text; activity()
        feedbackTask = Task { [weak self] in try? await Task.sleep(nanoseconds: 800_000_000); if !Task.isCancelled { self?.feedback = nil } }
    }
    func restoreCursor() {
        // Unlike hide()/unhide(), this has no counter that can leak into browsing.
        setCursorHidden(false); cursorHidden = false
    }
    func suspend() { generation += 1; task?.cancel(); task = nil; restoreCursor(); visible = true }
    func leave() { suspend(); visible = false }
    func stop() {
        active = false; suspend(); feedbackTask?.cancel(); feedbackTask = nil
        feedback = nil; hold = false; menuDepth = 0; window = nil; canHide = { false }
    }
    deinit { if cursorHidden { NSCursor.setHiddenUntilMouseMoves(false) } }
}

private struct BrowserWidthKey: EnvironmentKey { static let defaultValue: CGFloat = 1280 }
private struct BrowserHeightKey: EnvironmentKey { static let defaultValue: CGFloat = 800 }
extension EnvironmentValues {
    var browserWidth: CGFloat { get { self[BrowserWidthKey.self] } set { self[BrowserWidthKey.self] = newValue } }
    var browserHeight: CGFloat { get { self[BrowserHeightKey.self] } set { self[BrowserHeightKey.self] = newValue } }
}

extension Array { subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil } }

struct WatchProgress: View {
    let fraction: Double
    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.black.opacity(0.65))
                Capsule().fill(Brand.green).frame(width: geometry.size.width * min(1, max(0, fraction)))
            }
        }.frame(height: 4).accessibilityHidden(true)
    }
}

struct QuietButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.65 : 1)
            .animation(.easeOut(duration: Brand.pressDuration), value: configuration.isPressed)
    }
}

struct MenuLabel: View {
    let title: String
    let symbol: String
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).foregroundColor(Brand.muted)
            Text(title).lineLimit(1)
            Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold)).foregroundColor(Brand.muted)
        }.font(.system(size: 13, weight: .medium)).padding(.horizontal, 12).frame(height: 36)
            .contentShape(Rectangle())
    }
}

private struct ActionSurface: ViewModifier {
    let prominent: Bool
    let highlighted: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduced
    @Environment(\.colorSchemeContrast) private var contrast
    @ViewBuilder func body(content: Content) -> some View {
        if prominent { content.background(RoundedRectangle(cornerRadius: Brand.controlRadius, style: .continuous).fill(Brand.green)) }
        else if #available(macOS 26, *), !reduced, contrast != .increased {
            content.glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: Brand.controlRadius, style: .continuous))
        } else {
            content.background(RoundedRectangle(cornerRadius: Brand.controlRadius, style: .continuous).fill(Brand.elevated.opacity(highlighted ? 1 : 0.8)))
        }
    }
}

struct ToolbarIconStyle: ButtonStyle {
    func makeBody(configuration:Configuration) -> some View { configuration.label.frame(width:32,height:32).contentShape(Rectangle()).opacity(configuration.isPressed ? 0.6 : 1) }
}
