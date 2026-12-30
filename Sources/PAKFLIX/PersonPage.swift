import SwiftUI

struct PersonPortrait: View {
    @ObservedObject var model: AppModel
    let person: MediaPerson
    let section: String
    @FocusState private var focused: Bool
    private var key: String { model.bookmarkKey + "|" + section + "|" + person.id + "|" + person.role }

    var body: some View {
        Group {
            if person.id.isEmpty { portrait }
            else {
                Button {
                    model.personCreditFocus = key
                    model.show(.person(person))
                } label: {
                    portrait.overlay {
                        if focused {
                            RoundedRectangle(cornerRadius: Brand.cardRadius).strokeBorder(Brand.green, lineWidth: 2)
                        }
                    }
                }.buttonStyle(QuietButtonStyle()).focusable().focused($focused)
                    .onAppear { if model.personCreditFocus == key { focused = true } }
            }
        }
    }

    private var portrait: some View {
        VStack(alignment: .leading, spacing: 6) {
            ArtworkView(api: model.api, item: nil, width: 256, personID: person.id.isEmpty ? nil : person.id,
                        fallbackText: person.name)
                .frame(width: 116, height: 145).clipped().cornerRadius(Brand.cardRadius)
            Text(person.name).font(.system(size: 13, weight: .semibold)).lineLimit(2)
            Text(person.role.isEmpty ? person.type : person.role).font(.system(size: 12)).foregroundColor(Brand.muted).lineLimit(2)
        }.frame(width: 116).accessibilityElement(children: .combine)
    }
}

struct AudiobookCreditLine: View {
    @ObservedObject var model: AppModel
    let label: String
    let people: [MediaPerson]
    let fallback: String
    @FocusState private var focused: MediaPerson?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if people.isEmpty { Text(label + " " + fallback) }
            else {
                Text(label).foregroundStyle(.secondary)
                ForEach(people, id: \.self) { person in
                    if person.id.isEmpty { Text(person.name) }
                    else {
                        Button(person.name) {
                            model.personCreditFocus = key(person)
                            model.show(.person(person))
                        }.buttonStyle(.link).focused($focused, equals: person)
                    }
                }
            }
        }.task { focused = people.first { key($0) == model.personCreditFocus } }
    }

    private func key(_ person: MediaPerson) -> String { model.bookmarkKey + "|" + label + "|" + person.id }
}

struct PersonPage: View {
    enum CreditCategory: String, CaseIterable {
        case movies = "Movies", shows = "TV Shows", episodes = "Episodes", audiobooks = "Audiobooks"

        var itemType: String {
            switch self {
            case .movies: "Movie"
            case .shows: "Series"
            case .episodes: "Episode"
            case .audiobooks: "AudioBook"
            }
        }
    }

    @ObservedObject var model: AppModel
    let person: MediaPerson
    @State private var biography: MediaItem?
    @State private var showBiography = false
    @State private var sections: [CreditCategory: CatalogBucket] = [:]
    @State private var creditRequests: [CreditCategory: UUID] = [:]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                HStack(alignment: .top, spacing: 24) {
                    ArtworkView(api: model.api, item: nil, width: 512, personID: person.id, fallbackText: person.name)
                        .frame(width: 150, height: 200).clipped().cornerRadius(Brand.cardRadius)
                    VStack(alignment: .leading, spacing: 12) {
                        Text(biography?.name ?? person.name).font(Brand.page).accessibilityAddTraits(.isHeader)
                        if let overview = biography?.overview, !overview.isEmpty {
                            Text(overview).lineLimit(showBiography ? nil : 4).foregroundStyle(.secondary)
                            if overview.count > 220 {
                                Button(showBiography ? "Show Less" : "Show More") { showBiography.toggle() }
                                    .buttonStyle(QuietButtonStyle())
                            }
                        }
                        if let links = biography?.externalLinks, !links.isEmpty {
                            HStack { ForEach(links, id: \.url) { Link($0.name, destination: $0.url) } }
                        }
                    }
                }
                creditSection(.movies)
                if display(.shows) || display(.episodes) {
                    Text("TV Shows").font(Brand.section)
                    creditSection(.shows, heading: false)
                    creditSection(.episodes)
                }
                creditSection(.audiobooks)
                if sections.count == CreditCategory.allCases.count && sections.values.allSatisfy({ $0.phase == .empty }) {
                    Text("No credited titles in your libraries.").foregroundStyle(.secondary)
                }
            }.padding(28).frame(maxWidth: .infinity, alignment: .leading)
                .background(ScrollBookmark(model: model, key: model.bookmarkKey))
        }.task(id: model.personRefreshGeneration) {
            guard let owner = model.api.context else { return }
            async let bio = try? model.api.details(person.id, owner: owner)
            await withTaskGroup(of: Void.self) { tasks in
                for category in CreditCategory.allCases {
                    tasks.addTask { await load(category, reset: true) }
                }
            }
            if let result = await bio, model.api.owns(owner), !Task.isCancelled { biography = result }
        }
    }

    private func display(_ category: CreditCategory) -> Bool { sections[category]?.phase != .empty }

    @ViewBuilder private func creditSection(_ category: CreditCategory, heading: Bool = true) -> some View {
        let bucket = sections[category] ?? CatalogBucket()
        if display(category) {
            VStack(alignment: .leading, spacing: 12) {
                if heading { Text(category.rawValue).font(Brand.section) }
                if bucket.phase == .loading || bucket.loadingMore { ProgressView() }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 158), spacing: 18)], alignment: .leading, spacing: 20) {
                    ForEach(bucket.items) { item in
                        VStack(alignment: .leading, spacing: 6) {
                            MediaCard(model: model, item: item, style: .poster, width: 158, context: "person|" + category.rawValue)
                            let roles = item.people.filter { $0.id == person.id }.map { $0.role.isEmpty ? $0.type : $0.role }
                            if !roles.isEmpty { Text(roles.joined(separator: " · ")).font(.caption).lineLimit(2).foregroundStyle(.secondary) }
                        }
                    }
                }
                if case .failed(let message) = bucket.phase {
                    Text(message).foregroundStyle(.secondary)
                    Button("Retry") { Task { await load(category, reset: true) } }
                } else if bucket.hasMore && !bucket.loadingMore {
                    if let error = bucket.moreError { Text(error).foregroundStyle(.secondary) }
                    Button(bucket.moreError == nil ? "Load More" : "Retry") { Task { await load(category, reset: false) } }
                }
            }
        }
    }

    @MainActor private func load(_ category: CreditCategory, reset: Bool) async {
        guard let owner = model.api.context else { return }
        var bucket = sections[category] ?? CatalogBucket()
        guard reset || !bucket.loadingMore else { return }
        let request = UUID()
        creditRequests[category] = request
        let start = reset ? 0 : bucket.nextIndex
        if reset { bucket.phase = .loading }
        bucket.loadingMore = true
        sections[category] = bucket
        do {
            let page = try await model.api.personCredits(person.id, kind: category.itemType, start: start, owner: owner)
            guard model.api.owns(owner), creditRequests[category] == request, !Task.isCancelled else { return }
            guard page.returned > 0 || start >= page.total else { throw APIError.malformedResponse }
            let items = page.items.filter { $0.kind == category.itemType }
            bucket.append(PagedItems(items: items, total: page.total, returned: page.returned), reset: reset)
            if items.isEmpty && bucket.hasMore && bucket.items.isEmpty { bucket.phase = .loaded }
        } catch {
            guard model.api.owns(owner), creditRequests[category] == request, !Task.isCancelled else { return }
            if reset { bucket.phase = .failed(error.localizedDescription) }
            else { bucket.moreError = error.localizedDescription }
            bucket.loadingMore = false
        }
        sections[category] = bucket
    }
}
