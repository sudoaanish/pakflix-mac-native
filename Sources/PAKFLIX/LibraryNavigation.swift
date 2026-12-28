import SwiftUI

struct NavigationTab: Identifiable, Equatable {
    let id: String
    let screen: Screen
    let name: String
}

struct NavigationLayout: Codable {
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
                Button("Reset to Default") { model.resetNavigationLayout() }
                Spacer()
                Button("Done") { model.customizingNavigation = false }.keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 460, height: 400)
    }
}
