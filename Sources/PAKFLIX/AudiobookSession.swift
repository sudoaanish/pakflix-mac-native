import SwiftUI
import UserNotifications

struct AudiobookBookmark: Identifiable, Codable {
    var id = UUID()
    let position: Double
    let note: String
}

private struct AudiobookExport: Codable {
    var version = 1
    let title: String
    let edition: AudiobookMetadata?
    let customCover: Bool
    let bookmarks: [AudiobookBookmark]
}

struct AudiobookHistory: Codable {
    var seconds = 0.0
    var sessions = 0
    var finished = false
}

struct AudiobookCheckpoint: Codable {
    let position: Double
    let serverTicks: Int64
    let reportedTicks: Int64?

    func agrees(with ticks: Int64) -> Bool {
        serverTicks == ticks || reportedTicks == ticks
    }
}

struct AudiobookSessionState {
    var pausedAt: Date?
    var undoPosition: Double?
    var timer: Task<Void, Never>?
    var timerLabel: String?
    var fadeVolume: Int?
    var baselineTicks: Int64 = 0
    var reportedTicks: Int64?
    var finished = false
}

func audiobookDuration(_ seconds: Double) -> String {
    let minutes = Int(max(0, min(86_400_000, seconds.isFinite ? seconds : 0))) / 60
    if minutes == 0 { return "\(Int(max(0, min(59, seconds.isFinite ? seconds : 0)))) sec" }
    return minutes >= 60 ? "\(minutes / 60) hr \(minutes % 60) min" : "\(minutes) min"
}

@MainActor
extension AppModel {
    private var listeningDefaults: UserDefaults { AppEnvironment.current.preferences }
    private func listeningKey(_ name: String, itemID: String = "") -> String {
        "audiobooks|\(api.cacheNamespace ?? "")|\(name)|\(itemID)"
    }

    var audiobookMetadataRegion: String? { listeningDefaults.string(forKey: listeningKey("metadataRegion")) }
    func rememberAudiobookMetadataRegion(_ region: String) {
        listeningDefaults.set(region, forKey: listeningKey("metadataRegion"))
    }

    var audiobookGrouping: AudiobookGrouping {
        AudiobookGrouping(rawValue: listeningDefaults.string(forKey: listeningKey("group")) ?? "") ?? .author
    }
    var audiobookSort: CatalogSort {
        CatalogSort(rawValue: listeningDefaults.string(forKey: listeningKey("sort")) ?? "") ?? .title
    }
    func setAudiobookGrouping(_ group: AudiobookGrouping) {
        listeningDefaults.set(group.rawValue, forKey: listeningKey("group"))
        audiobookRevision += 1
    }
    func setAudiobookSort(_ sort: CatalogSort) {
        listeningDefaults.set(sort.rawValue, forKey: listeningKey("sort"))
        let active = isAudiobookCatalog(screen) ? screen : .audiobooks
        for target in Array(catalogs.keys) where isAudiobookCatalog(target) && target != active {
            catalogs[target] = nil
        }
        audiobookRevision += 1
        loadCatalog(active, reset: true, pageSize: 42)
    }
    var activeAudiobook: MediaItem? {
        guard let item = currentChoice?.item ?? requestedItem, item.isAudiobook else { return nil }
        return item
    }
    func reopenAudiobook() {
        guard activeAudiobook != nil else { return }
        if screen != .player {
            playerPreviousScreen = screen
            screen = .player
        }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
    func stopAudiobook() {
        if screen == .player { screen = playerPreviousScreen }
        stopPlayback()
    }
    func audiobookSummary(_ item: MediaItem) -> String? {
        let candidate = [item.overview, audiobookDescriptions[item.id], audiobookMetadata[item.id]?.summary,
                         audiobookMetadata[item.id]?.description]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
        return candidate?
            .replacingOccurrences(of: #"(?i)(?:<br\s*/?>\s*){2,}|</p>"#, with: "\n\n", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)<br\s*/?>"#, with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    func audiobookNarrators(_ item: MediaItem) -> [String] {
        let credits = item.people.filter { $0.type.caseInsensitiveCompare("Narrator") == .orderedSame }.map(\.name)
        return credits.isEmpty ? audiobookMetadata[item.id]?.narrators?.map(\.name) ?? [] : credits
    }
    func audiobookNext(_ item: MediaItem) -> MediaItem? {
        let edition = audiobookMetadata[item.id]?.seriesPrimary
        guard let series = item.seriesName ?? edition?.name,
              let number = item.indexNumber.map(Double.init) ?? edition?.position.flatMap(Double.init) else { return nil }
        return catalogs[.audiobooks]?.items.first { next in
            let other = audiobookMetadata[next.id]?.seriesPrimary
            return (next.seriesName ?? other?.name) == series
                && (next.indexNumber.map(Double.init) ?? other?.position.flatMap(Double.init)) == number + 1
        }
    }
    func skipInterval(backward: Bool) -> Int {
        let stored = listeningDefaults.integer(forKey: listeningKey(backward ? "backSkip" : "forwardSkip"))
        return stored > 0 ? stored : backward ? 15 : 30
    }
    func setSkipInterval(_ value: Int, backward: Bool) {
        listeningDefaults.set(value, forKey: listeningKey(backward ? "backSkip" : "forwardSkip"))
        audiobookRevision += 1
    }
    var audiobookMenuBarEnabled: Bool {
        listeningDefaults.object(forKey: listeningKey("menuBarPlayer")) as? Bool ?? true
    }
    func setAudiobookMenuBarEnabled(_ enabled: Bool) {
        listeningDefaults.set(enabled, forKey: listeningKey("menuBarPlayer"))
        audiobookRevision += 1
    }
    var audiobookReactiveLighting: Bool { listeningDefaults.bool(forKey: listeningKey("reactiveLighting")) }
    var audiobookNarrationLeveling: Bool { listeningDefaults.bool(forKey: listeningKey("narrationLeveling")) }

    func setAudiobookReactiveLighting(_ enabled: Bool) {
        listeningDefaults.set(enabled, forKey: listeningKey("reactiveLighting"))
        updateAudiobookEffects()
        audiobookRevision += 1
    }

    func setAudiobookNarrationLeveling(_ enabled: Bool) {
        listeningDefaults.set(enabled, forKey: listeningKey("narrationLeveling"))
        updateAudiobookEffects()
        audiobookRevision += 1
    }

    func updateAudiobookEffects() {
        player.configureAudiobookEffects(lighting: audiobookReactiveLighting && audiobookMotion && !reduceMotion,
                                          leveling: audiobookNarrationLeveling)
    }

    var audiobookMotion: Bool {
        listeningDefaults.object(forKey: listeningKey("motion")) as? Bool ?? true
    }
    func setAudiobookMotion(_ value: Bool) {
        listeningDefaults.set(value, forKey: listeningKey("motion"))
        updateAudiobookEffects()
        audiobookRevision += 1
    }
    func audiobookSkip(backward: Bool) {
        let seconds = Double(skipInterval(backward: backward))
        seekAudiobook(player.position + (backward ? -seconds : seconds))
    }
    func seekAudiobook(_ seconds: Double, remember: Bool = true) {
        guard player.audioStarted, !player.endedNormally, seconds.isFinite else { return }
        if remember { audiobookState.undoPosition = player.position }
        audiobookState.pausedAt = nil
        player.seek(max(0, min(seconds, player.duration)))
        checkpointAudiobook()
        audiobookRevision += 1
    }
    func undoAudiobookSeek() {
        guard let position = audiobookState.undoPosition else { return }
        audiobookState.undoPosition = nil
        seekAudiobook(position, remember: false)
    }
    func toggleAudiobook() {
        guard player.audioStarted, !player.endedNormally else { return }
        if player.isPaused {
            if let pausedAt = audiobookState.pausedAt {
                let pause = Date().timeIntervalSince(pausedAt)
                let rewind = pause >= 1_800 ? 10.0 : pause >= 300 ? 7.0 : pause >= 60 ? 3.0 : 0
                if rewind > 0 { seekAudiobook(player.position - rewind) }
            }
            audiobookState.pausedAt = nil
        } else {
            audiobookState.pausedAt = Date()
        }
        player.toggle()
        checkpointAudiobook()
    }
    func setAudiobookSpeed(_ speed: Double) {
        guard let item = activeAudiobook else { return }
        player.setSpeed(speed)
        listeningDefaults.set(speed, forKey: listeningKey("speed", itemID: item.id))
    }
    func restoreAudiobookSpeed(_ id: String) {
        let speed = listeningDefaults.double(forKey: listeningKey("speed", itemID: id))
        player.setSpeed((0.5...3).contains(speed) ? speed : 1)
    }
    func audiobookBookmarks(_ id: String) -> [AudiobookBookmark] {
        listeningValue("bookmarks", id) ?? []
    }
    func addAudiobookBookmark(_ note: String) {
        guard let item = activeAudiobook, player.audioStarted else { return }
        var bookmarks = audiobookBookmarks(item.id)
        bookmarks.append(AudiobookBookmark(position: player.position, note: note))
        saveListeningValue(bookmarks, "bookmarks", item.id)
        audiobookRevision += 1
    }
    func deleteAudiobookBookmark(_ bookmark: AudiobookBookmark, itemID: String) {
        saveListeningValue(audiobookBookmarks(itemID).filter { $0.id != bookmark.id }, "bookmarks", itemID)
        audiobookRevision += 1
    }
    func audiobookHistory(_ id: String) -> AudiobookHistory {
        listeningValue("history", id) ?? AudiobookHistory()
    }
    func recordAudiobookHistory(_ id: String, seconds: Double = 0, started: Bool = false, finished: Bool = false) {
        var history = audiobookHistory(id)
        history.seconds += max(0, seconds)
        if started { history.sessions += 1 }
        history.finished = history.finished || finished
        saveListeningValue(history, "history", id)
        audiobookRevision += 1
    }
    func saveAudiobookFileMetadata(_ choice: PlaybackChoice) {
        let id = choice.item.id
        let source = choice.source.id + "|" + String(choice.item.runtimeTicks)
        let chapters = audiobookChapters[id] ?? []
        let description = audiobookDescriptions[id] ?? ""
        let record: [String: String] = ["source": source, "description": description]
        saveListeningValue(record, "fileMetadata", id)
        let data = try? JSONSerialization.data(withJSONObject: chapters.map(\.cacheJSON))
        listeningDefaults.set(data, forKey: listeningKey("chapters", itemID: id))
    }
    func restoreAudiobookFileMetadata(_ item: MediaItem) {
        guard let source = item.sources.first,
              let record: [String: String] = listeningValue("fileMetadata", item.id),
              record["source"] == source.id + "|" + String(item.runtimeTicks) else { return }
        audiobookDescriptions[item.id] = record["description"]
        if let data = listeningDefaults.data(forKey: listeningKey("chapters", itemID: item.id)),
           let rows = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] {
            audiobookChapters[item.id] = rows.enumerated().map { MediaChapter($0.element, index: $0.offset) }
        }
    }
    func takeAudiobookRecovery(_ item: MediaItem) -> Double? {
        guard let source = currentChoice?.source, activeAudiobook?.id == item.id else { return nil }
        let key = item.id + "|" + source.id
        let checkpoint: AudiobookCheckpoint? = listeningValue("recovery", key)
        listeningDefaults.removeObject(forKey: listeningKey("recovery", itemID: key))
        audiobookRevision += 1
        return checkpoint?.position
    }
    func audiobookRecovery(_ item: MediaItem) -> Double? {
        guard let source = currentChoice?.source, activeAudiobook?.id == item.id else { return nil }
        let checkpoint: AudiobookCheckpoint? = listeningValue("recovery", item.id + "|" + source.id)
        return checkpoint?.position
    }
    func audiobookStart(_ choice: PlaybackChoice) -> Double {
        let item = choice.item
        let checkpoint: AudiobookCheckpoint? = listeningValue("checkpoint", item.id + "|" + choice.source.id)
        let serverPosition = Double(item.resumeTicks) / 10_000_000
        guard !item.isPlayed, let checkpoint else { return serverPosition }
        if checkpoint.agrees(with: item.resumeTicks) {
            return checkpoint.position
        }
        if abs(checkpoint.position - serverPosition) > 2 {
            saveListeningValue(checkpoint, "recovery", item.id + "|" + choice.source.id)
        }
        return serverPosition
    }
    func checkpointAudiobook() {
        guard let choice = currentChoice, choice.item.isAudiobook, player.audioStarted,
              !player.endedNormally, player.position.isFinite, api.context != nil else { return }
        saveListeningValue(AudiobookCheckpoint(position: player.position, serverTicks: audiobookState.baselineTicks,
                                               reportedTicks: audiobookState.reportedTicks),
                           "checkpoint", choice.item.id + "|" + choice.source.id)
    }
    func clearAudiobookCheckpoint(_ choice: PlaybackChoice) {
        listeningDefaults.removeObject(forKey: listeningKey("checkpoint", itemID: choice.item.id + "|" + choice.source.id))
    }

    func cancelAudiobookTimer() {
        audiobookState.timer?.cancel()
        audiobookState.timer = nil
        audiobookState.timerLabel = nil
        if let volume = audiobookState.fadeVolume { player.setVolume(volume) }
        audiobookState.fadeVolume = nil
        audiobookRevision += 1
    }
    func startAudiobookTimer(minutes: Int? = nil, chapterEnd: Double? = nil) {
        cancelAudiobookTimer()
        guard let id = activeAudiobook?.id, minutes != nil || chapterEnd != nil else { return }
        let clock = ContinuousClock()
        let deadline = minutes.map { clock.now + .seconds($0 * 60) }
        audiobookState.timer = Task { @MainActor [weak self] in
            while !Task.isCancelled, let self, self.activeAudiobook?.id == id {
                let remaining: Double
                if let deadline {
                    let components = clock.now.duration(to: deadline).components
                    remaining = Double(components.seconds) + Double(components.attoseconds) / 1e18
                    self.audiobookState.timerLabel = audiobookDuration(remaining)
                } else if let chapterEnd {
                    remaining = (chapterEnd - self.player.position) / self.player.speed
                    self.audiobookState.timerLabel = "Chapter ends at " + listeningTime(chapterEnd)
                } else { return }
                self.audiobookRevision += 1
                if remaining <= 0 {
                    if self.player.isPlaying { self.toggleAudiobook() }
                    self.cancelAudiobookTimer()
                    return
                }
                if remaining <= 3, self.player.isPlaying {
                    let volume = self.audiobookState.fadeVolume ?? self.player.volume
                    self.audiobookState.fadeVolume = volume
                    self.player.setVolume(max(0, Int(Double(volume) * remaining / 3)))
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    func audiobookExport(_ item: MediaItem) -> Data? {
        let export = AudiobookExport(title: item.name, edition: audiobookMetadata[item.id], customCover: audiobookCover(item) != nil,
                                     bookmarks: audiobookBookmarks(item.id))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try? encoder.encode(export)
    }

    func importAudiobookEdition(_ data: Data, item: MediaItem) throws {
        guard data.count <= 1_000_000 else { throw CocoaError(.fileReadTooLarge) }
        let export = try JSONDecoder().decode(AudiobookExport.self, from: data)
        guard export.version == 1, export.title == item.name, let edition = export.edition else {
            throw CocoaError(.fileReadCorruptFile)
        }
        rememberAudiobookEdition(edition, itemID: item.id)
        selectAudiobookCover(export.customCover, itemID: item.id)
    }

    func scheduleAudiobookReminder(_ item: MediaItem, after seconds: TimeInterval) async throws -> Bool {
        let generation = sessionGeneration
        let center = UNUserNotificationCenter.current()
        guard try await center.requestAuthorization(options: [.alert, .sound]),
              generation == sessionGeneration else { return false }
        let content = UNMutableNotificationContent()
        content.title = "Continue Listening"
        content.body = item.name
        content.sound = .default
        try await center.add(UNNotificationRequest(identifier: listeningKey("reminder", itemID: item.id),
                                                   content: content,
                                                   trigger: UNTimeIntervalNotificationTrigger(timeInterval: seconds, repeats: false)))
        return true
    }

    func cancelAudiobookReminder(_ item: MediaItem) {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [listeningKey("reminder", itemID: item.id)])
    }

    private func listeningValue<T: Decodable>(_ name: String, _ id: String) -> T? {
        guard let data = listeningDefaults.data(forKey: listeningKey(name, itemID: id)) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }
    private func saveListeningValue<T: Encodable>(_ value: T, _ name: String, _ id: String) {
        if let data = try? JSONEncoder().encode(value) {
            listeningDefaults.set(data, forKey: listeningKey(name, itemID: id))
        }
    }
}

struct AudiobookMiniControls: View {
    @ObservedObject var model: AppModel
    @ObservedObject var player: PlayerHost
    let item: MediaItem

    var body: some View {
        HStack(spacing: 12) {
            ArtworkView(api: model.api, item: item, width: 96, contentMode: .fit, coverOverride: model.audiobookCover(item), localCover: model.audiobookLocalCoverURL(item))
                .frame(width: 44, height: 44).clipShape(RoundedRectangle(cornerRadius: 8))
            Button { model.reopenAudiobook() } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.name).lineLimit(1)
                    let chapters = AudiobookChapters.named(item.chapters.isEmpty ? player.embeddedChapters : item.chapters,
                                                           using: model.audiobookMetadata[item.id])
                    let chapter = chapters.last { $0.start <= player.position }
                    Text(chapter.map { AudiobookChapters.displayName($0.name) } ?? audiobookDuration(player.position))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    let start = chapter?.start ?? 0
                    let end = chapters.first { $0.start > start }?.start ?? player.duration
                    WatchProgress(fraction: (player.position - start) / max(1, end - start))
                        .frame(maxWidth: 220)
                }
            }.buttonStyle(QuietButtonStyle()).accessibilityLabel("Open audiobook player")
            Spacer(minLength: 4)
            if player.endedNormally {
                Button("Listen Again") { model.play(item, startSeconds: 0) }
            } else {
                HStack(spacing: 2) {
                    Button { model.audiobookSkip(backward: true) } label: { Image(systemName: "gobackward").accessibilityLabel("Skip back") }
                    Button { model.toggleAudiobook() } label: {
                        Image(systemName: player.isPaused ? "play.fill" : "pause.fill")
                            .accessibilityLabel(player.isPaused ? "Play" : "Pause")
                    }
                    Button { model.audiobookSkip(backward: false) } label: { Image(systemName: "goforward").accessibilityLabel("Skip forward") }
                }.disabled(!player.audioStarted || model.playbackLoading)
            }
            Menu("\(player.speed.formatted())×") {
                ForEach([0.5, 0.75, 1, 1.25, 1.5, 1.75, 2, 2.5, 3], id: \.self) { rate in
                    Button("\(rate.formatted())×") { model.setAudiobookSpeed(rate) }
                }
            }.disabled(!player.audioStarted || player.endedNormally)
            Button { model.stopAudiobook() } label: { Image(systemName: "stop.fill").accessibilityLabel("Stop") }
        }.buttonStyle(ToolbarIconStyle()).padding(10).modifier(FloatingSurface())
    }
}
