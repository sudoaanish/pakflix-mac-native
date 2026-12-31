import Foundation
import Security

/// Jellyfin's delivery contract is independent of the source's IsExternal flag.
enum SubtitleDeliveryMethod: Hashable, Sendable {
    case missing, encode, embed, external, hls, drop, invalid
    init(_ value: Any?) {
        guard let value, !(value is NSNull) else { self = .missing; return }
        if let text = value as? String {
            switch text.lowercased() {
            case "encode": self = .encode
            case "embed": self = .embed
            case "external": self = .external
            case "hls": self = .hls
            case "drop": self = .drop
            default: self = .invalid
            }
        } else if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            let methods: [Self] = [.encode,.embed,.external,.hls,.drop]
            let n = number.doubleValue
            self = n.rounded() == n && n >= 0 && n < 5 ? methods[Int(n)] : .invalid
        } else { self = .invalid }
    }
}

struct MediaStream: Identifiable, Hashable {
    let index: Int
    let type: String
    let codec: String
    let title: String
    let language: String
    let channels: Int
    let width: Int
    let height: Int
    let videoRange: String
    let isDefault: Bool
    let isExternal: Bool
    let isHearingImpaired: Bool
    let isForced: Bool
    let deliveryURL: String?
    let deliveryMethod: SubtitleDeliveryMethod
    let malformedDeliveryURL: Bool
    let supportsExternalStream: Bool?
    var id: Int { index }

    init(_ json: [String: Any]) {
        index = json["Index"] as? Int ?? 0
        type = json["Type"] as? String ?? ""
        codec = json["Codec"] as? String ?? ""
        title = json["DisplayTitle"] as? String ?? ""
        language = json["Language"] as? String ?? ""
        width = json["Width"] as? Int ?? 0; height = json["Height"] as? Int ?? 0; videoRange = json["VideoRangeType"] as? String ?? json["VideoRange"] as? String ?? ""
        channels = json["Channels"] as? Int ?? 0
        isDefault = json["IsDefault"] as? Bool ?? false
        isExternal = json["IsExternal"] as? Bool ?? false
        isHearingImpaired = json["IsHearingImpaired"] as? Bool ?? false
        isForced = json["IsForced"] as? Bool ?? false
        deliveryURL = json["DeliveryUrl"] as? String
        deliveryMethod = SubtitleDeliveryMethod(json["DeliveryMethod"])
        malformedDeliveryURL = json["DeliveryUrl"] != nil && !(json["DeliveryUrl"] is NSNull) && !(json["DeliveryUrl"] is String)
        supportsExternalStream = json["SupportsExternalStream"] as? Bool
    }
}

func preferredEnglishSubtitle(_ streams: [MediaStream]) -> Int? {
    streams.filter {
        let language = $0.language.lowercased()
        let english = ["en", "eng", "english"].contains(language) || language.hasPrefix("en-") || ((language.isEmpty || language == "und") && $0.title.localizedCaseInsensitiveContains("English"))
        return $0.type == "Subtitle" && english
    }
        .sorted {
            func score(_ s: MediaStream) -> Int { (s.isForced ? 0 : 100) + (s.isHearingImpaired || s.title.localizedCaseInsensitiveContains("SDH") || s.title.localizedCaseInsensitiveContains("Closed Caption") || s.title.range(of: "\\bCC\\b", options: [.regularExpression, .caseInsensitive]) != nil ? 20 : 0) + (s.isDefault ? 1 : 0) }
            return score($0) == score($1) ? $0.index < $1.index : score($0) > score($1)
        }.first?.index
}

struct MediaSource: Identifiable, Hashable {
    let id: String
    let container: String
    let path: String?
    let streams: [MediaStream]
    let directStreamURL: String?
    let transcodingURL: String?
    let supportsDirectPlay: Bool
    let defaultSubtitleIndex: Int?
    let transcodeReasons: [String]

    init(_ json: [String: Any]) {
        id = json["Id"] as? String ?? ""
        container = json["Container"] as? String ?? ""
        path = (json["Path"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        streams = (json["MediaStreams"] as? [[String: Any]] ?? []).map(MediaStream.init)
        directStreamURL = json["DirectStreamUrl"] as? String
        transcodingURL = json["TranscodingUrl"] as? String
        supportsDirectPlay = json["SupportsDirectPlay"] as? Bool ?? false
        defaultSubtitleIndex = json["DefaultSubtitleStreamIndex"] as? Int
        let reasons = (json["TranscodeReasons"] as? [String]) ?? (json["TranscodeReasons"] as? String)?.components(separatedBy: ",") ?? []
        transcodeReasons = reasons.map { $0.trimmingCharacters(in: .whitespaces) }.filter {
            !$0.isEmpty && $0.count <= 80 && $0.range(of: "^[A-Za-z][A-Za-z0-9]*$", options: .regularExpression) != nil
        }
    }
}

struct MediaItem: Identifiable, Hashable {
    let id: String
    let name: String
    let kind: String
    let overview: String
    let artists: [String]
    let audiobookASIN: String?
    let audiobookParentID: String?
    let year: Int?
    let rating: String
    let runtimeTicks: Int64
    let resumeTicks: Int64
    let genres: [String]
    let tags: [String]
    let sources: [MediaSource]
    let seriesID: String?
    let seriesName: String?
    let seasonID: String?
    let indexNumber: Int?
    let seasonNumber: Int?
    let isFavorite: Bool
    let imageTag: String?
    let logoTag: String?
    let backdropTag: String?
    let people: [MediaPerson]
    let chapters: [MediaChapter]
    let studios: [String]
    let taglines: [String]
    let communityRating: Double?
    let isPlayed: Bool
    let lastPlayedDate: Date?
    let hasSegments: Bool
    let extraType: String?
    let inheritedArtwork: [String: String]
    let thumbTag: String?
    let criticRating: Double?
    let storagePath: String?
    let premiereDate: String?
    let externalLinks: [ProviderLink]
    let trailerLinks: [URL]
    let childCount: Int?
    let unplayedCount: Int?
    let trickplay: [String: [String: TrickplayInfo]]
    let dateCreated: Date?
    let dateLastMediaAdded: Date?

    init(_ json: [String: Any]) {
        id = json["Id"] as? String ?? UUID().uuidString
        name = json["Name"] as? String ?? "Untitled"
        kind = json["Type"] as? String ?? "Movie"
        overview = json["Overview"] as? String ?? ""
        artists = json["Artists"] as? [String] ?? []
        let providerIDs = json["ProviderIds"] as? [String: String] ?? [:]
        audiobookASIN = providerIDs.first { ["asin", "audible", "audnexus"].contains($0.key.lowercased()) }?.value
        audiobookParentID = json["ParentId"] as? String
        year = json["ProductionYear"] as? Int
        rating = json["OfficialRating"] as? String ?? ""
        runtimeTicks = (json["RunTimeTicks"] as? NSNumber)?.int64Value ?? 0
        let user = json["UserData"] as? [String: Any] ?? [:]
        resumeTicks = (user["PlaybackPositionTicks"] as? NSNumber)?.int64Value ?? 0
        isFavorite = user["IsFavorite"] as? Bool ?? false
        isPlayed = user["Played"] as? Bool ?? false
        genres = json["Genres"] as? [String] ?? []
        tags = json["Tags"] as? [String] ?? []
        sources = (json["MediaSources"] as? [[String: Any]] ?? []).map(MediaSource.init)
        seriesID = json["SeriesId"] as? String
        seriesName = json["SeriesName"] as? String
        seasonID = json["SeasonId"] as? String
        indexNumber = json["IndexNumber"] as? Int
        seasonNumber = json["ParentIndexNumber"] as? Int
        let imageTags = json["ImageTags"] as? [String: String] ?? [:]
        imageTag = imageTags["Primary"].flatMap { $0.isEmpty ? nil : $0 }
        logoTag = imageTags["Logo"].flatMap { $0.isEmpty ? nil : $0 }
        backdropTag = (json["BackdropImageTags"] as? [String])?.first.flatMap { $0.isEmpty ? nil : $0 }
        inheritedArtwork = Dictionary(uniqueKeysWithValues: ["ParentBackdropItemId", "ParentLogoItemId", "ParentThumbItemId", "SeriesId", "ParentLogoImageTag", "ParentThumbImageTag", "SeriesPrimaryImageTag"].compactMap { key in (json[key] as? String).map { (key, $0) } })
        thumbTag = imageTags["Thumb"]
        criticRating = (json["CriticRating"] as? NSNumber)?.doubleValue
        storagePath = (json["Path"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        premiereDate = json["PremiereDate"] as? String
        trailerLinks = (json["RemoteTrailers"] as? [[String: Any]] ?? []).compactMap { row in
            guard let value = row["Url"] as? String, let url = URL(string: value),
                  url.scheme?.lowercased() == "https", let host = url.host?.lowercased(),
                  ["youtube.com", "www.youtube.com", "m.youtube.com", "youtu.be", "vimeo.com", "player.vimeo.com"].contains(host),
                  url.user == nil, url.password == nil else { return nil }
            return url
        }
        externalLinks = (json["ExternalUrls"] as? [[String:Any]] ?? []).compactMap(ProviderLink.init)
        childCount = json["ChildCount"] as? Int; unplayedCount = user["UnplayedItemCount"] as? Int
        trickplay = (json["Trickplay"] as? [String:[String:[String:Any]]] ?? [:]).mapValues { $0.mapValues(TrickplayInfo.init) }
        people = (json["People"] as? [[String: Any]] ?? []).map(MediaPerson.init)
        chapters = (json["Chapters"] as? [[String: Any]] ?? []).enumerated().map { MediaChapter($0.element, index: $0.offset) }
        studios = (json["Studios"] as? [[String: Any]] ?? []).compactMap { $0["Name"] as? String }
        taglines = json["Taglines"] as? [String] ?? []
        communityRating = (json["CommunityRating"] as? NSNumber)?.doubleValue
        hasSegments = json["HasSegments"] as? Bool ?? false
        extraType = json["ExtraType"] as? String
        let fractional = ISO8601DateFormatter(); fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let standard = ISO8601DateFormatter()
        lastPlayedDate = (user["LastPlayedDate"] as? String).flatMap { fractional.date(from: $0) ?? standard.date(from: $0) }
        dateCreated = (json["DateCreated"] as? String).flatMap { fractional.date(from: $0) ?? standard.date(from: $0) }
        dateLastMediaAdded = (json["DateLastMediaAdded"] as? String).flatMap { fractional.date(from: $0) ?? standard.date(from: $0) }
    }

    var recentShowLabel: String? {
        guard kind == "Series" else { return nil }
        let cutoff = Date().addingTimeInterval(-14 * 24 * 60 * 60)
        if let dateCreated, dateCreated > cutoff { return "New series" }
        if let dateLastMediaAdded, dateLastMediaAdded > cutoff { return "New episodes" }
        return nil
    }

    var isAudiobook: Bool { kind == "AudioBook" }
    var isPlayable: Bool { isAudiobook || kind == "Movie" || kind == "Episode" || kind == "Video" }
    var runtimeMinutes: Int { Int(runtimeTicks / 600_000_000) }
    var cacheJSON: [String: Any] {
        var json: [String: Any] = [
            "Id": id, "Name": name, "Type": kind, "Overview": overview,
            "OfficialRating": rating, "RunTimeTicks": runtimeTicks,
            "Genres": genres, "Tags": tags,
            "UserData": ["PlaybackPositionTicks": resumeTicks, "IsFavorite": isFavorite, "Played": isPlayed],
            "ImageTags": ["Primary": imageTag ?? "", "Logo": logoTag ?? ""],
            "BackdropImageTags": backdropTag.map { [$0] } ?? [],
            "MediaSources": sources.map(\.safeCacheJSON), "People": people.map(\.cacheJSON), "Chapters": chapters.map(\.cacheJSON),
            "Studios": studios.map { ["Name": $0] }, "Taglines": taglines,
            "HasSegments": hasSegments, "Trickplay": trickplay.mapValues { $0.mapValues(\.cacheJSON) },
            "ExternalUrls": externalLinks.map { ["Name": $0.name, "Url": $0.url.absoluteString] }

        ]
        if !artists.isEmpty { json["Artists"] = artists }
        if let audiobookASIN { json["ProviderIds"] = ["ASIN": audiobookASIN] }
        if let audiobookParentID { json["ParentId"] = audiobookParentID }
        for (key, value) in inheritedArtwork { json[key] = value }
        if let thumbTag { var tags = json["ImageTags"] as! [String:String]; tags["Thumb"] = thumbTag; json["ImageTags"] = tags }
        if let criticRating { json["CriticRating"] = criticRating }
        if let premiereDate { json["PremiereDate"] = premiereDate }
        if let childCount { json["ChildCount"] = childCount }
        if let unplayedCount { var data = json["UserData"] as! [String:Any]; data["UnplayedItemCount"] = unplayedCount; json["UserData"] = data }
        if let year { json["ProductionYear"] = year }
        if let seriesID { json["SeriesId"] = seriesID }
        if let seriesName { json["SeriesName"] = seriesName }
        if let seasonID { json["SeasonId"] = seasonID }
        if let indexNumber { json["IndexNumber"] = indexNumber }
        if let seasonNumber { json["ParentIndexNumber"] = seasonNumber }
        if let communityRating { json["CommunityRating"] = communityRating }
        if let dateCreated { json["DateCreated"] = ISO8601DateFormatter().string(from: dateCreated) }
        if let dateLastMediaAdded { json["DateLastMediaAdded"] = ISO8601DateFormatter().string(from: dateLastMediaAdded) }
        if let extraType { json["ExtraType"] = extraType }
        return json
    }
}

struct MediaPerson: Identifiable, Hashable {
    let id: String
    let name: String
    let role: String
    let type: String
    let imageTag: String?
    init(_ json: [String: Any]) {
        id = json["Id"] as? String ?? ""
        name = json["Name"] as? String ?? ""
        role = json["Role"] as? String ?? ""
        type = json["Type"] as? String ?? ""
        imageTag = json["PrimaryImageTag"] as? String
    }
    init(searchResult: MediaItem) {
        id = searchResult.id
        name = searchResult.name
        role = ""
        type = ""
        imageTag = searchResult.imageTag
    }
    var cacheJSON: [String: Any] { ["Id": id, "Name": name, "Role": role, "Type": type, "PrimaryImageTag": imageTag ?? ""] }
}

struct MediaChapter: Identifiable, Hashable {
    let id: String
    let name: String
    let start: Double
    let imageTag: String?
    let index: Int
    init(_ json: [String: Any], index: Int = 0) {
        self.index = index
        let ticks = (json["StartPositionTicks"] as? NSNumber)?.int64Value ?? 0
        id = String(ticks)
        name = json["Name"] as? String ?? "Chapter"
        start = Double(ticks) / 10_000_000
        imageTag = json["ImageTag"] as? String
    }
    var cacheJSON: [String: Any] { ["Name": name, "StartPositionTicks": Int64(start * 10_000_000), "ImageTag": imageTag ?? ""] }
}

struct Session: Codable {
    let serverUrl: String
    let serverName: String
    let userId: String
    let userName: String
    let accessToken: String
    let deviceId: String

    enum CodingKeys: String, CodingKey {
        case serverUrl, serverName, userId, userName, accessToken, deviceId
    }

    init(serverUrl: String, serverName: String, userId: String, userName: String,
         accessToken: String, deviceId: String) {
        self.serverUrl = serverUrl
        self.serverName = serverName
        self.userId = userId
        self.userName = userName
        self.accessToken = accessToken
        self.deviceId = deviceId
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        serverUrl = try values.decode(String.self, forKey: .serverUrl)
        serverName = try values.decode(String.self, forKey: .serverName)
        userId = try values.decode(String.self, forKey: .userId)
        userName = try values.decode(String.self, forKey: .userName)
        accessToken = try values.decode(String.self, forKey: .accessToken)
        // Older desktop sessions did not persist a device ID.
        deviceId = try values.decodeIfPresent(String.self, forKey: .deviceId) ?? "pakflix-macos-client"
    }
}


extension MediaItem {
    var episodeLabel: String { "\(seasonNumber.map { "S\($0):" } ?? "")\(indexNumber.map { "E\($0)" } ?? "")" }
    var actionLabel: String {
        let verb = resumeTicks > 0 ? "Resume" : "Play"
        return kind == "Episode" && !episodeLabel.isEmpty ? "\(verb) \(episodeLabel) · \(name)" : verb
    }
}

struct ProviderLink: Hashable {
    let name: String; let url: URL
    init?(_ json: [String:Any]) {
        guard let name = json["Name"] as? String, let value = json["Url"] as? String, let url = NetworkPolicy.publicLink(value) else { return nil }
        self.name = name; self.url = url
    }
}
struct TrickplayInfo: Hashable {
    let width, height, columns, rows, count, interval: Int
    init(_ json: [String:Any]) { width = json["Width"] as? Int ?? 0; height = json["Height"] as? Int ?? 0; columns = json["TileWidth"] as? Int ?? 0; rows = json["TileHeight"] as? Int ?? 0; count = json["ThumbnailCount"] as? Int ?? 0; interval = json["Interval"] as? Int ?? 0 }
    func location(seconds: Double) -> (sheet: Int, column: Int, row: Int)? {
        guard width > 0, height > 0, columns > 0, rows > 0, count > 0, interval > 0, seconds.isFinite else { return nil }
        let (capacity, overflow) = columns.multipliedReportingOverflow(by: rows)
        guard !overflow else { return nil }
        let raw = max(0, seconds * 1000 / Double(interval))
        let index = raw >= Double(count - 1) ? count - 1 : Int(raw)
        let local = index % capacity
        return (index / capacity, local % columns, local / columns)
    }
    var cacheJSON: [String:Any] { ["Width":width,"Height":height,"TileWidth":columns,"TileHeight":rows,"ThumbnailCount":count,"Interval":interval] }
}
enum VideoContentPolicy {
    static func permits(_ item: MediaItem) -> Bool { ["Movie","Series","Season","Episode","Video","BoxSet"].contains(item.kind) }
}

extension MediaItem {
    var hasBackdrop: Bool { backdropTag != nil || inheritedArtwork["ParentBackdropItemId"] != nil }
    var wideArtworkOrder: [String] {
        let hasThumb = thumbTag != nil || inheritedArtwork["ParentThumbItemId"] != nil
        if hasThumb { return hasBackdrop ? ["Thumb", "Backdrop", "Primary"] : ["Thumb", "Primary"] }
        return hasBackdrop ? ["Backdrop", "Primary"] : ["Primary"]
    }
    var hasLogo: Bool { logoTag != nil || inheritedArtwork["ParentLogoItemId"] != nil }
    var cast: [MediaPerson] { people.filter { $0.type == "Actor" } }
    var guestStars: [MediaPerson] { people.filter { $0.type == "GuestStar" } }
    var crew: [MediaPerson] { people.filter { !["Actor","GuestStar"].contains($0.type) } }
}

extension MediaStream {
    var safeCacheJSON: [String:Any] { ["Index":index,"Type":type,"Codec":codec,"DisplayTitle":title,"Language":language,"Channels":channels,"Width":width,"Height":height,"VideoRangeType":videoRange,"IsDefault":isDefault,"IsExternal":isExternal,"IsHearingImpaired":isHearingImpaired,"IsForced":isForced] }
}
extension MediaSource {
    var safeCacheJSON: [String:Any] { ["Id":id,"Container":container,"MediaStreams":streams.map(\.safeCacheJSON),"SupportsDirectPlay":supportsDirectPlay] }
}
