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
            if !person.role.isEmpty || !person.type.isEmpty {
                Text(person.role.isEmpty ? person.type : person.role)
                    .font(.system(size: 12)).foregroundColor(Brand.muted).lineLimit(2)
            }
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
    private var selectedCategory: CreditCategory? {
        model.personCreditCategories[person.id].flatMap(CreditCategory.init(rawValue:))
    }
    @Environment(\.browserWidth) private var browserWidth
    @State private var sections: [CreditCategory: CatalogBucket] = [:]
    @State private var creditRequests: [CreditCategory: UUID] = [:]

    private var availableCategories: [CreditCategory] {
        CreditCategory.allCases.filter { category in
            guard let bucket = sections[category] else { return false }
            if case .failed = bucket.phase { return true }
            return !bucket.items.isEmpty || bucket.hasMore
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                profile
                credits
            }.padding(Brand.margin(browserWidth)).frame(maxWidth: 1320)
                .frame(maxWidth: .infinity)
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

    private var profile: some View {
        let portraitWidth: CGFloat = browserWidth < 950 ? 154 : 220
        return HStack(alignment: .center, spacing: browserWidth < 950 ? 22 : 34) {
            ArtworkView(api: model.api, item: nil, width: 512, personID: person.id, fallbackText: person.name)
                .frame(width: portraitWidth, height: portraitWidth * 1.25)
                .clipped().clipShape(RoundedRectangle(cornerRadius: 16))
                .shadow(color: .black.opacity(0.35), radius: 14, y: 8)
            VStack(alignment: .leading, spacing: 10) {
                Text(biography?.name ?? person.name)
                    .font(.system(size: browserWidth < 950 ? 39 : 58, weight: .bold))
                    .tracking(-1.6).accessibilityAddTraits(.isHeader)
                if !person.type.isEmpty {
                    Text(person.type == "GuestStar" ? "Guest Star" : person.type)
                        .font(.subheadline.weight(.semibold)).foregroundStyle(Brand.green)
                }
                if let overview = biography?.overview, !overview.isEmpty {
                    PersonBiography(text: overview, expanded: $showBiography)
                }
                if let links = biography?.externalLinks, !links.isEmpty {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) { providerLinks(links) }
                        VStack(alignment: .leading, spacing: 6) { providerLinks(links) }
                    }.padding(.top, 4)
                }
            }.frame(maxWidth: 620, alignment: .leading)
            Spacer(minLength: 0)
        }
        .padding(browserWidth < 950 ? 22 : 32)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: 24)
                .fill(Brand.surface.gradient)
                .overlay {
                    RoundedRectangle(cornerRadius: 24).fill(
                        RadialGradient(colors: [Brand.green.opacity(0.23), .clear],
                                       center: .topLeading, startRadius: 12, endRadius: 530)
                    )
                }
                .overlay { RoundedRectangle(cornerRadius: 24).strokeBorder(.white.opacity(0.10)) }
        }
    }

    @ViewBuilder private func providerLinks(_ links: [ProviderLink]) -> some View {
        ForEach(links, id: \.url) { link in
            let host = link.url.host?.lowercased() ?? ""
            let brand: (String, Color, Color)? = {
                if host == "imdb.com" || host.hasSuffix(".imdb.com") { return ("IMDb", Color(red: 0.96, green: 0.77, blue: 0.09), .black) }
                if host == "themoviedb.org" || host.hasSuffix(".themoviedb.org") { return ("TMDB", Color(red: 0.08, green: 0.35, blue: 0.33), .mint) }
                if host == "thetvdb.com" || host.hasSuffix(".thetvdb.com") { return ("TheTVDB", Color(red: 0.19, green: 0.36, blue: 0.29), .white) }
                return nil
            }()
            Link(destination: link.url) {
                HStack(spacing: 8) {
                    if let (name, background, foreground) = brand {
                        Text(name).font(.system(size: 12, weight: .black)).foregroundStyle(foreground)
                            .padding(.horizontal, 5).padding(.vertical, 3)
                            .background(background, in: RoundedRectangle(cornerRadius: 4))
                    } else {
                        Label(link.name, systemImage: "link").font(.subheadline.weight(.semibold))
                    }
                    Image(systemName: "arrow.up.right").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                }.padding(.horizontal, 10).padding(.vertical, 7).modifier(FloatingSurface())
            }.buttonStyle(QuietButtonStyle())
                .accessibilityLabel("Open " + (brand?.0 ?? link.name))
        }
    }

    @ViewBuilder private var credits: some View {
        let categories = availableCategories
        if let category = selectedCategory.flatMap({ categories.contains($0) ? $0 : nil }) ?? categories.first {
            VStack(alignment: .leading, spacing: 14) {
                Text("In your library").font(Brand.section)
                HStack(spacing: 6) {
                    ForEach(categories, id: \.self) { option in
                        Button(option.rawValue) { model.personCreditCategories[person.id] = option.rawValue }
                            .buttonStyle(QuietButtonStyle())
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(option == category ? Color.white.opacity(0.12) : .clear, in: Capsule())
                            .accessibilityAddTraits(option == category ? .isSelected : [])
                    }
                }
                creditSection(category)
            }
        } else if sections.count == CreditCategory.allCases.count && sections.values.allSatisfy({ $0.phase == .empty }) {
            Text("No credited titles in your libraries.").foregroundStyle(.secondary)
        } else {
            ProgressView("Loading credits…")
        }
    }

    private func creditSection(_ category: CreditCategory) -> some View {
        let bucket = sections[category] ?? CatalogBucket()
        let wide = category == .shows || category == .episodes
        let width: CGFloat = wide ? 260 : 158
        return VStack(alignment: .leading, spacing: 12) {
            if bucket.phase == .loading || bucket.loadingMore { ProgressView() }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: width), spacing: 18)], alignment: .leading, spacing: 20) {
                ForEach(bucket.items) { item in
                    VStack(alignment: .leading, spacing: 6) {
                        MediaCard(model: model, item: item, style: wide ? .landscape : .poster,
                                  width: width, context: "person|" + category.rawValue)
                        let roles = item.people.filter { $0.id == person.id }.map { $0.role.isEmpty ? $0.type : $0.role }
                        if !roles.isEmpty {
                            Text(roles.joined(separator: " · ")).font(.caption).lineLimit(2).foregroundStyle(.secondary)
                        }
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
        .id(category)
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


private struct PersonBiography: View {
    let text: String
    @Binding var expanded: Bool
    @State private var fullHeight: CGFloat = 0
    @State private var collapsedHeight: CGFloat = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(text).lineLimit(expanded ? nil : 4)
                .fixedSize(horizontal: false, vertical: true).foregroundStyle(.secondary)
                .background(alignment: .topLeading) {
                    Text(text).fixedSize(horizontal: false, vertical: true).hidden()
                        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { fullHeight = $0 }
                }
                .background(alignment: .topLeading) {
                    Text(text).lineLimit(4).fixedSize(horizontal: false, vertical: true).hidden()
                        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { collapsedHeight = $0 }
                }
            if expanded || fullHeight > collapsedHeight + 1 {
                Button(expanded ? "Show Less" : "Show More") { expanded.toggle() }
                    .buttonStyle(QuietButtonStyle())
            }
        }
    }
}
