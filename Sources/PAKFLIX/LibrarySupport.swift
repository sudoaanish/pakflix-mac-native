import AppKit
import CryptoKit
import ImageIO
import Foundation
import SwiftUI

struct SearchFacet: Hashable, Identifiable {
    enum Kind: String { case genre = "Genre", tag = "Tag" }
    static let itemTypes = "Movie,Series,Episode,AudioBook"
    let kind: Kind
    let name: String
    var id: Self { self }
    var title: String { kind.rawValue + " · " + name }
    var genre: String? { kind == .genre ? name : nil }
    var tag: String? { kind == .tag ? name : nil }
}

struct WatchRecommendations {
    let seed: MediaItem
    let items: [MediaItem]

    static func ranked(_ candidates: [MediaItem], for seed: MediaItem) -> [MediaItem] {
        let tags = Set(seed.tags.map { $0.lowercased() })
        let genres = Set(seed.genres.map { $0.lowercased() })
        let people = Set(seed.people.map(\.id).filter { !$0.isEmpty })
        let eligible = uniqueItems(candidates).filter {
            $0.id != seed.id && !$0.isPlayed && ["Movie", "Series"].contains($0.kind) && $0.extraType == nil
        }
        return eligible.map { item in
            let score = tags.intersection(item.tags.map { $0.lowercased() }).count * 4
                + genres.intersection(item.genres.map { $0.lowercased() }).count
                + people.intersection(item.people.map(\.id)).count * 2
            return (item, score)
        }.sorted { $0.1 > $1.1 }.prefix(12).map(\.0)
    }
}

enum LoadPhase: Equatable {
    case idle, loading, loaded, empty, failed(String)
    var isLoading: Bool { self == .loading }
}

enum ExtraCategory: String, CaseIterable, Hashable {
    case behindTheScenes = "BehindTheScenes", deletedScenes = "DeletedScene", featurettes = "Featurette"
    case interviews = "Interview", clips = "Clip", scenes = "Scene", shorts = "Short", samples = "Sample"
    case other = "Unknown"

    init(serverValue: String?) {
        self = Self.allCases.first { $0.rawValue.caseInsensitiveCompare(serverValue ?? "") == .orderedSame } ?? .other
    }
    var title: String {
        switch self {
        case .behindTheScenes: return "Behind the Scenes"
        case .deletedScenes: return "Deleted Scenes"
        case .featurettes: return "Featurettes"
        case .interviews: return "Interviews"
        case .clips: return "Clips"
        case .scenes: return "Scenes"
        case .shorts: return "Shorts"
        case .samples: return "Samples"
        case .other: return "Other Extras"
        }
    }
    var clipLabel: String {
        switch self {
        case .deletedScenes: return "Deleted Scene"
        case .featurettes: return "Featurette"
        case .interviews: return "Interview"
        case .clips: return "Clip"
        case .scenes: return "Scene"
        case .shorts: return "Short"
        case .samples: return "Sample"
        case .other: return "Other Extra"
        case .behindTheScenes: return title
        }
    }
}

struct ExtraOrigin: Hashable {
    let ownerID: String
    let label: String
}

struct ExtrasGrid: Hashable {
    let origin: ExtraOrigin
    let category: ExtraCategory
    let items: [MediaItem]
    var key: String { "extras-grid|\(origin.ownerID)|\(category.rawValue)" }
}

extension MediaItem {
    var extraCategory: ExtraCategory { ExtraCategory(serverValue: extraType) }
    var extraDuration: String? {
        guard runtimeTicks > 0 else { return nil }
        let seconds = Int((Double(runtimeTicks) / 10_000_000).rounded())
        return seconds >= 3600
            ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
            : String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
    var ownExtraArtwork: [String] {
        [("Primary", imageTag), ("Thumb", thumbTag), ("Backdrop", backdropTag)].compactMap {
            guard let tag = $0.1, !tag.isEmpty else { return nil }
            return $0.0
        }
    }
}

func uniqueItems(_ items: [MediaItem], includeAudiobooks: Bool = false) -> [MediaItem] {
    var seen = Set<String>()
    return items.filter { !$0.id.isEmpty && (VideoContentPolicy.permits($0) || (includeAudiobooks && $0.isAudiobook)) && seen.insert($0.id).inserted }
}

func collectionReleaseOrder(_ items: [MediaItem]) -> [MediaItem] {
    let entries = items.enumerated().map { index, item in
        // Jellyfin supplies ISO 8601 dates. Compare calendar dates without shifting time zones.
        let day = item.premiereDate.map { String($0.prefix(10)) }
            .flatMap { $0.range(of: #"^[0-9]{4}-[0-9]{2}-[0-9]{2}$"#, options: .regularExpression) != nil && $0 > "0001-01-01" ? $0 : nil }
        let year = item.year.flatMap { $0 > 0 ? $0 : nil }
            ?? day.flatMap { Int($0.prefix(4)) }
        return (item: item, year: year ?? Int.max, day: day ?? "", index: index)
    }
    return entries.sorted { lhs, rhs in
        if lhs.year != rhs.year { return lhs.year < rhs.year }
        if lhs.day != rhs.day {
            if lhs.day.isEmpty { return false }
            if rhs.day.isEmpty { return true }
            return lhs.day < rhs.day
        }
        return lhs.index < rhs.index
    }.map(\.item)
}

struct PagedItems {
    let items: [MediaItem]
    let total: Int
    let returned: Int
}

struct LibraryView: Identifiable, Hashable {
    let id: String
    let name: String
    let kind: String
    var isAudiobookLibrary: Bool { kind.lowercased() == "books" }
    var isPersonalMedia: Bool { ["homevideos", "photos"].contains(kind.lowercased()) }
    var catalogKind: String? {
        switch kind.lowercased() {
        case "movies": return "Movie"
        case "tvshows": return "Series"
        case "books": return "AudioBook"
        case "homevideos", "photos": return "Folder,PhotoAlbum,Photo,Video"
        default: return nil
        }
    }
    init(_ json: [String: Any]) {
        id = json["Id"] as? String ?? ""
        name = json["Name"] as? String ?? ""
        kind = json["CollectionType"] as? String ?? ""
    }
}

struct MediaSegment: Identifiable, Hashable {
    let id: String
    let type: String
    let start: Double
    let end: Double
    init?(_ json: [String: Any]) {
        guard let startTicks = (json["StartTicks"] as? NSNumber)?.int64Value,
              let endTicks = (json["EndTicks"] as? NSNumber)?.int64Value,
              endTicks > startTicks else { return nil }
        id = json["Id"] as? String ?? "\(startTicks)-\(endTicks)"
        type = json["Type"] as? String ?? ""
        start = Double(startTicks) / 10_000_000
        end = Double(endTicks) / 10_000_000
    }
}

struct CatalogBucket {
    var items: [MediaItem] = []
    var total = 0
    var nextIndex = 0
    var phase: LoadPhase = .idle
    var loadingMore = false
    var moreError: String?
    var hasMore: Bool { nextIndex < total }

    mutating func append(_ page: PagedItems, reset: Bool) {
        if reset { items = []; nextIndex = 0 }
        var ids = Set(items.map(\.id))
        for item in page.items where ids.insert(item.id).inserted { items.append(item) }
        nextIndex += page.returned
        total = page.total
        phase = items.isEmpty ? .empty : .loaded
        moreError = nil
        loadingMore = false
    }
}

private func digest(_ text: String) -> String {
    SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
}

final class MetadataCache {
    private let folder: URL
    init(session: Session, root: URL? = nil) {
        let namespace = digest(session.serverUrl + "|" + session.userId)
        let base = root ?? AppEnvironment.current.metadataRoot
        folder = base.appendingPathComponent(namespace, isDirectory: true)
    }

    func load(_ key: String) -> PagedItems? {
        let file = folder.appendingPathComponent(digest(key)).appendingPathExtension("json")
        guard let data = try? Data(contentsOf: file),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        guard let raw = json["Items"] as? [[String: Any]], let items = try? raw.map(ValidatedPayload.media) else { return nil }
        return PagedItems(items: cacheItems(items, key: key), total: json["Total"] as? Int ?? raw.count, returned: json["Returned"] as? Int ?? raw.count)
    }

    func save(_ page: PagedItems, key: String) {
        let file = folder.appendingPathComponent(digest(key)).appendingPathExtension("json")
        let json: [String: Any] = ["Items": cacheItems(page.items, key: key).map(\.cacheJSON), "Total": page.total, "Returned": page.returned]
        guard let data = try? JSONSerialization.data(withJSONObject: json) else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }

    private func cacheItems(_ items: [MediaItem], key: String) -> [MediaItem] {
        (key.hasPrefix("personal|") || key.hasPrefix("catalog|Photo,Video|")) ? items : uniqueItems(items, includeAudiobooks: true)
    }

    func loadItem(_ id: String) -> MediaItem? { load("detail|\(id)")?.items.first }
    func saveItem(_ item: MediaItem) { save(PagedItems(items: [item], total: 1, returned: 1), key: "detail|\(item.id)") }

    func clear() { try? FileManager.default.removeItem(at: folder) }
}

actor ArtworkCache {
    static let shared = ArtworkCache()
    private var memory: [String: Data] = [:]
    private var writesSincePrune = 0
    private let maxMemoryEntries = 100
    private let maxDiskBytes = 300 * 1024 * 1024
    private let root: URL
    private let client: SessionTransport
    init(root: URL? = nil, client: SessionTransport? = nil) {
        self.root = root ?? AppEnvironment.current.artworkRoot
        self.client = client ?? URLSessionTransport(configuration: .ephemeral)
    }

    func data(for request: URLRequest, namespace: String, context: SessionContext? = nil) async throws -> Data {
        try context?.check(); try Task.checkCancellation()
        if let context { try context.validate(request) } else { try NetworkPolicy.validatePublic(request) }
        let key = digest(namespace + "|" + (request.url.map(NetworkPolicy.cacheIdentity) ?? "invalid"))
        if let data = memory[key] { return data }
        let folder = root.appendingPathComponent(digest(namespace), isDirectory: true)
        let file = folder.appendingPathComponent(key)
        if let data = try? Data(contentsOf: file) {
            let publish = {
                if self.memory.count >= self.maxMemoryEntries { self.memory.removeValue(forKey: self.memory.keys.first!) }
                self.memory[key] = data
            }
            if let context { try context.commit(publish) } else { publish() }
            return data
        }
        var uncached = request
        uncached.cachePolicy = .reloadIgnoringLocalCacheData
        let data: Data, response: URLResponse
        if let context { (data, response) = try await context.data(for: uncached) }
        else { (data, response) = try await client.data(for: uncached) }
        try context?.check(); try Task.checkCancellation()
        if (response as? HTTPURLResponse)?.statusCode == 401 { context?.authenticationRejected(); throw APIError.sessionExpired }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode), data.count < 12_000_000 else {
            throw APIError.malformedResponse
        }
        let publish = {
            if self.memory.count >= self.maxMemoryEntries { self.memory.removeValue(forKey: self.memory.keys.first!) }
            self.memory[key] = data
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? data.write(to: file, options: .atomic)
        }
        if let context { try context.commit(publish) } else { publish() }
        writesSincePrune += 1
        if writesSincePrune >= 20 { prune(); writesSincePrune = 0 }
        return data
    }

    private func prune() {
        let files = (FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey])?.allObjects as? [URL]) ?? []
        var entries = files.compactMap { url -> (URL, Int, Date)? in
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]), values.isRegularFile == true else { return nil }
            return (url, values.fileSize ?? 0, values.contentModificationDate ?? .distantPast)
        }.sorted { $0.2 < $1.2 }
        var size = entries.reduce(0) { $0 + $1.1 }
        while size > maxDiskBytes && !entries.isEmpty {
            let oldest = entries.removeFirst()
            try? FileManager.default.removeItem(at: oldest.0)
            size -= oldest.1
        }
    }

    func clear(namespace: String) {
        memory.removeAll()
        try? FileManager.default.removeItem(at: root.appendingPathComponent(digest(namespace), isDirectory: true))
    }
}

private struct DecodedArtwork: @unchecked Sendable { let image: CGImage }

enum ArtworkContentMode { case fit, fill }

struct ArtworkView: View {
    let api: JellyfinAPI
    let item: MediaItem?
    var type = "Primary"
    var width = 600
    var userID: String? = nil
    var personID: String? = nil
    var fallbackText: String? = nil
    var contentMode: ArtworkContentMode? = nil
    var ownArtworkOnly = false
    var coverOverride: URL? = nil
    var localCover: URL? = nil
    var onImage: ((CGImage) -> Void)? = nil
    var onArtworkUnavailable: (() -> Void)? = nil
    var fallbackTypes: [String] = []
    var placeholderSymbol: String? = nil
    var silentPlaceholder = false
    var fitPortraitArtwork = false
    var onArtworkType: ((String) -> Void)? = nil
    @State private var image: NSImage?
    private var bucket: Int { [128, 256, 512, 768, 1024, 1536, 1920, 2560].first { $0 >= width } ?? 2560 }
    private var revision: String { (type == "Logo" ? item?.logoTag : type == "Backdrop" ? item?.backdropTag : type == "Thumb" ? item?.thumbTag : item?.imageTag) ?? "" }
    private var mode: ArtworkContentMode { contentMode ?? (type == "Logo" ? .fit : .fill) }
    private var localCoverRevision: Date? {
        try? localCover?.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }
    private var taskKey: String {
        let identity = item?.id ?? userID ?? personID ?? ""
        let tags = ownArtworkOnly || !fallbackTypes.isEmpty
            ? [item?.imageTag, item?.thumbTag, item?.backdropTag].compactMap { $0 }.joined(separator: "|") : ""
        let localRevision = localCoverRevision?.timeIntervalSinceReferenceDate ?? 0
        return [api.context?.id.uuidString ?? "", identity, type, String(bucket), revision,
                coverOverride?.absoluteString ?? "", String(localRevision), String(ownArtworkOnly),
                fallbackTypes.joined(separator: ","), tags].joined(separator: "|")
    }

    var body: some View {
        Group {
            if let image {
                if mode == .fit || (fitPortraitArtwork && image.size.height > image.size.width) { Image(nsImage: image).resizable().scaledToFit() }
                else { Image(nsImage: image).resizable().scaledToFill() }
            } else if silentPlaceholder { Color.clear }
            else if let placeholderSymbol {
                Brand.surface.overlay { Image(systemName: placeholderSymbol).font(.system(size: 38)).foregroundStyle(.secondary) }
            } else if type == "Logo" { Text(item?.name ?? "").font(.system(size: 30, weight: .bold)).lineLimit(2) }
            else {
                Brand.surface.overlay {
                    Text(fallbackText ?? item?.name ?? "").font(.system(size: userID == nil ? 15 : 20, weight: .semibold))
                        .foregroundColor(.white.opacity(0.85)).multilineTextAlignment(.center).lineLimit(3).padding(12)
                }
            }
        }
        .accessibilityHidden(true)
        .task(id: taskKey) {
            guard let owner = api.context, api.owns(owner), let namespace = api.cacheNamespace else { image = nil; return }
            if ownArtworkOnly || item?.isAudiobook == true || !fallbackTypes.isEmpty || placeholderSymbol != nil || silentPlaceholder { image = nil }
            if let localCover, let cover = NSImage(contentsOf: localCover),
               let cg = cover.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                image = cover
                onImage?(cg)
                return
            }
            if let coverOverride = AudiobookMetadata.approvedCover(coverOverride),
               let data = try? await ArtworkCache.shared.data(for: URLRequest(url: coverOverride), namespace: "audible-cover"),
               api.owns(owner), !Task.isCancelled, let cover = NSImage(data: data),
               let cg = cover.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                image = cover
                onImage?(cg)
                return
            }
            let types: [String]
            if let item, item.isAudiobook {
                types = ["Primary"] + item.ownExtraArtwork.filter { $0 != "Primary" }
            } else {
                types = ownArtworkOnly ? item?.ownExtraArtwork ?? [] : [type] + fallbackTypes
            }
            for candidate in types {
                guard api.owns(owner), !Task.isCancelled else { return }
                guard let request = api.artworkRequest(item: item, type: candidate, width: bucket, userID: userID, personID: personID),
                      let data = try? await ArtworkCache.shared.data(for: request, namespace: namespace, context: owner) else { continue }
                let decoded = await Task.detached(priority: .utility) { () -> DecodedArtwork? in
                    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                          let cg = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else { return nil }
                    return DecodedArtwork(image: cg)
                }.value
                guard api.owns(owner), !Task.isCancelled else { return }
                if let decoded { image = NSImage(cgImage: decoded.image, size: .zero); onImage?(decoded.image); onArtworkType?(candidate); return }
            }
            if api.owns(owner), !Task.isCancelled { onArtworkUnavailable?() }
        }
    }
}
