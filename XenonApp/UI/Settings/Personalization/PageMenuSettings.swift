import SwiftUI
import XenonCore

struct PageMenuSettings: View {
    @AppStorage(PageMenuItem.key) private var stored = ""

    var body: some View {
        Form {
            ForEach(PageMenuItem.sections, id: \.self) { section in
                Section {
                    ForEach(section.items + section.more) { item in
                        Toggle(isOn: Binding {
                            !PageMenuItem.hidden(stored).contains(item)
                        } set: { isOn in
                            var hidden = PageMenuItem.hidden(stored)
                            if isOn { hidden.remove(item) } else { hidden.insert(item) }
                            stored = PageMenuItem.store(hidden: hidden)
                        }) {
                            Label(item.title, systemImage: item.symbol)
                        }
                    }
                } header: {
                    if let more = section.moreTitle, !section.more.isEmpty {
                        SettingHelpLabel(title: section.title,
                                         explanation: "\(section.items.map(\.title).formatted()) show at the top of the menu. The rest open from \(more).")
                    } else {
                        Text(section.title)
                    }
                }
            }
            Section {
                Button("Show All") { stored = "" }.disabled(stored.isEmpty)
            }
        }
    }
}
