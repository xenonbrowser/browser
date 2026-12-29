import SwiftUI
import XenonCore

struct TabGroupSettings: View {
    @Environment(BrowserStore.self) private var browser
    @State private var edit = GroupEdit()

    var body: some View {
        Form {
            ForEach(browser.tabManager.groups) { group in
                let count = browser.tabManager.tabs(inGroup: group.id).count
                HStack {
                    LabeledContent(group.name, value: count == 1 ? "1 Tab" : "\(count) Tabs")
                    Menu("Group options for \(group.name)", systemImage: "ellipsis") {
                        GroupActions(group: group, edit: $edit)
                    }
                    .labelStyle(.iconOnly)
                    .help("Group options")
                }
            }
            .onMove { [groups = browser.tabManager.groups] indices, destination in
                guard let index = indices.first else { return }
                browser.tabManager.moveGroup(groups[index].id, by: destination - index - (destination > index ? 1 : 0))
            }
            .onDelete { [groups = browser.tabManager.groups] offsets in
                if let index = offsets.first { edit.deleting = groups[index] }
            }
        }
        .modifier(GroupDialogs(edit: $edit))
        .overlay {
            if browser.tabManager.groups.isEmpty {
                ContentUnavailableView {
                    EmptyScene(symbol: "square.on.square.fill")
                    Text("No tab groups")
                } description: {
                    Text("Make one from the menu in the tab overview.")
                }
            }
        }
    }
}
