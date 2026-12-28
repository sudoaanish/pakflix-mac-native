import SwiftUI

struct NavigationTab: Identifiable, Equatable {
    let id: String
    let screen: Screen
    let name: String
}

struct PersonalLibraryGroup: Codable {
    let name: String
    let libraryIDs: Set<String>

    func members(in libraries: [LibraryView]) -> [LibraryView] {
        libraries.filter { $0.isPersonalMedia && libraryIDs.contains($0.id) }
    }
}

struct NavigationLayout: Codable {
    var personalLibraryGroup: PersonalLibraryGroup?
    var order: [String] = []
    var visibility: [String: Bool] = [:]

    func visible(_ id: String) -> Bool {
        id == "home" || (visibility[id] ?? (id != "originals"))
    }

    func ordered(_ tabs: [NavigationTab]) -> [NavigationTab] {
        var remaining = tabs.filter { $0.id != "home" }
        var result = tabs.filter { $0.id == "home" }
        for id in order {
            if let index = remaining.firstIndex(where: { $0.id == id }) {
                result.append(remaining.remove(at: index))
            }
        }
        return result + remaining
    }
}

struct NavigationCustomizationView: View {
    @ObservedObject var model: AppModel
    @State private var editingGroup = false

    var body: some View {
        let tabs = Array(model.availableNavigationTabs.dropFirst())
        VStack(alignment: .leading, spacing: 16) {
            Text("Customize Navigation Bar").font(.title2.bold())
            List {
                Label("Home", systemImage: "pin.fill")
                ForEach(Array(tabs.enumerated()), id: \.element.id) { index, tab in
                    HStack {
                        Toggle(tab.name, isOn: Binding(
                            get: { model.navigationTabVisible(tab.id) },
                            set: { model.setNavigationTab(tab.id, visible: $0) }
                        ))
                        Spacer()
                        Button {
                            model.moveNavigationTabs(from: IndexSet(integer: index), to: index - 1)
                        } label: { Image(systemName: "chevron.up") }
                        .accessibilityLabel("Move " + tab.name + " up").disabled(index == 0)
                        Button {
                            model.moveNavigationTabs(from: IndexSet(integer: index), to: index + 2)
                        } label: { Image(systemName: "chevron.down") }
                        .accessibilityLabel("Move " + tab.name + " down").disabled(index == tabs.count - 1)
                    }
                }.onMove(perform: model.moveNavigationTabs)
            }
            HStack {
                if model.personalLibraries.count > 1 || model.personalLibraryGroup != nil {
                    Button(model.personalLibraryGroup == nil ? "Merge Libraries…" : "Edit Merged Libraries…") {
                        editingGroup = true
                    }
                }
                Button("Reset to Default") { model.resetNavigationLayout() }
                Spacer()
                Button("Done") { model.customizingNavigation = false }.keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 510, height: 400)
            .sheet(isPresented: $editingGroup) {
                PersonalLibraryGroupEditor(model: model, group: model.personalLibraryGroup)
            }
    }
}


private struct PersonalLibraryGroupEditor: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var selected: Set<String>

    init(model: AppModel, group: PersonalLibraryGroup?) {
        self.model = model
        _name = State(initialValue: group?.name ?? "Home Media")
        _selected = State(initialValue: group?.libraryIDs ?? Set(model.personalLibraries.map(\.id)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Merge Personal Media Libraries").font(.title2.bold())
            TextField("Name", text: $name)
            List(model.personalLibraries) { library in
                Toggle(library.name, isOn: Binding(
                    get: { selected.contains(library.id) },
                    set: { if $0 { selected.insert(library.id) } else { selected.remove(library.id) } }
                ))
            }.frame(minHeight: 140)
            Text("This combines the shortcuts on this Mac. Your Jellyfin libraries stay separate.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                if model.personalLibraryGroup != nil {
                    Button("Unmerge") { model.setPersonalLibraryGroup(nil); dismiss() }
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    model.setPersonalLibraryGroup(PersonalLibraryGroup(name: name, libraryIDs: selected))
                    dismiss()
                }.keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                              model.personalLibraries.filter { selected.contains($0.id) }.count < 2)
            }
        }.padding(24).frame(width: 460)
    }
}
