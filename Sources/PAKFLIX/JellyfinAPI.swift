import Foundation
import CryptoKit

enum APIError: LocalizedError {
    case sessionExpired
    case notSignedIn
    case invalidURL
    case server(Int)
    case noPlayableSource
    case malformedResponse

    var errorDescription: String? {
        switch self {
        case .sessionExpired: "Your Jellyfin session has expired. Sign in again."
        case .notSignedIn: "Sign in to your Jellyfin server."
        case .invalidURL: "The server URL is invalid."
        case .server(let code): "Jellyfin returned HTTP \(code)."
        case .noPlayableSource: "Jellyfin did not provide a playable media source."
        case .malformedResponse: "The server returned an unexpected response."
        }
    }
}

struct PlaybackChoice {
    let item: MediaItem
    let source: MediaSource
    let url: URL
    let method: String
    let audioIndex: Int?
    let playSessionID: String?
    var subtitleIndex: Int? = nil
}

@MainActor
final class JellyfinAPI {
    private(set) var context: SessionContext?
    var session: Session? { context?.isValid == true ? context?.session : nil }
    var onUnauthorized: ((SessionContext) -> Void)?
    private let makeTransport: () -> SessionTransport
    private var authenticationTransport: SessionTransport
    private var lifecycle = UUID()
    private var cleanup: Task<Void, Never>?
    let metadataRoot: URL?
    let subtitleRoot: URL

    init(session: Session? = nil, configuration: URLSessionConfiguration = .ephemeral,
         metadataRoot: URL? = nil, subtitleRoot: URL = AppEnvironment.current.subtitleRoot,
         transportFactory: (() -> SessionTransport)? = nil) {
        let config = configuration.copy() as! URLSessionConfiguration
        config.timeoutIntervalForRequest = 30
        config.urlCache = nil; config.httpCookieStorage = nil; config.urlCredentialStorage = nil
        let factory = transportFactory ?? { URLSessionTransport(configuration: config) }
        makeTransport = factory; authenticationTransport = factory()
        self.metadataRoot = metadataRoot; self.subtitleRoot = subtitleRoot
        if let session { activate(session) }
    }
    func owns(_ owner: SessionContext?) -> Bool {
        guard let owner else { return false }
        return context === owner && owner.isValid
    }
    func activate(_ session: Session) {
        retire()
        context = SessionContext(session: session, transport: makeTransport(), subtitleRoot: subtitleRoot, rejected: { [weak self] owner in
            Task { @MainActor [weak self] in
                guard let self, self.owns(owner) else { return }
                self.onUnauthorized?(owner)
            }
        })
    }
    /// Called after the player has detached any sidecar files. No new request can
    /// use the retired context, even if its transport ignores cancellation.
    func retire() {
        lifecycle = UUID()
        authenticationTransport.cancel(); authenticationTransport = makeTransport()
        guard let old = context else { return }
        old.invalidate(); context = nil
        MetadataCache(session: old.session, root: metadataRoot).clear()
        try? FileManager.default.removeItem(at: old.subtitleFolder)
        let previous = cleanup
        cleanup = Task {
            await previous?.value
            await ArtworkCache.shared.clear(namespace: old.namespace)
            await TrickplayCache.shared.clear()
        }
    }
    func finishRetirement() async { await cleanup?.value }
    private var base: String { session?.serverUrl.trimmingCharacters(in: CharacterSet(charactersIn: "/")) ?? "" }
    private var userID: String { session?.userId ?? "" }
    var cacheNamespace: String? { context?.namespace }

    private func request(_ path: String, method: String = "GET", body: [String: Any]? = nil, timeout: TimeInterval? = nil, owner expected: SessionContext? = nil) async throws -> Any {
        guard let owner = expected ?? context, owns(owner) else { throw APIError.notSignedIn }
        try Task.checkCancellation()
        var req = try owner.policy.request(path, session: owner.session)
        if let timeout { req.timeoutInterval = timeout }
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body { req.httpBody = try JSONSerialization.data(withJSONObject: body); req.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let data: Data, response: URLResponse
        do { (data, response) = try await owner.data(for: req) }
        catch { try owner.check(); throw NetworkPolicy.safeError(error) }
        try owner.check(); try Task.checkCancellation()
        guard owns(owner) else { throw CancellationError() }
        guard let http = response as? HTTPURLResponse else { throw APIError.malformedResponse }
        if http.statusCode == 401 { onUnauthorized?(owner); throw APIError.sessionExpired }
        guard (200..<300).contains(http.statusCode) else { throw APIError.server(http.statusCode) }
        if data.isEmpty {
            guard method != "GET" else { throw APIError.malformedResponse }
            return [:]
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) else { throw APIError.malformedResponse }
        return json
    }

    private func items(_ path: String, owner: SessionContext? = nil) async throws -> [MediaItem] {
        let json = try await request(path, owner: owner)
        return try ValidatedPayload.items(json, allowArray: true)
    }

    func signIn(server: String, username: String, password: String) async throws -> Session {
        let attempt = lifecycle
        let transport = authenticationTransport
        let policy = try NetworkPolicy(server: server)
        let cleaned = policy.server.absoluteString
        let url = try policy.resolve("/Users/AuthenticateByName")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("MediaBrowser Client=\"PAKFLIX Mac\", Device=\"macOS\", DeviceId=\"pakflix-macos\", Version=\"1.0.0\"", forHTTPHeaderField: "Authorization")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["Username": username, "Pw": password])
        let data: Data, response: URLResponse
        do { (data, response) = try await transport.data(for: req) }
        catch { throw NetworkPolicy.safeError(error) }
        guard let finalURL = response.url else { throw APIError.malformedResponse }
        try policy.validate(finalURL)
        try Task.checkCancellation()
        guard attempt == lifecycle else { throw CancellationError() }
        guard let http = response as? HTTPURLResponse else { throw APIError.malformedResponse }
        guard (200..<300).contains(http.statusCode) else { throw APIError.server(http.statusCode) }
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let token = json["AccessToken"] as? String, !token.isEmpty,
              let user = json["User"] as? [String: Any],
              let id = user["Id"] as? String, !id.isEmpty else { throw APIError.malformedResponse }
        let session = Session(serverUrl: cleaned, serverName: "Jellyfin Server", userId: id,
                              userName: user["Name"] as? String ?? username,
                              accessToken: token, deviceId: "pakflix-macos")
        return session
    }

    func cachedPage(_ key: String) -> PagedItems? {
        guard let session else { return nil }
        return MetadataCache(session: session, root: metadataRoot).load(key)
    }

    func cacheSnapshot(_ items: [MediaItem], key: String, total: Int? = nil, returned: Int? = nil) {
        guard let session else { return }
        MetadataCache(session: session, root: metadataRoot).save(PagedItems(items: uniqueItems(items), total: total ?? items.count, returned: returned ?? items.count), key: key)
    }

    func cachedItem(_ id: String) -> MediaItem? {
        guard let session else { return nil }
        return MetadataCache(session: session, root: metadataRoot).loadItem(id)
    }

    func cacheItem(_ item: MediaItem) {
        guard let session else { return }
        MetadataCache(session: session, root: metadataRoot).saveItem(item)
    }

    private func page(_ path: String, cacheKey: String, owner expected: SessionContext? = nil) async throws -> PagedItems {
        let owner = expected ?? context
        let requestingSession = owner?.session
        let json = try await request(path, owner: owner)
        let page = try ValidatedPayload.page(json)
        guard owns(owner) else { throw CancellationError() }
        if let requestingSession, session?.userId == requestingSession.userId, session?.serverUrl == requestingSession.serverUrl, session?.accessToken == requestingSession.accessToken { MetadataCache(session: requestingSession, root: metadataRoot).save(page, key: cacheKey) }
        return page
    }

    func libraryViews(owner: SessionContext? = nil) async throws -> [LibraryView] {
        let json = try await request("/Users/\(userID)/Views", owner: owner)
        return try ValidatedPayload.rows(json).map { row in
            guard let id = row["Id"] as? String, !id.isEmpty, row["Name"] is String else { throw APIError.malformedResponse }
            return LibraryView(row)
        }
    }

    func supportedLibraryViews(_ views: [LibraryView], previouslyConfirmed: Set<String>,
                               owner: SessionContext) async -> [LibraryView] {
        await withTaskGroup(of: String?.self) { group in
            for library in views where library.isAudiobookLibrary {
                group.addTask { @MainActor in
                    do {
                        let page = try await self.catalog(kind: "AudioBook", start: 0, limit: 1,
                                                          parentID: library.id, owner: owner)
                        return page.items.contains(where: \.isAudiobook) ? library.id : nil
                    } catch {
                        // A temporary probe failure should preserve an already verified library.
                        return previouslyConfirmed.contains(library.id) ? library.id : nil
                    }
                }
            }
            var confirmed = Set<String>()
            for await id in group { if let id { confirmed.insert(id) } }
            return views.filter { $0.isAudiobookLibrary ? confirmed.contains($0.id) : $0.catalogKind != nil || $0.kind.lowercased() == "boxsets" }
        }
    }

    func searchPeople(_ term: String, owner: SessionContext) async throws -> PagedItems {
        var query = URLComponents()
        query.queryItems = [
            URLQueryItem(name: "UserId", value: owner.session.userId),
            URLQueryItem(name: "SearchTerm", value: term)
        ]
        let json = try await request("/Persons?\(query.percentEncodedQuery ?? "")", owner: owner)
        return try ValidatedPayload.page(json)
    }

    func personCredits(_ id: String, kind: String, start: Int, owner: SessionContext) async throws -> PagedItems {
        var query = URLComponents()
        query.queryItems = [
            URLQueryItem(name: "PersonIds", value: id),
            URLQueryItem(name: "IncludeItemTypes", value: kind),
            URLQueryItem(name: "Recursive", value: "true"),
            URLQueryItem(name: "SortBy", value: "SortName"),
            URLQueryItem(name: "StartIndex", value: String(start)),
            URLQueryItem(name: "Limit", value: "42"),
            URLQueryItem(name: "EnableTotalRecordCount", value: "true"),
            URLQueryItem(name: "Fields", value: "People,Overview")
        ]
        return try await page("/Users/\(userID)/Items?\(query.percentEncodedQuery ?? "")",
                              cacheKey: "person|\(id)|\(kind)|\(start)", owner: owner)
    }

    func collectionTitles(_ id: String, owner: SessionContext) async throws -> [MediaItem] {
        var items: [MediaItem] = []
        var start = 0
        while true {
            let page = try await catalog(kind: "Movie,Series", start: start, limit: 100, parentID: id, owner: owner)
            items.append(contentsOf: page.items)
            start += page.returned
            if start >= page.total { return collectionReleaseOrder(items) }
            guard page.returned > 0 else { throw APIError.malformedResponse }
        }
    }

    func catalog(kind: String, start: Int, limit: Int, parentID: String? = nil, genre: String? = nil, tag: String? = nil, search: String? = nil, sort: String = "DateCreated", sortOrder: String? = nil, recursive: Bool = true, owner: SessionContext? = nil) async throws -> PagedItems {
        var parts = URLComponents()
        parts.queryItems = [
            URLQueryItem(name: "IncludeItemTypes", value: kind),
            URLQueryItem(name: "Recursive", value: String(recursive)),
            URLQueryItem(name: "SortBy", value: sort),
            URLQueryItem(name: "SortOrder", value: sortOrder ?? (sort == "SortName" ? "Ascending" : "Descending")),
            URLQueryItem(name: "StartIndex", value: String(start)),
            URLQueryItem(name: "Limit", value: String(limit)),
            URLQueryItem(name: "EnableTotalRecordCount", value: "true"),
            URLQueryItem(name: "Fields", value: "Overview,Genres,Tags,People,Chapters,Studios,Taglines,DateCreated,DateLastMediaAdded" + (kind.contains("AudioBook") ? ",ParentId,ProviderIds" : ""))
        ]
        if let parentID { parts.queryItems?.append(URLQueryItem(name: "ParentId", value: parentID)) }
        if let genre { parts.queryItems?.append(URLQueryItem(name: "Genres", value: genre)) }
        if let tag { parts.queryItems?.append(URLQueryItem(name: "Tags", value: tag)) }
        if let search { parts.queryItems?.append(URLQueryItem(name: "SearchTerm", value: search)) }
        let key = catalogCacheKey(kind: kind, start: start, limit: limit, parentID: parentID, genre: genre, tag: tag, search: search, sort: sort, sortOrder: sortOrder, recursive: recursive)
        return try await page("/Users/\(userID)/Items?\(parts.percentEncodedQuery ?? "")", cacheKey: key, owner: owner)
    }

    func catalogCacheKey(kind: String, start: Int, limit: Int, parentID: String? = nil, genre: String? = nil, tag: String? = nil, search: String? = nil, sort: String = "DateCreated", sortOrder: String? = nil, recursive: Bool = true) -> String {
        (recursive ? "catalog|" : "personal|") + "\(kind)|\(start)|\(limit)|\(parentID ?? "")|\(genre ?? "")|\(tag ?? "")|\(search ?? "")|\(sort)|\(sortOrder ?? (sort == "SortName" ? "Ascending" : "Descending"))"
    }

    func latest(kind: String, parentID: String? = nil, limit: Int = 25) async throws -> [MediaItem] {
        var path = "/Users/\(userID)/Items/Latest?Limit=\(limit)&Fields=Overview,Genres,Tags&IncludeItemTypes=\(kind)&GroupItems=true"
        if let parentID { path += "&ParentId=\(encode(parentID))" }
        let json = try await request(path)
        return try ValidatedPayload.items(json, allowArray: true)
    }

    func nextUp() async throws -> [MediaItem] {
        return try ValidatedPayload.items(await request("/Shows/NextUp?UserId=\(userID)&Limit=25&Fields=Overview,Genres"))
    }

    func nextUpPage(start: Int, limit: Int, owner: SessionContext? = nil) async throws -> PagedItems {
        try await page("/Shows/NextUp?UserId=\(userID)&StartIndex=\(start)&Limit=\(limit)&Fields=Overview,Genres&EnableTotalRecordCount=true",
                       cacheKey: "home-next-up|\(start)|\(limit)", owner: owner)
    }

    func genres(kind: String, parentID: String? = nil, owner: SessionContext? = nil) async throws -> [String] {
        var path = "/Genres?UserId=\(userID)&IncludeItemTypes=\(kind)&Limit=40&SortBy=SortName"
        if let parentID { path += "&ParentId=\(encode(parentID))" }
        let json = try await request(path, owner: owner)
        return try ValidatedPayload.rows(json).map { row in
            guard let name = row["Name"] as? String else { throw APIError.malformedResponse }; return name
        }
    }

    func searchFacets(owner: SessionContext) async throws -> [SearchFacet] {
        let json = try ValidatedPayload.object(await request(
            "/Items/Filters?UserId=\(encode(owner.session.userId))&IncludeItemTypes=\(SearchFacet.itemTypes)",
            owner: owner
        ))
        let genres = (json["Genres"] as? [String] ?? []).map { SearchFacet(kind: .genre, name: $0) }
        let tags = (json["Tags"] as? [String] ?? []).map { SearchFacet(kind: .tag, name: $0) }
        return (genres + tags).filter { !$0.name.isEmpty && !$0.name.contains("|") }
    }

    func localTrailers(for id: String, owner: SessionContext) async throws -> [MediaItem] {
        let rows = try ValidatedPayload.rows(await request(
            "/Items/\(encode(id))/LocalTrailers?UserId=\(encode(owner.session.userId))", owner: owner
        ), allowArray: true)
        return uniqueItems(try rows.map { row in
            var item = row
            if item["Type"] as? String == "Trailer" { item["Type"] = "Video" }
            item["ExtraType"] = "Trailer"
            return try ValidatedPayload.media(item)
        }).filter { $0.id != id && $0.isPlayable }
    }

    func watchRecommendations(owner: SessionContext) async throws -> WatchRecommendations? {
        let user = encode(owner.session.userId)
        let recent = try await items("/Users/\(user)/Items?Recursive=true&IncludeItemTypes=Movie&IsPlayed=true&EnableUserData=true&SortBy=DatePlayed&SortOrder=Descending&Limit=12&Fields=Genres,Tags,People", owner: owner)
        let cutoff = Date().addingTimeInterval(-30 * 86_400)
        guard let seed = recent.first(where: {
            $0.isPlayed && $0.extraType == nil && ($0.lastPlayedDate ?? .distantPast) >= cutoff
        }) else { return nil }
        let candidates = try await items("/Items/\(encode(seed.id))/Similar?UserId=\(user)&Limit=40&Fields=Genres,Tags,People", owner: owner)
        let ranked = WatchRecommendations.ranked(candidates, for: seed)
        return ranked.count >= 3 ? WatchRecommendations(seed: seed, items: ranked) : nil
    }

    func specialFeatures(_ id: String, owner: SessionContext? = nil) async throws -> [MediaItem] {
        let json = try await request("/Items/\(id)/SpecialFeatures?UserId=\(userID)", owner: owner)
        return try ValidatedPayload.items(json, allowArray: true)
    }

    func similar(_ id: String, owner: SessionContext? = nil) async throws -> [MediaItem] {
        return try ValidatedPayload.items(await request("/Items/\(id)/Similar?UserId=\(userID)&Limit=20", owner: owner))
    }

    func mediaSegments(_ id: String, owner: SessionContext? = nil) async throws -> [MediaSegment] {
        let json = try await request("/MediaSegments/\(id)", owner: owner)
        let raw = try ValidatedPayload.rows(json, allowArray: true)
        let segments = raw.compactMap(MediaSegment.init)
        guard segments.count == raw.count else { throw APIError.malformedResponse }
        return segments
    }

    func firstMediaByte(_ url: URL, timeout: TimeInterval, owner: SessionContext? = nil) async throws {
        guard let owner = owner ?? context, owns(owner) else { throw APIError.notSignedIn }
        try owner.policy.validate(url)
        var request = try owner.policy.request(url.absoluteString, session: owner.session, tokenHeader: true); request.timeoutInterval = timeout
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        if let native = owner.transport as? URLSessionTransport {
            let (bytes, response) = try await native.bytes(for: request, active: { [weak owner] in owner?.isValid == true })
            defer { bytes.task.cancel() }
            try owner.check(); try Task.checkCancellation()
            if (response as? HTTPURLResponse)?.statusCode == 401 { onUnauthorized?(owner); throw APIError.sessionExpired }
            guard let http = response as? HTTPURLResponse else { throw APIError.malformedResponse }
            guard (200..<300).contains(http.statusCode) else { throw APIError.server(http.statusCode) }
            do { for try await _ in bytes { try owner.check(); try Task.checkCancellation(); return } }
            catch { try owner.check(); throw NetworkPolicy.safeError(error) }
            throw APIError.malformedResponse
        } else {
            let (data, response) = try await owner.data(for: request)
            try owner.check(); try Task.checkCancellation()
            if (response as? HTTPURLResponse)?.statusCode == 401 { onUnauthorized?(owner); throw APIError.sessionExpired }
            guard let http = response as? HTTPURLResponse else { throw APIError.malformedResponse }
            guard (200..<300).contains(http.statusCode) else { throw APIError.server(http.statusCode) }
            guard !data.isEmpty else { throw APIError.malformedResponse }
        }
    }

    func setFavorite(_ favorite: Bool, itemID: String, owner: SessionContext? = nil) async throws {
        let path = "/UserFavoriteItems/\(itemID)?UserId=\(userID)"
        _ = try await request(path, method: favorite ? "POST" : "DELETE", owner: owner)
    }

    func setPlayed(_ played: Bool, itemID: String, owner: SessionContext? = nil) async throws {
        let path = "/UserPlayedItems/\(itemID)?UserId=\(userID)"
        _ = try await request(path, method: played ? "POST" : "DELETE", owner: owner)
    }

    func artworkRequest(item: MediaItem?, type: String, width: Int, userID imageUserID: String? = nil, personID: String? = nil) -> URLRequest? {
        guard let session else { return nil }
        let path: String
        if let imageUserID { path = "/Users/\(imageUserID)/Images/Primary" }
        else if let personID { path = "/Items/\(personID)/Images/Primary" }
        else if let item {
            let inherited: String?
            switch type { case "Backdrop": inherited = item.backdropTag == nil ? item.inheritedArtwork["ParentBackdropItemId"] : nil
            case "Logo": inherited = item.logoTag == nil ? item.inheritedArtwork["ParentLogoItemId"] : nil
            case "Thumb": inherited = item.thumbTag == nil ? item.inheritedArtwork["ParentThumbItemId"] : nil
            default: inherited = nil }
            path = "/Items/\(inherited ?? item.id)/Images/\(type)"
        }
        else { return nil }
        let tag: String?
        switch type { case "Logo": tag = item?.logoTag ?? item?.inheritedArtwork["ParentLogoImageTag"]; case "Backdrop": tag = item?.backdropTag; case "Thumb": tag = item?.thumbTag ?? item?.inheritedArtwork["ParentThumbImageTag"]; default: tag = item?.imageTag }
        let tagQuery = tag.map { "&tag=\(encode($0))" } ?? ""
        guard let owner = context, owns(owner) else { return nil }
        return try? owner.policy.request(path + "?maxWidth=\(width)&quality=85\(tagQuery)", session: session)
    }

    func imageRequest(path: String) -> URLRequest? {
        guard let owner = context, owns(owner) else { return nil }
        return try? owner.policy.request(path, session: owner.session, tokenHeader: true)
    }

    func homeLatest() async throws -> [MediaItem] {
        try await items("/Users/\(userID)/Items/Latest?Limit=24&Fields=Overview,MediaSources,MediaStreams,Genres,Tags")
    }
    func resume() async throws -> [MediaItem] {
        try await items("/Users/\(userID)/Items/Resume?IncludeItemTypes=Movie,Episode&Limit=20&Fields=Overview,MediaSources,MediaStreams,Genres")
    }
    func audiobookCollections(owner: SessionContext) async throws -> [String: [String]] {
        var memberships: [String: [String]] = [:]
        var start = 0
        while true {
            let collections = try await catalog(kind: "BoxSet", start: start, limit: 50, owner: owner)
            for collection in collections.items {
                var childStart = 0
                while true {
                    let books = try await catalog(kind: "AudioBook", start: childStart, limit: 100,
                                                  parentID: collection.id, owner: owner)
                    for book in books.items { memberships[book.id, default: []].append(collection.name) }
                    childStart += books.returned
                    if books.returned == 0 || childStart >= books.total { break }
                }
            }
            start += collections.returned
            if collections.returned == 0 || start >= collections.total { return memberships }
        }
    }

    func audiobookResume(owner: SessionContext) async throws -> [MediaItem] {
        try await items("/Users/\(userID)/Items/Resume?IncludeItemTypes=AudioBook&Limit=12&Fields=Overview,People", owner: owner)
    }
    func resumePage(start: Int, limit: Int, owner: SessionContext? = nil) async throws -> PagedItems {
        try await page("/Users/\(userID)/Items/Resume?IncludeItemTypes=Movie,Episode&StartIndex=\(start)&Limit=\(limit)&Fields=Overview,Genres&EnableTotalRecordCount=true",
                       cacheKey: "home-resume|\(start)|\(limit)", owner: owner)
    }
    func browse(kind: String, genre: String? = nil) async throws -> [MediaItem] {
        var path = "/Users/\(userID)/Items?IncludeItemTypes=\(kind)&Recursive=true&SortBy=DateCreated&SortOrder=Descending&Limit=100&Fields=Overview,Genres,Tags"
        if let genre { path += "&Genres=\(encode(genre))" }
        return try await items(path)
    }
    func originals() async throws -> [MediaItem] {
        try await items("/Users/\(userID)/Items?Tags=pakistan&Recursive=true&IncludeItemTypes=Movie,Series&Limit=100&SortBy=DateCreated&SortOrder=Descending&Fields=Overview,Genres,Tags")
    }
    func search(_ term: String) async throws -> [MediaItem] {
        try await items("/Users/\(userID)/Items?SearchTerm=\(encode(term))&Recursive=true&IncludeItemTypes=Movie,Series,Episode&Limit=80&Fields=Overview,Genres")
    }
    func details(_ id: String, owner: SessionContext? = nil) async throws -> MediaItem {
        guard let json = try await request("/Users/\(userID)/Items/\(id)", owner: owner) as? [String: Any] else { throw APIError.malformedResponse }
        return try ValidatedPayload.media(json)
    }
    func ancestorIDs(for itemID: String, owner: SessionContext) async throws -> [String] {
        guard UUID(uuidString: itemID) != nil || itemID.range(of: #"^[0-9a-fA-F]{32}$"#, options: .regularExpression) != nil
        else { throw APIError.malformedResponse }
        let rows = try await request("/Items/\(itemID)/Ancestors?UserId=\(encode(owner.session.userId))", owner: owner)
        return try ValidatedPayload.rows(rows, allowArray: true).compactMap { $0["Id"] as? String }
    }

    func seasons(_ seriesID: String, owner: SessionContext? = nil) async throws -> [MediaItem] {
        try await items("/Shows/\(seriesID)/Seasons?UserId=\(userID)&Fields=Overview", owner: owner)
    }
    func episodes(_ seriesID: String, seasonID: String? = nil, owner: SessionContext? = nil) async throws -> [MediaItem] {
        let season = seasonID.map { "&SeasonId=\($0)" } ?? ""
        return try await items("/Shows/\(seriesID)/Episodes?UserId=\(userID)\(season)&Fields=Overview,MediaSources,MediaStreams", owner: owner)
    }

    func subtitleURL(_ stream: MediaStream) -> URL? {
        guard let owner = context, owns(owner), let path = stream.deliveryURL else { return nil }
        return try? owner.policy.authenticatedURL(path, token: owner.session.accessToken)
    }

    func downloadSubtitle(_ stream: MediaStream, cacheKey: String, owner: SessionContext? = nil) async throws -> URL {
        guard let owner = owner ?? context, owns(owner) else { throw APIError.notSignedIn }
        guard let path = stream.deliveryURL else { throw APIError.invalidURL }
        let policy = try owner.policy
        let url = try policy.authenticatedURL(path, token: owner.session.accessToken)
        let folder = owner.subtitleFolder
        let digest = SHA256.hash(data: Data((owner.namespace + "|" + cacheKey).utf8)).map { String(format: "%02x", $0) }.joined()
        let codec = stream.codec.lowercased()
        let ext = codec == "webvtt" ? "vtt" : (codec == "subrip" ? "srt" : (["ass", "ssa", "vtt", "srt"].contains(codec) ? codec : "srt"))
        let file = folder.appendingPathComponent(digest).appendingPathExtension(ext)
        try owner.check()
        if let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0 { return file }
        var lastError: Error = APIError.malformedResponse
        let deadline = Date().addingTimeInterval(60)
        for attempt in 0..<2 {
            try Task.checkCancellation(); try owner.check()
            do {
                var request = try policy.request(url.absoluteString, session: owner.session, tokenHeader: true)
                request.timeoutInterval = min(30, max(1, deadline.timeIntervalSinceNow))
                let (data, response) = try await owner.data(for: request)
                try owner.check()
                try Task.checkCancellation()
                guard let http = response as? HTTPURLResponse else { throw APIError.malformedResponse }
                if http.statusCode == 401 { onUnauthorized?(owner); throw APIError.sessionExpired }
                guard (200..<300).contains(http.statusCode) else { throw APIError.server(http.statusCode) }
                guard !data.isEmpty else { throw APIError.malformedResponse }
                try owner.commit {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                    try data.write(to: file, options: .atomic)
                    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
                }
                // Bound temporary subtitle storage independently of the artwork cache.
                let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
                if files.count > 100 {
                    let ordered = files.sorted { ((try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) < ((try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
                    for old in ordered.prefix(files.count - 100) where old != file { try? FileManager.default.removeItem(at: old) }
                }
                return file
            } catch {
                try owner.check()
                lastError = error
                let transient = (error as? URLError).map { [.timedOut, .networkConnectionLost, .cannotConnectToHost, .notConnectedToInternet].contains($0.code) } ?? false
                let serverTransient: Bool
                if case APIError.server(let code) = error { serverTransient = code == 408 || code == 429 || code >= 500 } else { serverTransient = false }
                guard attempt == 0, transient || serverTransient, deadline.timeIntervalSinceNow > 2 else { throw error }
                try await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        throw lastError
    }

    func playback(for item: MediaItem, maxBitrate: Int? = nil, audioIndex: Int? = nil, subtitleIndex: Int? = nil, timeout: TimeInterval = 60, owner: SessionContext? = nil) async throws -> PlaybackChoice {
        guard let owner = owner ?? context, owns(owner) else { throw APIError.notSignedIn }
        let sourceID = item.sources.first?.id
        let audio = item.isAudiobook
        let profile: [String: Any] = [
            "Name": "PAKFLIX Mac mpv",
            "MaxStreamingBitrate": maxBitrate ?? 120_000_000,
            "DirectPlayProfiles": audio
                ? [["Type": "Audio", "Container": "mp4,m4a,m4b,mov,mp3"]]
                : [["Type": "Video", "Container": "mkv,mp4,m4v,mov,avi,webm,ts,mpegts,flv,mpg,mpeg,wmv"]],
            "TranscodingProfiles": audio
                ? [["Type": "Audio", "Container": "ts", "Protocol": "hls", "AudioCodec": "aac", "Context": "Streaming"]]
                : [["Type": "Video", "Container": "ts", "Protocol": "hls", "VideoCodec": "h264", "AudioCodec": "aac", "MaxAudioChannels": "6"]],
            "SubtitleProfiles": audio ? [] : [["Format": "srt", "Method": "External"], ["Format": "vtt", "Method": "External"], ["Format": "ass", "Method": "Embed"], ["Format": "pgssub", "Method": "Embed", "Container": "mkv"], ["Format": "dvdsub", "Method": "Embed", "Container": "mkv"]]
        ]
        var body: [String: Any] = ["UserId": userID, "DeviceProfile": profile,
                                   "EnableDirectPlay": true, "EnableDirectStream": true,
                                   "EnableTranscoding": true, "MaxAudioChannels": 6]
        if let sourceID { body["MediaSourceId"] = sourceID }
        if let audioIndex { body["AudioStreamIndex"] = audioIndex }
        if let subtitleIndex { body["SubtitleStreamIndex"] = subtitleIndex }
        if let maxBitrate { body["MaxStreamingBitrate"] = maxBitrate }
        guard let json = try await request("/Items/\(item.id)/PlaybackInfo?UserId=\(userID)", method: "POST", body: body, timeout: timeout, owner: owner) as? [String: Any] else {
            throw APIError.malformedResponse
        }
        guard owns(owner), !Task.isCancelled else { throw CancellationError() }
        guard let rawSources = json["MediaSources"] as? [[String: Any]], rawSources.allSatisfy({ ($0["Id"] as? String)?.isEmpty == false }) else { throw APIError.malformedResponse }
        let sources = rawSources.map(MediaSource.init)
        guard let source = sources.first(where: { $0.id == sourceID }) ?? sources.first else { throw APIError.noPlayableSource }
        let path: String
        let method: String
        if maxBitrate != nil {
            guard let transcode = source.transcodingURL else { throw APIError.noPlayableSource }
            path = transcode; method = "Transcode"
        } else if source.supportsDirectPlay {
            let endpoint = audio ? "Audio" : "Videos"
            path = "/\(endpoint)/\(item.id)/stream?static=true&MediaSourceId=\(encode(source.id))"; method = "Direct Play"
        } else if let direct = source.directStreamURL {
            path = direct; method = "Direct Stream"
        } else if let transcode = source.transcodingURL {
            path = transcode; method = "Transcode"
        } else { throw APIError.noPlayableSource }
#if PAKFLIX_SECURE_MEDIA_GATEWAY
        let url = try owner.policy.credentialFreeMediaURL(owner.policy.resolve(path))
#else
        let url = try owner.policy.authenticatedURL(path, token: owner.session.accessToken)
#endif
        return PlaybackChoice(item: item, source: source, url: url, method: method,
                              audioIndex: audioIndex, playSessionID: json["PlaySessionId"] as? String, subtitleIndex: subtitleIndex)
    }

    @discardableResult
    func report(_ event: String, choice: PlaybackChoice, ticks: Int64, paused: Bool = false, owner: SessionContext?) async -> String? {
        guard let owner, owns(owner) else { return nil }
        let path = event == "start" ? "/Sessions/Playing" : event == "stop" ? "/Sessions/Playing/Stopped" : "/Sessions/Playing/Progress"
        var body: [String: Any] = ["ItemId": choice.item.id, "MediaSourceId": choice.source.id,
                                   "PositionTicks": ticks, "CanSeek": true, "IsPaused": paused,
                                   "PlayMethod": choice.method == "Direct Play" ? "DirectPlay" : choice.method == "Direct Stream" ? "DirectStream" : "Transcode"]
        if let id = choice.playSessionID { body["PlaySessionId"] = id }
        do { _ = try await request(path, method: "POST", body: body, owner: owner); return nil }
        catch { return error.localizedDescription }
    }

    private func encode(_ string: String) -> String {
        string.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=?+"))) ?? string
    }
}
