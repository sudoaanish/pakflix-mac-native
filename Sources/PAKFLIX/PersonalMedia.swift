import SwiftUI

struct PersonalMediaView: View {
    @ObservedObject var model: AppModel
    let target: Screen
    @State private var viewingPhoto: MediaItem?
    @FocusState private var focusedID: String?

    private var bucket: CatalogBucket { model.catalogs[target] ?? CatalogBucket() }
    private var sort: CatalogSort { model.catalogOptions[target]?.sort ?? .title }
    private var key: String { "personal|" + String(describing: target) + "|" + sort.rawValue }
    private var title: String {
        if case .personalFolder(_, _, let name) = target { return name }
        return model.library(for: target)?.name ?? "Home Videos & Photos"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                HStack {
                    Text(title).font(Brand.page)
                    Spacer()
                    Menu {
                        ForEach([CatalogSort.title, .recent], id: \.self) { order in
                            Button(order.rawValue) {
                                var options = model.catalogOptions[target] ?? CatalogOptions()
                                options.sort = order
                                model.setCatalogOptions(options, for: target)
                            }
                        }
                    } label: {
                        MenuLabel(title: sort.rawValue, symbol: "arrow.up.arrow.down")
                    }.menuStyle(.borderlessButton).padding(.horizontal, 14).frame(height: 40).modifier(FloatingSurface())
                }
                if case .failed(let message) = bucket.phase {
                    HStack {
                        Text(message).foregroundStyle(.secondary)
                        Button("Retry") { load(reset: true) }.buttonStyle(ActionStyle())
                    }
                }
                if bucket.phase == .loading {
                    ProgressView("Loading…")
                } else if bucket.phase == .empty {
                    Text("This folder is empty.").foregroundStyle(.secondary)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 184), spacing: 18)], alignment: .leading, spacing: 22) {
                    ForEach(bucket.items) { item in
                        Button { open(item) } label: {
                            VStack(alignment: .leading, spacing: 8) {
                                Color.clear.aspectRatio(4 / 3.0, contentMode: .fit).overlay {
                                    if isFolder(item) {
                                        PersonalFolderArtwork(api: model.api, folder: item)
                                    } else {
                                        ArtworkView(api: model.api, item: item, type: item.ownExtraArtwork.first ?? "Primary", width: 512)
                                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                                            .clipped()
                                            .overlay(alignment: .bottomTrailing) {
                                                if item.kind == "Video" {
                                                    Image(systemName: "play.circle.fill").font(.title2).padding(10)
                                                }
                                            }
                                    }
                                }.clipShape(RoundedRectangle(cornerRadius: 12))
                                    .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(focusedID == item.id ? Brand.green : .clear, lineWidth: 2) }
                                Text(item.name).font(.headline).lineLimit(1)
                            }
                        }.buttonStyle(QuietButtonStyle()).focusable().focused($focusedID, equals: item.id)
                            .accessibilityHint(isFolder(item) ? "Opens folder" : item.kind == "Photo" ? "Opens photo" : "Plays video")
                            .onAppear {
                                if bucket.items.suffix(8).contains(where: { $0.id == item.id }),
                                   bucket.hasMore, bucket.moreError == nil { load(reset: false) }
                            }
                    }
                }
                if bucket.loadingMore { ProgressView("Loading more…") }
                if let message = bucket.moreError {
                    HStack {
                        Text(message).foregroundStyle(.secondary)
                        Button("Retry") { load(reset: false) }.buttonStyle(ActionStyle())
                    }
                }
            }.padding(26).background(ScrollBookmark(model: model, key: key))
        }.id(key)
            .task(id: target) {
                if bucket.phase == .idle { load(reset: true) }
                focusedID = model.focusBookmarks[key]
            }
            .onChange(of: focusedID) { _, id in
                if let id { model.focusBookmarks[key] = id }
            }
            .sheet(item: $viewingPhoto, onDismiss: { focusedID = model.focusBookmarks[key] }) { photo in
                PersonalPhotoViewer(model: model, target: target, selectedID: photo.id)
            }
    }

    private func isFolder(_ item: MediaItem) -> Bool { item.kind == "Folder" || item.kind == "PhotoAlbum" }

    private func open(_ item: MediaItem) {
        model.focusBookmarks[key] = item.id
        if isFolder(item) { model.openPersonalFolder(item, in: target) }
        else if item.kind == "Photo" { viewingPhoto = item }
        else if item.kind == "Video" { model.play(item) }
    }

    private func load(reset: Bool) { model.loadCatalog(target, reset: reset, pageSize: 42) }
}

struct MergedPersonalLibrariesView: View {
    @ObservedObject var model: AppModel
    @FocusState private var focusedID: String?
    private let key = "merged-personal"

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                Text(model.personalLibraryGroup?.name ?? "Home Media").font(Brand.page)
                    .accessibilityAddTraits(.isHeader)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 184), spacing: 18)], alignment: .leading, spacing: 22) {
                    ForEach(model.mergedPersonalMembers) { library in
                        Button {
                            model.focusBookmarks[key] = library.id
                            model.show(.library(library.id))
                        } label: {
                            VStack(alignment: .leading, spacing: 8) {
                                Color.clear.aspectRatio(4 / 3.0, contentMode: .fit).overlay {
                                    PersonalFolderArtwork(api: model.api, folder: MediaItem([
                                        "Id": library.id, "Name": library.name, "Type": "Folder"
                                    ]))
                                }.clipShape(RoundedRectangle(cornerRadius: 12))
                                    .overlay {
                                        RoundedRectangle(cornerRadius: 12)
                                            .strokeBorder(focusedID == library.id ? Brand.green : .clear, lineWidth: 2)
                                    }
                                Text(library.name).font(.headline)
                            }
                        }.buttonStyle(QuietButtonStyle()).focusable().focused($focusedID, equals: library.id)
                    }
                }
            }.padding(26).background(ScrollBookmark(model: model, key: key))
        }.task { focusedID = model.focusBookmarks[key] }
    }
}

private struct PersonalFolderArtwork: View {
    let api: JellyfinAPI
    let folder: MediaItem
    @State private var representative: MediaItem?
    @State private var needsRepresentative = false

    var body: some View {
        let artwork = representative ?? folder
        let types = artwork.ownExtraArtwork
        ArtworkView(api: api, item: artwork, type: types.first ?? "Primary", width: 512,
                    onArtworkUnavailable: { if representative == nil { needsRepresentative = true } },
                    fallbackTypes: Array(types.dropFirst()), placeholderSymbol: "folder.fill")
            .frame(maxWidth: .infinity, maxHeight: .infinity).clipped()
            .task(id: "\(api.context?.id.uuidString ?? "")|\(folder.id)|\(needsRepresentative)") {
                guard needsRepresentative, representative == nil, let owner = api.context else { return }
                let key = api.catalogCacheKey(kind: "Photo,Video", start: 0, limit: 8, parentID: folder.id, sort: "SortName")
                let page: PagedItems?
                if let cached = api.cachedPage(key) { page = cached }
                else {
                    page = try? await api.catalog(kind: "Photo,Video", start: 0, limit: 8,
                                                  parentID: folder.id, sort: "SortName", owner: owner)
                }
                guard api.owns(owner), !Task.isCancelled else { return }
                representative = page?.items.first { !$0.ownExtraArtwork.isEmpty }
                    ?? page?.items.first { $0.kind == "Photo" }
            }
    }
}

private struct PersonalPhotoViewer: View {
    @ObservedObject var model: AppModel
    let target: Screen
    @State var selectedID: String
    @Environment(\.dismiss) private var dismiss
    @State private var failed = false
    @State private var requestID = UUID()

    private var photos: [MediaItem] { model.catalogs[target]?.items.filter { $0.kind == "Photo" } ?? [] }
    private var index: Int { photos.firstIndex(where: { $0.id == selectedID }) ?? 0 }

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                Text(photos[safe: index]?.name ?? "Photo").font(.headline).lineLimit(1)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Group {
                if let photo = photos[safe: index] {
                    ArtworkView(api: model.api, item: photo, width: 2560, contentMode: .fit,
                                onImage: { _ in failed = false },
                                onArtworkUnavailable: { failed = true })
                        .id(requestID)
                        .overlay(alignment: .bottom) {
                            if failed {
                                HStack {
                                    Text("Photo unavailable")
                                    Button("Retry") { failed = false; requestID = UUID() }
                                }.padding(12).modifier(FloatingSurface()).padding()
                            }
                        }
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity).background(.black)
            HStack {
                Button("Previous") { move(-1) }.keyboardShortcut(.leftArrow, modifiers: []).disabled(index == 0)
                Text(model.catalogs[target]?.hasMore == true ? "Photo \(index + 1)" : "\(photos.isEmpty ? 0 : index + 1) of \(photos.count)")
                    .monospacedDigit()
                Button("Next") { move(1) }.keyboardShortcut(.rightArrow, modifiers: []).disabled(index + 1 >= photos.count)
                if model.catalogs[target]?.loadingMore == true { ProgressView().controlSize(.small) }
                if model.catalogs[target]?.moreError != nil {
                    Button("Retry Loading Photos") { model.loadCatalog(target, reset: false, pageSize: 42) }
                }
            }
        }.padding(20).frame(minWidth: 620, idealWidth: 940, minHeight: 400, idealHeight: 650)
            .task(id: "\(selectedID)|\(model.catalogs[target]?.nextIndex ?? 0)") {
                if photos.count - index < 4, let bucket = model.catalogs[target], bucket.hasMore, bucket.moreError == nil {
                    model.loadCatalog(target, reset: false, pageSize: 42)
                }
            }
    }

    private func move(_ delta: Int) {
        let next = index + delta
        if photos.indices.contains(next) {
            failed = false
            requestID = UUID()
            selectedID = photos[next].id
        }
    }
}
