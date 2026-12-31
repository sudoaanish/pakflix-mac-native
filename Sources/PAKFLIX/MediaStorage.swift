import SwiftUI

enum MediaStorageLocation: String, Codable, CaseIterable, Identifiable {
    case server = "Server"
    case cloud = "Cloud"

    var id: Self { self }
}

struct MediaStorageRules: Codable, Equatable {
    var paths: [String: MediaStorageLocation] = [:]
    var libraries: [String: MediaStorageLocation] = [:]

    static func pathKey(_ input: String) -> String? {
        let path = input.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
        let windowsDrive = path.range(of: #"^[A-Za-z]:(/|$)"#, options: .regularExpression) != nil
        guard windowsDrive || (path.hasPrefix("/") && !path.contains("://")) else { return nil }
        let trimmed = String(path.dropLast(path.reversed().prefix(while: { $0 == "/" }).count))
        guard !trimmed.isEmpty else { return nil }
        return windowsDrive || path.hasPrefix("//") ? trimmed.lowercased() : trimmed
    }

    func location(for path: String) -> MediaStorageLocation? {
        guard let key = Self.pathKey(path) else { return nil }
        let match = paths.keys.filter { key == $0 || key.hasPrefix($0 + "/") }
            .max { $0.count < $1.count }
        return match.flatMap { paths[$0] }
    }

    func locations(for item: MediaItem, ancestorIDs: [String] = []) -> [MediaStorageLocation] {
        let fallback = ancestorIDs.lazy.compactMap { libraries[$0] }.first
        let declaredPaths = item.sources.map(\.path)
        let paths = declaredPaths.isEmpty ? [item.storagePath] : declaredPaths.enumerated().map { index, path in
            path ?? (index == 0 ? item.storagePath : nil)
        }
        let matches = paths.map { $0.flatMap(location(for:)) ?? fallback }
        guard matches.allSatisfy({ $0 != nil }) else { return [] }
        return MediaStorageLocation.allCases.filter { matches.contains($0) }
    }
}

struct MediaStorageLabel: View {
    @ObservedObject var model: AppModel
    let item: MediaItem
    @State private var ancestorIDs: [String] = []

    private var hasPathMatch: Bool { !model.mediaStorageRules.locations(for: item).isEmpty }
    private var requestID: String { "\(item.id)|\(model.storageRulesRevision)|\(hasPathMatch)" }

    var body: some View {
        let locations = model.mediaStorageRules.locations(for: item, ancestorIDs: ancestorIDs)
        let name = locations.map(\.rawValue).joined(separator: " and ")
        Text("Storage · " + name)
            .font(Brand.metadata).foregroundColor(Brand.muted)
            .frame(height: name.isEmpty ? 0 : nil)
            .opacity(name.isEmpty ? 0 : 1)
            .accessibilityHidden(name.isEmpty)
            .task(id: requestID) { await loadAncestors() }
    }

    private func loadAncestors() async {
        ancestorIDs = []
        guard !hasPathMatch, !model.mediaStorageRules.libraries.isEmpty, let owner = model.api.context else { return }
        guard let ids = try? await model.api.ancestorIDs(for: item.id, owner: owner),
              model.api.owns(owner), !Task.isCancelled else { return }
        ancestorIDs = ids
    }
}

struct MediaStorageSettings: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var path = ""
    @State private var location: MediaStorageLocation = .server

    var body: some View {
        let rules = model.mediaStorageRules
        VStack(alignment: .leading, spacing: 16) {
            Text("Media Storage").font(.title2.bold())
            Text("Label media as Server or Cloud. Enter paths as Jellyfin sees them on the server. Use drive or folder rules for libraries that span both locations.")
                .font(.callout).foregroundStyle(.secondary)

            List {
                Section("Drives and folders") {
                    ForEach(rules.paths.keys.sorted(), id: \.self) { pathKey in
                        HStack {
                            Text(pathKey).textSelection(.enabled)
                            Spacer()
                            Picker("Location for " + pathKey, selection: Binding(
                                get: { model.mediaStorageRules.paths[pathKey] ?? .server },
                                set: { model.setStoragePath(pathKey, location: $0) }
                            )) {
                                ForEach(MediaStorageLocation.allCases) { Text($0.rawValue).tag($0) }
                            }.labelsHidden().fixedSize()
                            Button {
                                model.setStoragePath(pathKey, location: nil)
                            } label: { Image(systemName: "minus.circle") }
                            .accessibilityLabel("Remove " + pathKey)
                        }
                    }
                    HStack {
                        TextField("Drive or folder, e.g. R: or /mnt/rclone", text: $path)
                        Picker("Location for new path", selection: $location) {
                            ForEach(MediaStorageLocation.allCases) { Text($0.rawValue).tag($0) }
                        }.labelsHidden().fixedSize()
                        Button("Add") {
                            model.setStoragePath(path, location: location)
                            path = ""
                        }.disabled(MediaStorageRules.pathKey(path) == nil)
                    }
                }
                Section("Libraries") {
                    ForEach(model.libraries.filter { $0.catalogKind != nil }) { library in
                        Picker(library.name, selection: Binding(
                            get: { model.mediaStorageRules.libraries[library.id] },
                            set: { model.setStorageLibrary(library.id, location: $0) }
                        )) {
                            Text("Unassigned").tag(nil as MediaStorageLocation?)
                            ForEach(MediaStorageLocation.allCases) { Text($0.rawValue).tag(Optional($0)) }
                        }
                    }
                }
            }
            HStack {
                Text("Assignments are saved on this Mac for this Jellyfin account.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 610, height: 460)
    }
}
