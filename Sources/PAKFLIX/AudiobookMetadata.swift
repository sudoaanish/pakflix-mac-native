import Foundation

enum AudiobookGrouping: String, CaseIterable, Identifiable {
    case title = "Title", author = "Author", series = "Series", collection = "Collection", folder = "Folder"
    var id: Self { self }

    struct Section: Identifiable {
        let name: String
        let items: [MediaItem]
        var id: String { name }
    }

    static func requestKey(_ grouping: Self, ids: [String]) -> String {
        switch grouping {
        case .folder: return grouping.rawValue + ids.joined(separator: "|")
        case .collection: return grouping.rawValue
        default: return ""
        }
    }

    static func sections(_ items: [MediaItem], by grouping: Self, folders: [String: String],
                         collections: [String: [String]]) -> [Section] {
        guard grouping != .title else { return [Section(name: "Titles", items: items)] }
        var groups: [String: [MediaItem]] = [:]
        for item in items {
            let labels: [String]
            switch grouping {
            case .title: labels = []
            case .author:
                let authors = item.people.filter { ["author", "writer"].contains($0.type.lowercased()) }.map(\.name)
                labels = authors.isEmpty ? item.artists : authors
            case .series: labels = item.seriesName.map { [$0] } ?? []
            case .collection: labels = collections[item.id] ?? []
            case .folder: labels = item.audiobookParentID.flatMap { folders[$0] }.map { [$0] } ?? []
            }
            let names = Set(labels.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
            if names.isEmpty { groups["Ungrouped", default: []].append(item) }
            for name in names { groups[name, default: []].append(item) }
        }
        return groups.keys.sorted { left, right in
            if left == "Ungrouped" { return false }
            if right == "Ungrouped" { return true }
            return left.localizedStandardCompare(right) == .orderedAscending
        }.map { Section(name: $0, items: groups[$0] ?? []) }
    }
}

struct AudiobookMetadata: Codable {
    struct Credit: Codable { let name: String }
    struct Series: Codable { let name: String; let position: String? }
    struct ChapterResponse: Decodable { let chapters: [Chapter] }
    struct Chapter: Codable { let title: String; let startOffsetMs: Int64 }

    struct SearchHit: Decodable, Identifiable {
        let asin: String
        let title: String
        let narrators: [Credit]?
        let runtime_length_min: Int?
        let product_images: [String: URL]?
        var id: String { asin }
    }

    private struct SearchResponse: Decodable { let products: [SearchHit] }

    let title: String
    let image: URL?
    let runtimeLengthMin: Int?
    let summary: String?
    let description: String?
    let authors: [Credit]?
    let narrators: [Credit]?
    let publisherName: String?
    let language: String?
    let seriesPrimary: Series?
    var chapters: [Chapter] = []

    private enum CodingKeys: String, CodingKey {
        case title, image, runtimeLengthMin, summary, description, authors, narrators, publisherName, language, seriesPrimary, chapters
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        title = try values.decode(String.self, forKey: .title)
        image = try? values.decode(URL.self, forKey: .image)
        runtimeLengthMin = try? values.decode(Int.self, forKey: .runtimeLengthMin)
        summary = try values.decodeIfPresent(String.self, forKey: .summary)
        description = try values.decodeIfPresent(String.self, forKey: .description)
        authors = try values.decodeIfPresent([Credit].self, forKey: .authors)
        narrators = try values.decodeIfPresent([Credit].self, forKey: .narrators)
        publisherName = try values.decodeIfPresent(String.self, forKey: .publisherName)
        language = try values.decodeIfPresent(String.self, forKey: .language)
        seriesPrimary = try values.decodeIfPresent(Series.self, forKey: .seriesPrimary)
        chapters = try values.decodeIfPresent([Chapter].self, forKey: .chapters) ?? []
    }

    static func search(title: String, author: String, region: String) async throws -> [SearchHit] {
        let markets = ["us": "com", "uk": "co.uk", "ca": "ca", "au": "com.au", "de": "de",
                       "fr": "fr", "it": "it", "es": "es", "in": "in", "jp": "co.jp"]
        guard let market = markets[region], !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return []
        }
        var endpoint = URLComponents()
        endpoint.scheme = "https"
        endpoint.host = "api.audible." + market
        endpoint.path = "/1.0/catalog/products"
        endpoint.queryItems = [
            URLQueryItem(name: "title", value: String(title.prefix(250))),
            URLQueryItem(name: "num_results", value: "12"),
            URLQueryItem(name: "response_groups", value: "product_desc,contributors,media")
        ]
        if !author.isEmpty { endpoint.queryItems?.append(URLQueryItem(name: "author", value: String(author.prefix(120)))) }
        guard let url = endpoint.url else { throw MetadataError.unavailable }
        var request = URLRequest(url: url, timeoutInterval: 12)
        request.httpShouldHandleCookies = false
        let (data, response) = try await URLSessionTransport(configuration: .ephemeral).data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url?.host == url.host, data.count <= 1_000_000 else { throw MetadataError.unavailable }
        let results = try JSONDecoder().decode(SearchResponse.self, from: data).products
        var seen = Set<String>()
        return results.filter { $0.runtime_length_min ?? 0 > 0 && seen.insert($0.asin).inserted }
    }

    static func approvedCover(_ url: URL?) -> URL? {
        guard let url, url.scheme == "https", url.host == "m.media-amazon.com",
              url.port == nil, url.user == nil, url.password == nil, url.path.hasPrefix("/images/I/"),
              url.query == nil, url.fragment == nil else { return nil }
        return url
    }

    static func lookup(asin: String, region: String) async throws -> Self {
        let identifier = asin.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard identifier.range(of: "^[A-Z0-9]{10}$", options: .regularExpression) != nil,
              ["us", "uk", "ca", "au", "de", "fr", "it", "es", "in", "jp"].contains(region) else {
            throw MetadataError.invalidEdition
        }
        let transport = URLSessionTransport(configuration: .ephemeral)

        func fetch<Value: Decodable>(_ suffix: String) async throws -> Value {
            var endpoint = URLComponents()
            endpoint.scheme = "https"
            endpoint.host = "api.audnex.us"
            endpoint.path = "/books/" + identifier + suffix
            endpoint.queryItems = [URLQueryItem(name: "region", value: region)]
            guard let url = endpoint.url else { throw MetadataError.invalidEdition }
            let (data, response) = try await transport.data(for: URLRequest(url: url, timeoutInterval: 12))
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  http.url?.host == url.host, http.url?.scheme == "https", data.count <= 1_000_000 else {
                throw MetadataError.unavailable
            }
            return try JSONDecoder().decode(Value.self, from: data)
        }
        var edition: Self = try await fetch("")
        let chapterResponse: ChapterResponse? = try? await fetch("/chapters")
        edition.chapters = chapterResponse?.chapters ?? []
        return edition
    }

    enum MetadataError: LocalizedError {
        case invalidEdition, unavailable
        var errorDescription: String? {
            switch self {
            case .invalidEdition: return "Enter the ten-character Audible ASIN for this recording."
            case .unavailable: return "Audnexus could not return this edition. Check its ASIN and region."
            }
        }
    }
}
