import SwiftUI
import XenonCore

/// An item of a setting that is a choice in an order: a toolbar button, a section of the start page.
protocol ShownItem: StoredOrder, Identifiable {
    var title: String { get }
    var symbol: String { get }
    var detail: String? { get }
    var tint: Color { get }
}

extension ToolbarButton: ShownItem {
    var tint: Color { .accentColor }
}
extension StartSection: ShownItem {
    var detail: String? { nil }

    var tint: Color {
        switch self {
        case .favorites: .orange
        case .recent: .blue
        case .recentlyClosed: .indigo
        case .readingList: .purple
        case .bookmarks: .teal
        }
    }
}

/// The shown items of such a setting, to put in order and take away, over the rest, to add.
struct ShownItemsEditor<Item: ShownItem, More: View>: View {
    @Environment(\.browserTheme) private var theme
    let shown: [Item]
    /// The title over the items left to add.
    let rest: String
    var styled = false
    var choices = Array(Item.allCases)
    var locked: Item?
    var unlimited = false
    var canAdd: ((Item) -> Bool)?
    var usage: String?
    let save: (String) -> Void
    /// The sections under the two lists.
    @ViewBuilder let more: () -> More

    var body: some View {
        let hidden = choices.filter { !shown.contains($0) }
        Form {
            Section {
                ForEach(shown) { item in
                    if item == locked {
                        HStack {
                            row(item)
                            Spacer()
                            Label("TestFlight", systemImage: "lock.fill").font(.footnote)
                        }
                        .lockedToolbarItem(item.title)
                        .deleteDisabled(true)
                    } else {
                        row(item)
                    }
                }
                .onMove { from, to in
                    let index = to - from.count(in: 0..<to)
                    save(Item.move(from.map { shown[$0] }, to: index, in: shown))
                }
                .onDelete { offsets in
                    save(Item.remove(offsets.map { shown[$0] }, from: shown))
                }
            } header: {
                HStack {
                    Text("Shown, top to bottom")
                    if let usage {
                        Spacer()
                        Text(usage).foregroundStyle(.secondary)
                    }
                }
            }
            .listRowBackground(theme.panel)
            if !hidden.isEmpty {
                Section(rest) {
                    ForEach(hidden) { item in
                        HStack {
                            row(item)
                            Spacer()
                            BrowserControl(title: "Show " + item.title, symbol: "plus.circle.fill") {
                                save(unlimited ? Item.store(shown + [item]) : Item.insert(item, at: shown.count, into: shown, canInsert: canAdd))
                            }
                            .foregroundStyle(.green)
                            .disabled(!unlimited && !(canAdd?(item) ?? Item.canAdd(item, to: shown)))
                        }
                    }
                }
                .listRowBackground(theme.panel)
            }
            more().listRowBackground(theme.panel)
        }
        .environment(\.editMode, .constant(.active))
        // A row added to an always-editing list comes without its remove and reorder controls, so the
        // list is made again whenever the number of shown items changes.
        .id(shown.count)
    }

    private func row(_ item: Item) -> some View {
        Label {
            if let detail = item.detail {
                SettingHelpLabel(title: item.title, explanation: detail)
            } else {
                Text(item.title)
            }
        } icon: {
            XenonTheme.glyph(item.symbol, color: item.tint, styled: styled)
        }
    }
}
