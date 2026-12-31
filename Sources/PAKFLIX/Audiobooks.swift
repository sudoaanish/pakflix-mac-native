import SwiftUI
import UniformTypeIdentifiers

enum AudiobookChapters {
    static func displayName(_ title: String) -> String {
        title.replacingOccurrences(of: #"^Chapter\s+0*(\d+)\s*[-–—]\s*\d{1,2}:\d{2}(?::\d{2})?$"#,
                                   with: "Chapter $1", options: [.regularExpression, .caseInsensitive])
    }

    static func named(_ chapters: [MediaChapter], using metadata: AudiobookMetadata?) -> [MediaChapter] {
        guard let names = metadata?.chapters, names.count == chapters.count,
              zip(chapters, names).allSatisfy({ abs($0.start - Double($1.startOffsetMs) / 1000) <= 2 }) else {
            return chapters
        }
        return zip(chapters, names).map { chapter, provider in
            guard displayName(chapter.name).range(of: #"^Chapter\s+\d+$"#, options: [.regularExpression, .caseInsensitive]) != nil,
                  !provider.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return chapter }
            return MediaChapter(["StartPositionTicks": Int64((chapter.start * 10_000_000).rounded()),
                                 "Name": provider.title], index: chapter.index)
        }
    }

    static func embedded(_ rows: [[String: Any]]) -> [MediaChapter] {
        var seen = Set<Int64>()
        return rows.enumerated().compactMap { index, row in
            guard let seconds = (row["time"] as? NSNumber)?.doubleValue,
                  seconds.isFinite, seconds >= 0, seconds < Double(Int64.max / 10_000_000) else { return nil }
            let ticks = Int64((seconds * 10_000_000).rounded())
            guard seen.insert(ticks).inserted else { return nil }
            let title = (row["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return MediaChapter(["StartPositionTicks": ticks, "Name": title.isEmpty ? "Chapter \(index + 1)" : displayName(title)], index: index)
        }.sorted { $0.start < $1.start }
    }
}

func playbackTime(_ seconds: Double) -> String {
    let value = Int(min(86_400_000, max(0, seconds.isFinite ? seconds : 0)))
    let hours = value / 3600
    return hours > 0
        ? String(format: "%d:%02d:%02d", hours, value / 60 % 60, value % 60)
        : String(format: "%d:%02d", value / 60, value % 60)
}

struct AudiobookDetailsView: View {
    @ObservedObject var model: AppModel
    let item: MediaItem
    @State private var showLookup = false
    @State private var showImport = false
#if PAKFLIX_LOCAL_COVER_OVERRIDE
    @State private var showCoverImport = false
#endif
    @State private var showExport = false
    @State private var message = ""
    @State private var showMessage = false
    private var edition: AudiobookMetadata? { model.audiobookMetadata[item.id] }
    private var chapters: [MediaChapter] {
        AudiobookChapters.named(item.chapters.isEmpty ? model.audiobookChapters[item.id] ?? [] : item.chapters, using: edition)
    }
    private var summary: String? {
        model.audiobookSummary(item)
    }
    private var author: String {
        let credits = item.people.filter { ["author", "writer"].contains($0.type.lowercased()) }.map(\.name)
        return (credits.isEmpty ? edition?.authors?.map(\.name) ?? [] : credits).joined(separator: ", ")
    }
    private var narrator: String {
        let credits = item.people.filter { $0.type.lowercased() == "narrator" }.map(\.name)
        return (credits.isEmpty ? edition?.narrators?.map(\.name) ?? [] : credits).joined(separator: ", ")
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                HStack(alignment: .top, spacing: 28) {
                    cover.frame(width: 208, height: 208)
                    VStack(alignment: .leading, spacing: 10) {
                        Text(item.name).font(Brand.page).fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
                        if !author.isEmpty {
                            AudiobookCreditLine(model: model, label: "Written by",
                                               people: item.people.filter { ["author", "writer"].contains($0.type.lowercased()) },
                                               fallback: author)
                        }
                        else if !item.artists.isEmpty { Text(item.artists.joined(separator: ", ")) }
                        if !narrator.isEmpty {
                            AudiobookCreditLine(model: model, label: "Narrated by",
                                               people: item.people.filter { $0.type.lowercased() == "narrator" },
                                               fallback: narrator)
                        }
                        if let series = item.seriesName ?? edition?.seriesPrimary?.name, !series.isEmpty {
                            Text([series, edition?.seriesPrimary?.position.map { "Book \($0)" }].compactMap { $0 }.joined(separator: " · "))
                        }
                        let facts = [item.year.map(String.init), edition?.publisherName, edition?.language].compactMap { $0 }
                        if !facts.isEmpty { Text(facts.joined(separator: " · ")).foregroundStyle(.secondary) }
                        if !item.genres.isEmpty { Text(item.genres.joined(separator: " · ")).foregroundStyle(.secondary) }
                        if item.runtimeTicks > 0 {
                            Text(audiobookDuration(Double(item.runtimeTicks) / 10_000_000)).foregroundStyle(.secondary)
                        }
                        GlassGroup {
                            HStack {
                                Button(item.resumeTicks > 0 && !item.isPlayed ? "Resume" : "Listen") {
                                    model.play(item, startSeconds: item.isPlayed ? 0 : nil)
                                }.buttonStyle(ActionStyle(prominent: true))
                                Button("Look Up Edition") { showLookup = true }.buttonStyle(ActionStyle())
                                Menu {
                                    if item.resumeTicks > 0 || model.activeAudiobook?.id == item.id {
                                        Button("Start from Beginning") { model.play(item, startSeconds: 0) }
                                        Divider()
                                    }
#if PAKFLIX_LOCAL_COVER_OVERRIDE
                                    Button("Choose Cover Image…") { showCoverImport = true }
                                    if model.audiobookLocalCoverURL(item) != nil || model.audiobookCover(item) != nil {
                                        Button("Restore Jellyfin Cover") {
                                            do { try model.resetAudiobookCover(item) }
                                            catch { message = "The local cover could not be removed."; showMessage = true }
                                        }
                                    }
                                    Divider()
#endif
                                    if edition != nil {
                                        Button("Reset Edition", role: .destructive) { model.resetAudiobookEdition(itemID: item.id) }
                                    }
                                    Button("Import Edition…") { showImport = true }
                                    Button("Export Edition and Bookmarks…") { showExport = true }
                                    Divider()
                                    Button("Remind Me Tomorrow") {
                                        Task { @MainActor in
                                            let scheduled = (try? await model.scheduleAudiobookReminder(item, after: 86_400)) == true
                                            message = scheduled ? "Reminder scheduled for tomorrow." : "Allow PAKFLIX notifications in System Settings to set a reminder."
                                            showMessage = true
                                        }
                                    }
                                    Button("Cancel Reminder") { model.cancelAudiobookReminder(item) }
                                } label: { Image(systemName: "ellipsis.circle").accessibilityLabel("Audiobook options") }
                                    .menuStyle(.borderlessButton).fixedSize()
                            }
                        }
                    }
                }
                if let summary {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("About").font(Brand.section)
                        Text(summary)
                            .textSelection(.enabled)
                    }
                }
                MediaStorageLabel(model: model, item: item)
                if !chapters.isEmpty {
                    Text("Chapters").font(Brand.section)
                    ForEach(chapters) { chapter in
                        Button { model.play(item, startSeconds: chapter.start) } label: {
                            chapterLabel(chapter)
                        }.buttonStyle(QuietButtonStyle())
                    }
                }
                let history = model.audiobookHistory(item.id)
                if history.sessions > 0 {
                    Text("\(audiobookDuration(history.seconds)) listened · \(history.sessions) sessions" + (history.finished ? " · Finished" : ""))
                        .foregroundStyle(.secondary)
                }
                if case .failed(let error) = model.detailPhase {
                    Text(error).foregroundStyle(.secondary)
                    Button("Retry") { model.openDetails(item, preservePrevious: true) }
                }
            }.frame(maxWidth: 980, alignment: .leading).padding(32)
        }
        .sheet(isPresented: $showLookup) { AudiobookLookupView(model: model, item: item, initialASIN: item.audiobookASIN ?? "") }
        .fileExporter(isPresented: $showExport, document: model.audiobookExport(item).map(AudiobookJSON.init),
                      contentType: .json, defaultFilename: "PAKFLIX Audiobook") { result in
            if case .failure = result { message = "The export could not be saved."; showMessage = true }
        }
        .fileImporter(isPresented: $showImport, allowedContentTypes: [.json]) { result in
            do {
                let url = try result.get()
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                guard (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max) <= 1_000_000 else {
                    throw CocoaError(.fileReadTooLarge)
                }
                try model.importAudiobookEdition(Data(contentsOf: url), item: item)
            } catch {
                message = "Choose a PAKFLIX edition export for this title."
                showMessage = true
            }
        }
#if PAKFLIX_LOCAL_COVER_OVERRIDE
        .fileImporter(isPresented: $showCoverImport, allowedContentTypes: [.image]) { result in
            do { try model.importAudiobookCover(result.get(), item: item) }
            catch { message = "Choose a readable image under 20 MB."; showMessage = true }
        }
#endif
        .alert(message, isPresented: $showMessage) { Button("OK", role: .cancel) {} }
    }

    private var cover: some View {
        ArtworkView(api: model.api, item: item, width: 512, contentMode: .fit, ownArtworkOnly: true, coverOverride: model.audiobookCover(item), localCover: model.audiobookLocalCoverURL(item))
            .background(Brand.surface)
            .clipShape(RoundedRectangle(cornerRadius: Brand.cardRadius))
    }
}

struct AudiobookPlayerView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var player: PlayerHost
    let item: MediaItem
    @State private var dragging = false
    @State private var volumeKeyMonitor: Any?
    @State private var menuDepth = 0
    @State private var target = 0.0
    @State private var hoverTime: Double?
    @State private var editingBookmark = false
    @State private var note = ""
    @State private var colors: [Color] = []
    @State private var motionElapsed: TimeInterval = 0
    @State private var motionStart = Date()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var animating: Bool { player.isPlaying && !player.isBuffering && !reduceMotion && model.audiobookMotion }

    private var chapters: [MediaChapter] {
        AudiobookChapters.named(item.chapters.isEmpty ? player.embeddedChapters : item.chapters,
                                using: model.audiobookMetadata[item.id])
    }
    private var currentChapter: MediaChapter? { chapters.last { $0.start <= player.position } }
    private var position: Double { dragging ? target : player.position }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack {
                Button { model.back() } label: { Label("Back", systemImage: "chevron.left") }
                    .buttonStyle(QuietButtonStyle()).keyboardShortcut(.escape, modifiers: [])
                Spacer()
                Button("Stop") { model.stopAudiobook() }.buttonStyle(QuietButtonStyle())
            }
            HStack(alignment: .top, spacing: 28) {
                ArtworkView(api: model.api, item: item, width: 512, contentMode: .fit, ownArtworkOnly: true,
                            coverOverride: model.audiobookCover(item), localCover: model.audiobookLocalCoverURL(item), onImage: { colors = audiobookPalette($0) })
                    .frame(width: 190, height: 190).background(Brand.surface)
                    .clipShape(RoundedRectangle(cornerRadius: Brand.cardRadius))
                VStack(alignment: .leading, spacing: 12) {
                    Text(item.name).font(Brand.page).fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
                    if let chapter = currentChapter { Text(AudiobookChapters.displayName(chapter.name)).foregroundStyle(.secondary) }
                    if let currentChapter, player.duration > 0 {
                        let end = chapters.first { $0.start > currentChapter.start }?.start ?? player.duration
                        Text(audiobookDuration(max(0, end - position) / player.speed) + " left in chapter")
                            .foregroundStyle(.secondary)
                    }
                    if model.playbackLoading {
                        ProgressView(model.startupStage)
                        if !model.startupDetail.isEmpty { Text(model.startupDetail).foregroundStyle(.secondary) }
                        Button("Cancel") { model.stopAudiobook() }.buttonStyle(QuietButtonStyle())
                    }
                    if let recovery = model.audiobookRecovery(item), player.audioStarted {
                        Button("Use Local Position · " + playbackTime(recovery)) {
                            if let position = model.takeAudiobookRecovery(item) { model.seekAudiobook(position) }
                        }.buttonStyle(QuietButtonStyle())
                    }
                    if !player.error.isEmpty {
                        Text(player.error)
                        Button("Retry") { model.play(item, startSeconds: player.position) }
                    }
                    if player.endedNormally {
                        HStack {
                            Button("Listen Again") { model.play(item, startSeconds: 0) }.buttonStyle(ActionStyle(prominent: true))
                            if let next = model.audiobookNext(item) {
                                Button("Up Next in Series") { model.stopAudiobook(); model.openDetails(next) }
                                    .buttonStyle(ActionStyle())
                            }
                        }
                    } else {
                        controls.disabled(!player.audioStarted || model.playbackLoading || !player.error.isEmpty)
                    }
                }
            }
            if !chapters.isEmpty {
                Text("Chapters").font(Brand.section)
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(chapters) { chapter in
                            Button { model.seekAudiobook(chapter.start) } label: { chapterLabel(chapter) }
                                .buttonStyle(QuietButtonStyle())
                                .accessibilityAddTraits(currentChapter == chapter ? .isSelected : [])
                        }
                    }
                }.disabled(!player.audioStarted || player.endedNormally || !player.error.isEmpty)
            }
            Spacer(minLength: 0)
        }.frame(maxWidth: 980, maxHeight: .infinity, alignment: .topLeading)
            .padding(.horizontal, 32).padding(.top, 52).padding(.bottom, 24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                TimelineView(.animation(minimumInterval: 1.0 / 24, paused: !animating)) { context in
                    let seconds = motionElapsed + (animating ? max(0, context.date.timeIntervalSince(motionStart)) : 0)
                    ZStack {
                        Brand.background
                        ForEach(Array(colors.enumerated()), id: \.offset) { index, color in
                            let phase = seconds * 0.18 + Double(index) * 2.1
                            let levels = model.audiobookReactiveLighting && !reduceMotion && model.audiobookMotion
                                ? player.audiobookAudioLevels : nil
                            let level = levels.map { index.isMultiple(of: 2) ? $0.left : $0.right }
                            let strength = level.map { 0.24 + Double(min(0.34, $0 * 1.5)) } ?? 0.46
                            RadialGradient(colors: [color.opacity(strength), color.opacity(strength * 0.28), .clear],
                                           center: UnitPoint(x: level == nil ? 0.5 + 0.43 * cos(phase) : index.isMultiple(of: 2) ? 0.19 : 0.81,
                                                             y: level == nil ? 0.5 + 0.42 * sin(phase) : 0.5),
                                           startRadius: 15, endRadius: 560)
                        }
                    }
                }.ignoresSafeArea()
            }
            .modifier(PlaybackVolumeOverlay(player: player))
            .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { _ in menuDepth += 1 }
            .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) { _ in menuDepth = max(0, menuDepth - 1) }
            .onAppear {
                volumeKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                    guard event.window === model.window, model.screen == .player, menuDepth == 0,
                          !editingBookmark, handleVolumeKey(event, player: player) else { return event }
                    return nil
                }
            }
            .onDisappear {
                if let volumeKeyMonitor { NSEvent.removeMonitor(volumeKeyMonitor) }
                volumeKeyMonitor = nil
            }
            .alert("Add Bookmark", isPresented: $editingBookmark) {
                TextField("Note (optional)", text: $note)
                Button("Save") { model.addAudiobookBookmark(note); note = "" }
                Button("Cancel", role: .cancel) { note = "" }
            }
            .onChange(of: animating) { active in
                let now = Date()
                if !active { motionElapsed += max(0, now.timeIntervalSince(motionStart)) }
                motionStart = now
            }
    }

    private var controls: some View {
        VStack(spacing: 8) {
            Timeline(value: position, duration: player.duration,
                     changed: { dragging = true; target = $0 },
                     committed: { model.seekAudiobook($0); dragging = false; hoverTime = nil },
                     hovered: { hoverTime = $0 })
                .frame(height: 28)
                .overlay(alignment: .topLeading) {
                    GeometryReader { proxy in
                        if let time = hoverTime {
                            let name = chapters.last { $0.start <= time }.map { AudiobookChapters.displayName($0.name) }
                            Text([playbackTime(time), name].compactMap { $0 }.joined(separator: " · "))
                                .font(Brand.metadata).lineLimit(1).padding(.horizontal, 8).padding(.vertical, 5)
                                .modifier(FloatingSurface())
                                .frame(width: min(250, proxy.size.width), alignment: .center)
                                .offset(x: min(max(0, proxy.size.width * time / max(1, player.duration) - 125),
                                               max(0, proxy.size.width - 250)), y: -28)
                        }
                    }.allowsHitTesting(false).accessibilityHidden(true)
                }
            HStack {
                Text(playbackTime(position)).monospacedDigit()
                Spacer()
                Text(audiobookDuration(max(0, player.duration - position) / player.speed) + " left at " + player.speed.formatted() + "×").monospacedDigit()
            }.foregroundStyle(.secondary)
            HStack {
                Button { model.audiobookSkip(backward: true) } label: {
                    Label("Back \(model.skipInterval(backward: true)) seconds", systemImage: "gobackward")
                }
                Button { model.toggleAudiobook() } label: {
                    Label(player.isPaused ? "Play" : "Pause", systemImage: player.isPaused ? "play.fill" : "pause.fill")
                }
                Button { model.audiobookSkip(backward: false) } label: {
                    Label("Forward \(model.skipInterval(backward: false)) seconds", systemImage: "goforward")
                }
                Button { model.undoAudiobookSeek() } label: { Label("Undo Seek", systemImage: "arrow.uturn.backward") }
                    .disabled(model.audiobookState.undoPosition == nil)
                Spacer()
                Menu {
                    Button("Add Bookmark…") { editingBookmark = true }
                    Button("Quick Bookmark") { model.addAudiobookBookmark("") }
                    ForEach(model.audiobookBookmarks(item.id)) { bookmark in
                        Menu(playbackTime(bookmark.position) + (bookmark.note.isEmpty ? "" : " · " + bookmark.note)) {
                            Button("Jump to Bookmark") { model.seekAudiobook(bookmark.position) }
                            Button("Delete Bookmark", role: .destructive) { model.deleteAudiobookBookmark(bookmark, itemID: item.id) }
                        }
                    }
                } label: { Label("Bookmarks", systemImage: "bookmark") }
                Menu {
                    ForEach([15, 30, 45], id: \.self) { minutes in
                        Button("\(minutes) minutes") { model.startAudiobookTimer(minutes: minutes) }
                    }
                    if let currentChapter {
                        Button("End of Chapter") {
                            model.startAudiobookTimer(chapterEnd: chapters.first { $0.start > currentChapter.start }?.start ?? player.duration)
                        }
                    }
                    if model.audiobookState.timerLabel != nil { Button("Cancel Timer") { model.cancelAudiobookTimer() } }
                } label: { Label(model.audiobookState.timerLabel ?? "Sleep Timer", systemImage: "moon.zzz") }
                Menu("\(player.speed.formatted())×") {
                    ForEach([0.5, 0.75, 1, 1.25, 1.5, 1.75, 2, 2.5, 3], id: \.self) { rate in
                        Button("\(rate.formatted())×") { model.setAudiobookSpeed(rate) }
                    }
                }.accessibilityLabel("Playback speed")
                Menu {
                    Toggle("Menu Bar Player", isOn: Binding(get: { model.audiobookMenuBarEnabled }, set: model.setAudiobookMenuBarEnabled))
                    Toggle("Ambient Motion", isOn: Binding(get: { model.audiobookMotion }, set: model.setAudiobookMotion))
                    if player.usesNativeAudiobook {
                        Toggle("Sound-Reactive Lighting", isOn: Binding(get: { model.audiobookReactiveLighting }, set: model.setAudiobookReactiveLighting))
                        Toggle("Narration Leveling", isOn: Binding(get: { model.audiobookNarrationLeveling }, set: model.setAudiobookNarrationLeveling))
                    }
                    ForEach([true, false], id: \.self) { backward in
                        Menu(backward ? "Back Skip" : "Forward Skip") {
                            ForEach([5, 10, 15, 20, 30, 45, 60], id: \.self) { value in
                                Button("\(value) seconds") { model.setSkipInterval(value, backward: backward) }
                            }
                        }
                    }
                } label: { Label("Listening Settings", systemImage: "gearshape") }
            }.labelStyle(.iconOnly).buttonStyle(ToolbarIconStyle())
            if let timer = model.audiobookState.timerLabel { Text("Sleep Timer · " + timer).font(.caption).foregroundStyle(.secondary) }
        }.padding(12).modifier(FloatingSurface())
    }
}

private func chapterLabel(_ chapter: MediaChapter) -> some View {
    HStack {
        Text(AudiobookChapters.displayName(chapter.name))
        Spacer()
        Text(playbackTime(chapter.start)).monospacedDigit().foregroundStyle(.secondary)
    }.padding(.horizontal, 10).frame(minHeight: 38).contentShape(Rectangle())
}

private struct AudiobookJSON: FileDocument {
    static let readableContentTypes: [UTType] = [.json]
    let data: Data
    init(_ data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        self.data = data
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

private struct AudiobookLookupView: View {
    @ObservedObject var model: AppModel
    let item: MediaItem
    @State var initialASIN: String
    @State private var region = "us"
    private enum Request: Equatable { case search, edition }
    @State private var requested: Request?
    @State private var title = ""
    @State private var author = ""
    @State private var hits: [AudiobookMetadata.SearchHit] = []
    @State private var chosenCover = false
    @State private var match: AudiobookMetadata?
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Look Up Edition").font(Brand.section)
            Text("Search sends the title, author, and region to Audible. Edition lookup sends the ASIN and region to Audnexus.")
                .foregroundStyle(.secondary)
            Group {
                TextField("Title", text: $title)
                TextField("Author (optional)", text: $author)
                Picker("Region", selection: $region) {
                    ForEach(["us", "uk", "ca", "au", "de", "fr", "it", "es", "in", "jp"], id: \.self) { Text($0.uppercased()).tag($0) }
                }
                HStack {
                    Button("Search Editions") { begin(.search) }.disabled(title.isEmpty)
                    Spacer()
                    TextField("Audible ASIN", text: $initialASIN).frame(width: 140)
                    Button("Look Up ASIN") { begin(.edition) }.disabled(initialASIN.isEmpty)
                }
            }.disabled(requested != nil)
            if requested != nil { ProgressView("Looking up editions…") }
            if match == nil && !hits.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(hits) { result in
                            Button {
                                initialASIN = result.asin
                                begin(.edition)
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(result.title).font(.headline)
                                    Text(editionFacts(result.narrators, minutes: result.runtime_length_min))
                                        .font(.caption).foregroundStyle(.secondary)
                                }.frame(maxWidth: .infinity, alignment: .leading).padding(6)
                            }.buttonStyle(QuietButtonStyle()).disabled(requested != nil)
                        }
                    }
                }.frame(maxHeight: 200)
            }
            if let match {
                HStack(spacing: 12) {
                    if let image = AudiobookMetadata.approvedCover(match.image) {
                        ArtworkView(api: model.api, item: item, width: 128, contentMode: .fit, coverOverride: image)
                            .frame(width: 60, height: 60)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text(match.title).font(.headline)
                        Text(editionFacts(match.narrators, minutes: match.runtimeLengthMin)).lineLimit(3)
                        if item.runtimeTicks > 0 {
                            Text("Your recording · " + playbackTime(Double(item.runtimeTicks) / 10_000_000))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                if AudiobookMetadata.approvedCover(match.image) != nil {
                    Toggle("Use this edition’s cover", isOn: $chosenCover)
                }
            }
            if let error { Text(error).foregroundStyle(.secondary) }
            HStack {
                Button("Cancel") { dismiss() }
                Spacer()
                if let match {
                    Button("Use This Edition") {
                        model.rememberAudiobookEdition(match, itemID: item.id)
                        model.selectAudiobookCover(chosenCover, itemID: item.id)
                        dismiss()
                    }.buttonStyle(ActionStyle(prominent: true))
                }
            }
        }.padding(24).frame(width: 500)
            .onAppear {
                title = item.name.replacingOccurrences(of: #"(?i)\s*\([^()]*edition\)\s*$"#,
                                                        with: "", options: .regularExpression)
                author = item.artists.first ?? ""
                if let saved = model.audiobookMetadataRegion { region = saved }
                else if Locale.current.region?.identifier == "GB" { region = "uk" }
            }
            .onChange(of: region) { match = nil; hits = []; model.rememberAudiobookMetadataRegion(region) }
            .onChange(of: initialASIN) { match = nil }
            .task(id: requested) {
                guard let requested else { return }
                let generation = model.sessionGeneration
                do {
                    switch requested {
                    case .search:
                        let results = try await AudiobookMetadata.search(title: title, author: author, region: region)
                        guard !Task.isCancelled, model.sessionGeneration == generation else { return }
                        hits = results
                        if results.isEmpty { error = "No editions found. Try a shorter title or enter the ASIN." }
                    case .edition:
                        let result = try await AudiobookMetadata.lookup(asin: initialASIN, region: region)
                        guard !Task.isCancelled, model.sessionGeneration == generation else { return }
                        match = result
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    self.error = requested == .search ? "Edition search is unavailable. You can still look up an ASIN." : error.localizedDescription
                }
                self.requested = nil
            }
    }

    private func begin(_ request: Request) {
        match = nil
        error = nil
        chosenCover = false
        if request == .search { hits = [] }
        requested = request
    }

    private func editionFacts(_ narrators: [AudiobookMetadata.Credit]?, minutes: Int?) -> String {
        let names = narrators?.map(\.name).joined(separator: ", ") ?? ""
        return [names.isEmpty ? nil : names, minutes.map { audiobookDuration(Double($0) * 60) }]
            .compactMap { $0 }.joined(separator: " · ")
    }
}

private func audiobookPalette(_ image: CGImage) -> [Color] {
    let size = 6
    var bytes = [UInt8](repeating: 0, count: size * size * 4)
    let success = bytes.withUnsafeMutableBytes { pixels in
        guard let context = CGContext(data: pixels.baseAddress, width: size, height: size, bitsPerComponent: 8,
                                      bytesPerRow: size * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        context.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
        return true
    }
    guard success else { return [] }
    typealias Sample = (red: Double, green: Double, blue: Double, brightness: Double)
    var samples: [Sample] = []
    for index in stride(from: 0, to: bytes.count, by: 4) {
        let red = Double(bytes[index]) / 255
        let green = Double(bytes[index + 1]) / 255
        let blue = Double(bytes[index + 2]) / 255
        let brightness = max(red, green, blue)
        if brightness > 0.19 && brightness - min(red, green, blue) > 0.11 {
            samples.append((red, green, blue, brightness))
        }
    }
    var selected: [Sample] = []
    for sample in samples.sorted(by: { $0.brightness > $1.brightness }) {
        let distinct = selected.allSatisfy {
            abs($0.red - sample.red) + abs($0.green - sample.green) + abs($0.blue - sample.blue) > 0.45
        }
        if distinct { selected.append(sample) }
        if selected.count == 3 { break }
    }
    return selected.map { Color(red: $0.red, green: $0.green, blue: $0.blue) }
}
