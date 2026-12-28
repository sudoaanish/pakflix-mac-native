import AVFoundation
import Foundation
import Synchronization

/// An audio-only player fed by the same session-owned loopback gateway as mpv.
@MainActor
final class AudiobookAVPlayer {
    private let url: URL
    let item: AVPlayerItem
    let player: AVPlayer
    private(set) var wantsPlayback = true
    private(set) var seekTarget: Double?
    private(set) var ended = false
    private(set) var seekFailed = false
    private var seekID = UUID()
    private var updateTask: Task<Void, Never>?
    private var metadataTask: Task<Void, Never>?
    private var effectsTask: Task<Void, Never>?
    private var effects: AudiobookAudioEffects?
    var audioLevels: AudiobookAudioLevels? { effects?.levels }

    func configureEffects(lighting: Bool, leveling: Bool) {
        effects?.leveling.store(leveling, ordering: .relaxed)
        guard lighting || leveling else {
            effectsTask?.cancel()
            effectsTask = nil
            return
        }
        guard effects == nil else { return }
        effectsTask?.cancel()
        let asset = item.asset
        effectsTask = Task { @MainActor [weak self] in
            guard let track = try? await asset.loadTracks(withMediaType: .audio).first,
                  let self, !Task.isCancelled else { return }
            let processor = AudiobookAudioEffects()
            processor.leveling.store(leveling, ordering: .relaxed)
            guard let mix = processor.mix(track: track) else { return }
            item.audioMix = mix
            effects = processor
        }
    }
    private var endObserver: NSObjectProtocol?
    private(set) var chapters: [MediaChapter] = []
    private(set) var summary: String?

    static func supports(_ choice: PlaybackChoice) -> Bool {
        choice.item.isAudiobook && choice.method == "Direct Play"
            && ["m4b", "m4a", "mp4"].contains(choice.source.container.lowercased())
            && !choice.source.streams.contains { $0.type == "Video" }
            && choice.source.streams.filter { $0.type == "Audio" }.map { $0.codec.lowercased() } == ["aac"]
    }

    init(url: URL, start: Double, speed: Double, volume: Int, changed: @escaping @MainActor () -> Void) {
        self.url = url
        let asset = AVURLAsset(url: url, options: [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
        ])
        item = AVPlayerItem(asset: asset)
        item.audioTimePitchAlgorithm = .timeDomain
        player = AVPlayer(playerItem: item)
        player.volume = Float(volume) / 100
        player.defaultRate = Float(speed)
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                ended = true
                changed()
            }
        }
        if start > 0 { seek(start) }
        player.play()
        updateTask = Task { @MainActor in
            while !Task.isCancelled {
                changed()
                do { try await Task.sleep(for: .milliseconds(100)) }
                catch { return }
            }
        }
    }

    func loadMetadata() {
        guard metadataTask == nil else { return }
        let asset = item.asset
        let url = self.url
        metadataTask = Task { @MainActor [weak self] in
            let groups = (try? await asset.loadChapterMetadataGroups(bestMatchingPreferredLanguages: Locale.preferredLanguages)) ?? []
            var rows: [[String: Any]] = []
            for group in groups {
                let title = AVMetadataItem.metadataItems(from: group.items, filteredByIdentifier: .commonIdentifierTitle).first
                let name: String?
                if let title { name = try? await title.load(.stringValue) }
                else { name = nil }
                rows.append(["time": group.timeRange.start.seconds, "title": name ?? ""])
            }
            let chapters = rows.isEmpty ? (try? await M4BChapterList.read(from: url)) ?? [] : AudiobookChapters.embedded(rows)
            let common = (try? await asset.load(.commonMetadata)) ?? []
            let description = AVMetadataItem.metadataItems(from: common, filteredByIdentifier: .commonIdentifierDescription).first
            let summary: String?
            if let description { summary = try? await description.load(.stringValue) }
            else { summary = nil }
            guard let self, !Task.isCancelled else { return }
            self.summary = summary
            self.chapters = chapters
        }
    }

    func toggle() {
        wantsPlayback.toggle()
        if wantsPlayback { player.play() }
        else { player.pause() }
    }

    func seek(_ seconds: Double) {
        let id = UUID()
        seekID = id
        seekTarget = seconds
        seekFailed = false
        let time = CMTime(seconds: seconds, preferredTimescale: 600)
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor [weak self] in
                guard let self, self.seekID == id else { return }
                self.seekTarget = nil
                self.seekFailed = !finished
            }
        }
    }

    func setSpeed(_ rate: Double) {
        player.defaultRate = Float(rate)
        if wantsPlayback && player.rate != 0 { player.rate = Float(rate) }
    }

    func stop() {
        updateTask?.cancel()
        metadataTask?.cancel()
        effectsTask?.cancel()
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        seekID = UUID()
        item.cancelPendingSeeks()
        player.pause()
        player.replaceCurrentItem(with: nil)
    }
}
