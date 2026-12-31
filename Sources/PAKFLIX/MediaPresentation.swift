import AppKit
import SwiftUI
import ImageIO

struct NoNativeFocusRing: ViewModifier {
    @ViewBuilder func body(content: Content) -> some View {
        if #available(macOS 14, *) { content.focusEffectDisabled() } else { content }
    }
}
struct DetailFacets: View {
    @ObservedObject var model: AppModel
    let item: MediaItem

    var body: some View {
        let facets = item.genres.map { SearchFacet(kind: .genre, name: $0) }
            + item.tags.map { SearchFacet(kind: .tag, name: $0) }
        let visible = Array(Set(facets.filter { !$0.name.isEmpty && !$0.name.contains("|") })).sorted {
            $0.title.localizedStandardCompare($1.title) == .orderedAscending
        }
        if !visible.isEmpty {
            ScrollView(.horizontal) {
                HStack {
                    ForEach(visible) { facet in
                        Button(facet.title) { model.show(.facet(facet, libraryID: nil)) }.buttonStyle(ActionStyle())
                    }
                }
            }
        }
    }
}

struct SourceSummary: View {
    let item: MediaItem
    var body: some View {
        VStack(alignment:.leading,spacing:6) {
            if let video = item.sources.first?.streams.first(where:{$0.type == "Video"}) {
                Text("Source video · \(video.title.isEmpty ? video.codec.uppercased() : video.title)").font(Brand.metadata)
            }
            if let audio = item.sources.first?.streams.first(where:{$0.type == "Audio" && $0.isDefault}) ?? item.sources.first?.streams.first(where:{$0.type == "Audio"}) {
                Text("Source audio · \(audio.title)").font(Brand.metadata)
            }
            let subtitles = item.sources.first?.streams.filter{$0.type == "Subtitle"} ?? []
            if !subtitles.isEmpty { Text("Subtitles · \(subtitles.count) tracks available").font(Brand.metadata) }
        }.foregroundColor(Brand.muted)
    }
}
struct RemoteImage: View {
    let request: URLRequest?
    let key: String
    let namespace: String
    let context: SessionContext?
    var showsPlaceholder = true
    @State private var image: NSImage?
    @State private var loadedKey: String?
    private var targetKey: String { (context?.id.uuidString ?? "") + key }
    var body: some View {
        Group { if let image, loadedKey == targetKey { Image(nsImage:image).resizable().scaledToFit().frame(width: showsPlaceholder ? nil : 240, height: showsPlaceholder ? nil : 135) } else if showsPlaceholder { Brand.surface.overlay(Image(systemName:"photo").foregroundColor(Brand.muted)) } }
        .task(id: targetKey) {
            let target = targetKey
            image = nil
            guard let context, context.isValid else { image = nil; return }
            guard let request, let data = try? await ArtworkCache.shared.data(for:request,namespace:namespace,context:context) else { return }
            let decoded = await Task.detached(priority:.utility) { () -> SpriteImage? in
                guard let source = CGImageSourceCreateWithData(data as CFData,nil), let cg = CGImageSourceCreateImageAtIndex(source,0,[kCGImageSourceShouldCacheImmediately:true] as CFDictionary) else { return nil }
                return SpriteImage(image:cg)
            }.value
            if context.isValid, !Task.isCancelled, let decoded { image = NSImage(cgImage:decoded.image,size:.zero); loadedKey = target }
        }
    }
}
private struct SpriteImage: @unchecked Sendable { let image: CGImage }
actor TrickplayCache {
    static let shared = TrickplayCache()
    private let client: URLSession
    init(client:URLSession = AppEnvironment.current.isQA ? URLSession(configuration: .ephemeral) : .shared) { self.client = client }
    private var pending: [String:Task<SpriteImage,Error>] = [:]
    private var images: [String:SpriteImage] = [:]
    private var order: [String] = []
    private var bytes = 0
    private var active = 0
    private var generation = 0
    func clear() { generation += 1; pending.values.forEach{$0.cancel()}; pending = [:]; images = [:]; order = []; bytes = 0 }
    func sprite(request: URLRequest, key: String, context: SessionContext? = nil) async throws -> CGImage {
        try context?.check(); try Task.checkCancellation()
        if let context { try context.validate(request) } else { try NetworkPolicy.validatePublic(request) }
        let requestedGeneration = generation
        if let existing = images[key] { return existing.image }
        if let task = pending[key] { let image = try await task.value.image; try context?.check(); return image }
        let task = Task { try await download(request:request,key:key,generation:requestedGeneration,context:context) }
        pending[key] = task
        do {
            let image = try await task.value
            try context?.check()
            if requestedGeneration == generation { pending[key] = nil }
            return image.image
        } catch {
            if requestedGeneration == generation { pending[key] = nil }
            throw error
        }
    }
    private func download(request:URLRequest,key:String,generation requestedGeneration:Int, context:SessionContext?) async throws -> SpriteImage {
        while active >= 2 { try await Task.sleep(nanoseconds:20_000_000); try Task.checkCancellation() }
        try context?.check()
        active += 1
        defer { active -= 1 }
        let data: Data, response: URLResponse
        if let context { (data,response) = try await context.data(for:request) }
        else {
            let delegate = try AuthenticatedRedirectDelegate(request: request)
            do { (data,response) = try await client.data(for:request, delegate: delegate) }
            catch { if let failure = delegate.failure { throw failure }; throw NetworkPolicy.safeError(error) }
            if let failure = delegate.failure { throw failure }
        }
        try context?.check()
        if (response as? HTTPURLResponse)?.statusCode == 401 { context?.authenticationRejected(); throw APIError.sessionExpired }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw APIError.malformedResponse }
        let decoded = try await Task.detached(priority:.utility) { () throws -> SpriteImage in
            guard let source = CGImageSourceCreateWithData(data as CFData,nil), let image = CGImageSourceCreateImageAtIndex(source,0,[kCGImageSourceShouldCacheImmediately:true] as CFDictionary) else { throw APIError.malformedResponse }
            return SpriteImage(image:image)
        }.value
        try Task.checkCancellation()
        try context?.check()
        guard requestedGeneration == generation else { throw CancellationError() }
        let size = decoded.image.bytesPerRow * decoded.image.height
        if size < 64 * 1024 * 1024 {
            while bytes + size > 64 * 1024 * 1024, !order.isEmpty { let old = order.removeFirst(); if let removed = images.removeValue(forKey:old) { bytes -= removed.image.bytesPerRow * removed.image.height } }
            let publish = { if self.images[key] == nil { self.images[key] = decoded; self.order.append(key); self.bytes += size } }
            if let context { try context.commit(publish) } else { publish() }
        }
        return decoded
    }
}
struct TrickplaySelection {
    let sourceID: String
    let info: TrickplayInfo

    init?(item: MediaItem, selectedSourceID: String) {
        for source in [selectedSourceID, item.id] {
            let candidates = item.trickplay[source]?.values.filter { $0.location(seconds: 0) != nil }
            if let info = candidates?.min(by: { $0.width < $1.width }) {
                self.sourceID = source
                self.info = info
                return
            }
        }
        return nil
    }

    func sheetKey(contextID: String, itemID: String, sheet: Int) -> String {
        "\(contextID)|\(itemID)|\(sourceID)|\(info.width)|\(info.height)|\(info.columns)|\(info.rows)|\(info.count)|\(info.interval)|\(sheet)"
    }
}

struct SeekArtwork: View {
    let api: JellyfinAPI
    let choice: PlaybackChoice
    let seconds: Double
    @State private var height: CGFloat = 36
    @State private var image: NSImage?
    @State private var imageTarget: String?
    private var selection: TrickplaySelection? { TrickplaySelection(item: choice.item, selectedSourceID: choice.source.id) }
    private var location: (sheet:Int,column:Int,row:Int)? { selection?.info.location(seconds: seconds) }
    private func sheetKey(_ sheet: Int) -> String {
        let contextID = api.context?.id.uuidString ?? ""
        return selection?.sheetKey(contextID: contextID, itemID: choice.item.id, sheet: sheet)
            ?? "\(contextID)|\(choice.item.id)|\(choice.source.id)|none"
    }
    private var targetID: String { sheetKey(location?.sheet ?? -1) + "|\(location?.row ?? -1)|\(location?.column ?? -1)" }
    private var chapter: MediaChapter? { choice.item.chapters.filter { $0.start <= seconds }.max { $0.start < $1.start } }
    var body: some View {
        VStack(spacing:6) {
            if let image, imageTarget == targetID { Image(nsImage:image).resizable().scaledToFit().frame(width:240,height:135).cornerRadius(8) }
            else if let chapter, let tag = chapter.imageTag, !tag.isEmpty {
                RemoteImage(request:api.imageRequest(path:"/Items/\(choice.item.id)/Images/Chapter/\(chapter.index)?maxWidth=320&tag=\(tag.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")"),key:"\(choice.item.id)|\(chapter.index)|\(tag)",namespace:api.cacheNamespace ?? "",context:api.context,showsPlaceholder:false).frame(maxWidth:240,maxHeight:135)
            }
            Text(playbackTime(seconds) + (chapter.map{" · " + $0.name} ?? "")).font(Brand.metadata.monospacedDigit()).lineLimit(1)
        }.padding(10).modifier(FloatingSurface())
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height = $0 }
            .offset(y: -height)
        .task(id:targetID) {
            let target = targetID
            guard let owner = api.context, api.owns(owner) else { image = nil; return }
            guard let selection, let location,
                  let request = api.imageRequest(path: "/Videos/\(choice.item.id)/Trickplay/\(selection.info.width)/\(location.sheet).jpg?mediaSourceId=\(selection.sourceID)") else {
                image = nil
                return
            }
            let info = selection.info
            let key = sheetKey(location.sheet)
            do {
                let sprite = try await TrickplayCache.shared.sprite(request:request,key:key,context:owner)
                try Task.checkCancellation()
                guard api.owns(owner) else { return }
                let rect = CGRect(x: CGFloat(location.column) * CGFloat(info.width),
                                  y: CGFloat(location.row) * CGFloat(info.height),
                                  width: CGFloat(info.width), height: CGFloat(info.height))
                guard CGRect(x: 0, y: 0, width: sprite.width, height: sprite.height).contains(rect),
                      let crop = sprite.cropping(to: rect) else { return }
                image = NSImage(cgImage:crop,size:.zero); imageTarget = target
                let lastSheet = (info.count - 1) / (info.columns * info.rows)
                if location.sheet < lastSheet, let adjacent = api.imageRequest(path:"/Videos/\(choice.item.id)/Trickplay/\(info.width)/\(location.sheet + 1).jpg?mediaSourceId=\(selection.sourceID)") {
                    _ = try? await TrickplayCache.shared.sprite(request:adjacent,key:sheetKey(location.sheet + 1),context:owner)
                }
            } catch { if !Task.isCancelled { image = nil } }
        }
    }
}
struct Timeline: NSViewRepresentable {
    let value: Double
    let duration: Double
    var focused = false
    let changed: (Double) -> Void
    let committed: (Double) -> Void
    let hovered: (Double?) -> Void
    func makeNSView(context:Context) -> TimelineSlider {
        let slider = TimelineSlider(); slider.focusRingType = .none; slider.isContinuous = true; slider.trackFillColor = NSColor(red:56/255,green:176/255,blue:0,alpha:1); slider.minValue = 0; slider.setAccessibilityLabel("Playback position")
        slider.target = slider; slider.action = #selector(TimelineSlider.valueChanged); return slider
    }
    func updateNSView(_ slider:TimelineSlider,context:Context) {
        slider.maxValue = max(1,duration); if !slider.dragging { slider.doubleValue = value }
        if focused && !slider.wasFocused { DispatchQueue.main.async { slider.window?.makeFirstResponder(slider) } }; slider.wasFocused = focused
        slider.changed = changed; slider.committed = committed; slider.hovered = hovered
    }
}
final class TimelineSlider: NSSlider {
    var changed: (Double)->Void = {_ in}; var committed: (Double)->Void = {_ in}; var hovered: (Double?)->Void = {_ in}
    var dragging = false
    var wasFocused = false
    private var tracking: NSTrackingArea?
    private var monitor: Any?
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        guard window != nil else { hovered(nil); return }
        monitor = NSEvent.addLocalMonitorForEvents(matching:[.mouseMoved,.leftMouseDragged,.leftMouseUp]) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            if event.type == .leftMouseUp { self.hovered(nil) }
            else if event.type == .mouseMoved, !self.dragging { self.reportHover(event) }
            return event
        }
    }
    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        super.updateTrackingAreas()
        let area = NSTrackingArea(rect:bounds,options:[.mouseMoved,.mouseEnteredAndExited,.enabledDuringMouseDrag,.activeInKeyWindow,.inVisibleRect],owner:self,userInfo:nil)
        addTrackingArea(area); tracking = area
    }
    private func reportHover(_ event:NSEvent) {
        let p = convert(event.locationInWindow,from:nil)
        guard bounds.contains(p), !isHidden, !isHiddenOrHasHiddenAncestor else { hovered(nil); return }
        let bar = (cell as? NSSliderCell)?.barRect(flipped:isFlipped) ?? bounds
        let inset = ((cell as? NSSliderCell)?.knobRect(flipped:isFlipped).width ?? 16) / 2
        hovered(max(0,min(1,(p.x-bar.minX-inset)/max(1,bar.width-inset*2)))*maxValue)
    }
    override func mouseMoved(with event:NSEvent) { if !dragging { reportHover(event) } }
    override func mouseEntered(with event:NSEvent) { if !dragging { reportHover(event) } }
    override func mouseExited(with event:NSEvent) { if !dragging { hovered(nil) } }
    override func mouseDown(with event:NSEvent) {
        InputModality.shared.keyboard = false
        dragging = true; super.mouseDown(with:event); finishScrubbing()
    }
    func finishScrubbing() { dragging = false; committed(doubleValue); hovered(nil) }
    @objc func valueChanged() { if dragging { changed(doubleValue); hovered(doubleValue) } else { committed(doubleValue) } }
    deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
}
