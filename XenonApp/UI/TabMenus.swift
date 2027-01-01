import SwiftUI
import XenonCore

/// Search is scoped to the side that opened it. Reordering is explicit so a drag never dismisses a card.
@MainActor
struct TabTools {
    var selection: Set<UUID>?
    var group = GroupEdit()
    var closed: BrowserSheet.Presentation?
    var asksToCloseAll = false
    var pulledToClose = false

    mutating func shouldOpen(_ id: UUID) -> Bool {
        guard !sorting else { return false }
        guard selection != nil else { return true }
        selection?.formSymmetricDifference([id])
        return false
    }

    func closable(_ tabs: [BrowserTab]) -> Set<UUID> {
        Set(tabs.filter { !$0.isPinned }.map(\.id))
    }

    func closeTitle(_ tabs: [BrowserTab], _ page: TabSet) -> String {
        let count = closable(tabs).count
        let kind = page.isPrivate ? "Private " : ""
        return count == 1 ? "Close \(kind)Tab" : "Close All \(count) \(kind)Tabs"
    }

    var search: String?
    var sorting = false
    var query: String { search?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }
}

struct GroupEdit {
    var naming = false
    var name = ""
    var renaming: UUID?
    var deleting: TabGroup?

    mutating func edit(_ group: TabGroup? = nil) {
        renaming = group?.id
        name = group?.name ?? ""
        naming = true
    }
}

struct GroupActions: View {
    @Environment(BrowserStore.self) private var browser
    let group: TabGroup
    @Binding var edit: GroupEdit
    var perform: (@escaping () -> Void) -> Void = { $0() }

    var body: some View {
        Button("Rename Tab Group", systemImage: "pencil") { perform { edit.edit(group) } }
        if browser.tabManager.groups.first?.id != group.id {
            Button("Move Group Earlier", systemImage: "arrow.up") { perform { browser.tabManager.moveGroup(group.id, by: -1) } }
        }
        if browser.tabManager.groups.last?.id != group.id {
            Button("Move Group Later", systemImage: "arrow.down") { perform { browser.tabManager.moveGroup(group.id, by: 1) } }
        }
        Button("Delete Tab Group", systemImage: "trash", role: .destructive) { perform { edit.deleting = group } }
    }
}

struct GroupDialogs: ViewModifier {
    @Environment(BrowserStore.self) private var browser
    @Binding var edit: GroupEdit
    var show: (UUID?) -> Void = { _ in }

    func body(content: Content) -> some View {
        let group = edit.deleting
        let members = group.map { browser.tabManager.tabs(inGroup: $0.id) } ?? []
        let count = members.count
        let title = "Delete “\(group?.name ?? "")” (\(count == 1 ? "1 tab" : "\(count) tabs"))?"
        content
            .alert(edit.renaming == nil ? "New Tab Group" : "Rename Tab Group", isPresented: $edit.naming) {
                TextField("Name", text: $edit.name)
                Button("Cancel", role: .cancel) {}
                Button(edit.renaming == nil ? "Create" : "Rename") {
                    if let id = edit.renaming {
                        browser.tabManager.renameGroup(id, to: edit.name)
                    } else {
                        browser.tabManager.newGroup(named: edit.name)
                        show(browser.tabManager.currentGroup)
                    }
                }
                .disabled(edit.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .confirmationDialog(title, isPresented: Binding { group != nil } set: {
                if !$0 { edit.deleting = nil }
            }, titleVisibility: .visible, presenting: group) { target in
                Button(count == 0 ? "Delete Empty Group" : "Keep Tabs in Main List") {
                    browser.tabManager.deleteGroup(target.id)
                    show(nil)
                }
                if count > 0 {
                    Button(count == 1 ? "Close 1 Tab" : "Close \(count) Tabs", role: .destructive) {
                        browser.tabManager.deleteGroup(target.id, closingTabs: true)
                        show(nil)
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                if members.contains(where: \.isPinned) { Text("Closing the group’s tabs also closes pinned tabs.") }
            }
    }
}

private struct MoveTabs: View {
    @Environment(BrowserStore.self) private var browser
    let ids: Set<UUID>
    var finish: () -> Void = {}

    var body: some View {
        Menu("Move to Tab Group", systemImage: "square.on.square") {
            Button("Tabs") { move(to: nil) }
            ForEach(browser.tabManager.groups) { group in
                Button(group.name) { move(to: group.id) }
            }
        }
    }

    private func move(to group: UUID?) {
        browser.tabManager.move(ids, toGroup: group)
        finish()
    }
}

struct TabOptions: View {
    @Environment(\.hasMultipleProfiles) private var hasMultipleProfiles
    @Environment(BrowserStore.self) private var browser
    @Binding var tools: TabTools
    let page: TabSet
    let tabs: [BrowserTab]
    let show: (UUID?) -> Void
    var openSettings: (() -> Void)?
    var layout: Binding<String>?
    @Environment(\.browserTheme) private var theme
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var presented = false
    @State private var pending: (() -> Void)?

    private var unlocked: Bool { !page.isPrivate || !browser.privacy.privateIsLocked }

    var body: some View {
        button
            .onChange(of: browser.screenCommand) { _, command in
                guard command == .settings, let openSettings else { return }
                browser.screenCommand = nil
                choose(openSettings)
            }
    }

    @ViewBuilder private var button: some View {
        if let openSettings, let layout, tools.selection == nil {
            // A native Menu detaches its ControlGroup during dismissal. Keep the
            // shortcuts and rows in one presentation until it has finished closing.
            Button("Tab options", systemImage: page.isPrivate ? ToolbarButton.newPrivateTab.symbol : ToolbarButton.pageMenu.symbol) {
                presented = true
                browser.haptics.play(.tap)
            }
            .foregroundStyle(.tint)
            .help("Tab options")
            .popover(isPresented: $presented) {
                BrowserPopover(width: typeSize.isAccessibilitySize ? 300 : 260) {
                    options(layout: layout, openSettings: openSettings)
                }
                .buttonStyle(.plain)
                .browserPalette(theme)
                .onDisappear {
                    let action = pending
                    pending = nil
                    action?()
                }
            }
        } else {
            let selected = tools.selection?.intersection(tabs.map(\.id))
            browserMenu(selected.map { "Selected tab actions, \($0.count) selected" } ?? "Tab options",
                        isPrivate: page.isPrivate) {
                if let selected {
                    let eligible = tools.closable(tabs).intersection(selected)
                    Section(selected.count == 1 ? "1 Tab Selected" : "\(selected.count) Tabs Selected") {
                        Button(eligible.count == 1 ? "Close 1 Tab" : "Close \(eligible.count) Tabs",
                               systemImage: "xmark", role: .destructive) {
                            browser.tabManager.close(eligible)
                            tools.selection = nil
                        }
                        .disabled(eligible.isEmpty)
                        if !page.isPrivate {
                            MoveTabs(ids: selected) { tools.selection = nil }.disabled(selected.isEmpty)
                        }
                    }
                    Button("Done Selecting", systemImage: "checkmark") { tools.selection = nil }
                } else {
                    Section { pageActions }
                    Section { submenus }
                }
            }
        }
    }

    // Present the keyboard or the next sheet only after the popover has let go of its anchor.
    private func choose(_ action: @escaping () -> Void) {
        guard presented else { return action() }
        pending = action
        presented = false
    }

    @ViewBuilder private var pageActions: some View {
        if unlocked {
            Button("Search Tabs", systemImage: ToolbarButton.search.symbol) {
                choose {
                    tools.search = ""
                    tools.sorting = false
                }
            }
            if !page.isPrivate {
                Button("Recently Closed", systemImage: "arrow.uturn.backward.square") {
                    choose { tools.closed = .init(destination: .recentlyClosed, tab: nil) }
                }
            }
            if tools.sorting {
                Button("Done Reordering", systemImage: "checkmark") { choose { tools.sorting = false } }
            }
        }
    }

    @ViewBuilder private var submenus: some View {
        if hasMultipleProfiles {
            ProfileMenu(page: unlocked && browser.tabManager.selectedTab?.isPrivate == page.isPrivate ? browser.tabManager.selectedTab : nil, perform: choose)
        }
        if unlocked {
            Menu(PageMenuItem.tabActions.title, systemImage: PageMenuItem.tabActions.symbol) {
                if !tools.sorting {
                    Button("Reorder Tabs", systemImage: "arrow.up.arrow.down") { choose { tools.sorting = true } }
                }
                Button("Select Tabs", systemImage: "checkmark.circle") {
                    choose {
                        tools.sorting = false
                        tools.selection = []
                    }
                }
                .disabled(tabs.isEmpty)
                if !tools.closable(tabs).isEmpty {
                    Button(tools.closeTitle(tabs, page), systemImage: "xmark", role: .destructive) {
                        choose { tools.asksToCloseAll = true }
                    }
                }
            }
        }
        Menu("Tab Groups", systemImage: "square.on.square") {
            Button("New Tab Group", systemImage: "plus.square.on.square") { choose { tools.group.edit() } }
            Picker("Tab Groups", selection: Binding { page.isPrivate ? browser.tabManager.currentGroup : page.group } set: { id in
                choose {
                    browser.tabManager.show(group: id)
                    show(id)
                }
            }) {
                Text("Tabs").tag(UUID?.none)
                ForEach(browser.tabManager.groups) { Text($0.name).tag($0.id as UUID?) }
            }
            .pickerStyle(.inline)
            if let group = browser.tabManager.groups.first(where: { $0.id == page.group }) {
                GroupActions(group: group, edit: $tools.group, perform: choose)
            }
        }
    }

    private func options(layout: Binding<String>, openSettings: @escaping () -> Void) -> some View {
        VStack(spacing: 0) {
            if unlocked {
                pageActions.labelStyle(OptionLabel.action)
                Divider().padding(.vertical, 6)
            }
            submenus.labelStyle(OptionLabel.submenu)
            Divider().padding(.vertical, 6)
            let shortcuts = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
            shortcuts {
                browserShortcuts(haptics: browser.haptics, openSettings: { choose(openSettings) }) {
                    ForEach(ToolbarOptions.tabLayouts, id: \.self) { style in
                        let selected = layout.wrappedValue == style
                        let symbol = style == ToolbarOptions.tabLayouts[0] ? "rectangle.stack" : "square.grid.2x2"
                        Button(style, systemImage: selected ? symbol + ".fill" : symbol) {
                            choose {
                                guard layout.wrappedValue != style else { return }
                                layout.wrappedValue = style
                                browser.haptics.play(.tap)
                            }
                        }
                        .foregroundStyle(selected ? theme.tint : theme.ink)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
            }
            .labelStyle(typeSize.isAccessibilitySize ? OptionLabel.action : .shortcut)
        }
        .foregroundStyle(theme.ink)
        .padding(12)
    }

    private enum OptionLabel: LabelStyle {
        case action, submenu, shortcut

        func makeBody(configuration: Configuration) -> some View {
            if self == .shortcut {
                VStack(spacing: 5) {
                    configuration.icon.font(.body)
                    configuration.title.font(.caption)
                }
                .frame(maxWidth: .infinity, minHeight: 54)
                .contentShape(Rectangle())
            } else {
                HStack(spacing: 10) {
                    configuration.icon.font(.system(size: 18)).frame(width: 24)
                    configuration.title.fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    if self == .submenu {
                        Image(systemName: "chevron.forward").font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
            }
        }
    }
}

extension EnvironmentValues {
    @Entry var tabSupportsSplit = false
    @Entry fileprivate var tabMoves: [UUID: (earlier: UUID?, later: UUID?)] = [:]
}

struct TabDialogs: ViewModifier {
    @Environment(\.browserAnimation) private var motion
    @Environment(BrowserStore.self) private var browser
    @Environment(\.paneFold) private var fold
    @Binding var tools: TabTools
    let page: TabSet
    let tabs: [BrowserTab]
    let finish: () -> Void
    let show: (UUID?) -> Void

    /// The grid and search rows share the full order, even if a search hides a neighbour.
    private var moves: [UUID: (earlier: UUID?, later: UUID?)] {
        var result: [UUID: (earlier: UUID?, later: UUID?)] = [:]
        for pinned in [true, false] {
            var last: [TabSet: UUID] = [:]
            for tab in browser.tabManager.tabs where tab.isPinned == pinned {
                let previous = last.updateValue(tab.id, forKey: tab.set)
                result[tab.id] = (previous, nil)
                if let previous { result[previous]?.later = tab.id }
            }
        }
        return result
    }

    func body(content: Content) -> some View {
        let title = tools.closeTitle(tabs, page)
        let confirm = Button(title, role: .destructive) { browser.tabManager.close(tools.closable(tabs)) }
        content
            .environment(\.tabMoves, moves)
            .animation(motion, value: tools.search != nil)
            .animation(motion, value: tools.selection)
            .animation(motion, value: tools.sorting)
            .onChange(of: page) { tools = TabTools() }
            .onChange(of: page.isPrivate, initial: true) { browser.tabManager.showsPrivateTabs = page.isPrivate }
            .onDisappear { browser.tabManager.showsPrivateTabs = false }
            .onChange(of: browser.privacy.privateIsLocked) { if page.isPrivate { tools = TabTools() } }
            .onChange(of: tools.query) { if tools.selection != nil { tools.selection = [] } }
            .onChange(of: tabs.map(\.id)) { if tools.pulledToClose { tools.pulledToClose = false } }
            .paneSheet(item: $tools.closed, fold: fold) {
                LibraryView(presentation: $tools.closed, showing: $0, folded: $1, didRecover: finish)
            }
            .modifier(GroupDialogs(edit: $tools.group, show: show))
            .confirmationDialog(title + "?", isPresented: $tools.asksToCloseAll, titleVisibility: .visible) {
                confirm
            }
            .alert(title + "?", isPresented: $tools.pulledToClose) {
                Button("Cancel", role: .cancel) {}
                confirm
            } message: {
                if page.isPrivate {
                    Text("Closed private tabs can’t be reopened.")
                } else if tabs.contains(where: \.isPinned) {
                    Text("Pinned tabs stay open.")
                }
            }
    }
}

struct TabActions: ViewModifier {
    @Environment(\.tabMoves) private var targets
    @Environment(BrowserStore.self) private var browser
    let tab: BrowserTab
    let sorting: Bool
    @Environment(\.tabSupportsSplit) private var supportsSplit
    let finish: () -> Void

    func body(content: Content) -> some View {
        Group {
            if sorting {
                content
                    .overlay(alignment: .topTrailing) {
                        Image(systemName: "line.3.horizontal").padding(8)
                            .background(.regularMaterial, in: Circle()).accessibilityHidden(true)
                    }
                    .draggable(tab.id.uuidString) {
                        Image(systemName: "square.on.square").padding().background(.regularMaterial, in: Circle())
                    }
                    .dropDestination(for: String.self) { items, _ in
                        guard let value = items.first, let id = UUID(uuidString: value) else { return false }
                        return browser.tabManager.reorder(id, onto: tab.id)
                    }
            } else {
                content.contextMenu {
                    if !tab.isPrivate {
                        MoveTabs(ids: [tab.id])
                        Button(tab.isPinned ? "Unpin Tab" : "Pin Tab", systemImage: tab.isPinned ? "pin.slash" : "pin") {
                            browser.tabManager.togglePin(tab)
                        }
                    }
                    if supportsSplit {
                        Button("Open in Split View", systemImage: "rectangle.split.2x1") {
                            browser.tabManager.openInSplitView(tab)
                            finish()
                        }
                    }
                    moves
                    Button("Close Tab", systemImage: "xmark") { browser.tabManager.close(tab) }
                }
            }
        }
        .accessibilityActions { moves }
    }

    @ViewBuilder private var moves: some View {
        if let earlier = targets[tab.id]?.earlier {
            Button("Move Earlier", systemImage: "arrow.up") { browser.tabManager.reorder(tab.id, onto: earlier) }
        }
        if let later = targets[tab.id]?.later {
            Button("Move Later", systemImage: "arrow.down") { browser.tabManager.reorder(tab.id, onto: later) }
        }
    }
}

/// The same choices are reachable from Tabs and from behind a profile lock.
/// Only a deliberately chosen web address can cross between stores.
struct ProfileMenu: View {
    @EnvironmentObject private var scene: BrowserScene
    @EnvironmentObject private var profiles: BrowserProfiles
    @Environment(BrowserStore.self) private var browser
    var page: BrowserTab?
    var link: URL?
    var perform: (@escaping () -> Void) -> Void = { $0() }
    var quickSettings: (() -> Void)?
    var addressIcon: BrowserProfiles.Identity?
    var menuSettings: (() -> Void)?
    @Environment(\.browserTheme) private var theme
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var presented = false
    @State private var pending: (() -> Void)?

    var body: some View {
        if let quickSettings {
            switcher(settings: quickSettings)
        } else if let link {
            openMenu(link)
        } else {
            let current = profiles.identity(browser.profile.id)
            Menu {
                if profiles.hasAlternatives { Section("Switch Profile") { targets() } }
                if let menuSettings {
                    Button("Profile settings", systemImage: ToolbarButton.settings.symbol,
                           action: browser.haptics.toolbarAction(.settings, perform: menuSettings))
                }
                if let page, !browser.privacy.isLocked(page), let url = page.continuationURL { openMenu(url) }
            } label: {
                Label { Text(current.name) } icon: { ProfileIcon(item: current, size: 22) }
            }
            .accessibilityLabel("Profiles, " + current.name)
            .help("Switch Profile")
        }
    }

    private func switcher(settings: @escaping () -> Void) -> some View {
        let button = ToolbarButton.profiles
        let current = profiles.identity(browser.profile.id)
        return Button(action: browser.haptics.toolbarAction(button) { presented = true }) {
            if let addressIcon {
                ProfileIcon(item: addressIcon, size: 20).accessibilityHidden(true)
            } else {
                Image(systemName: button.symbol)
            }
        }
        .buttonStyle(BrowserIconButtonStyle(symbolSize: 20))
        .accessibilityLabel(button.title)
        .accessibilityIdentifier(addressIcon == nil ? button.title : "Address bar profile")
        .accessibilityValue(addressIcon.map { $0.name + ", " + $0.iconDescription } ?? current.name)
        .help(button.title)
        .popover(isPresented: $presented) {
            BrowserPopover(width: typeSize.isAccessibilitySize ? 300 : 260, header: {
                HStack {
                    Text(SettingsPage.profiles.title).font(.headline)
                    Spacer()
                    BrowserControl(title: "Profile settings", symbol: ToolbarButton.settings.symbol) {
                        pending = settings
                        presented = false
                    }
                }
                .padding(.leading, 16)
                .padding(.trailing, 6)
                Divider()
            }) {
                VStack(spacing: 4) {
                    let next = profiles.preferred(for: nil, in: browser.profileScene)
                    if next.id != current.id || profiles.focus != nil {
                        LabeledContent("New Browsing", value: next.name)
                            .font(.subheadline)
                            .foregroundStyle(theme.detailInk)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    ForEach(profiles.choices) { item in
                        ProfileRow(item: item, active: item.id == current.id) {
                            pending = { Task { await scene.select(item.id) } }
                            presented = false
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
            .buttonStyle(.plain)
            .foregroundStyle(theme.ink)
            .presentationBackground(theme.paper)
            .browserPalette(theme)
            .onDisappear {
                let action = pending
                pending = nil
                action?()
            }
        }
    }

    @ViewBuilder private func openMenu(_ url: URL) -> some View {
        if BrowserEntry.web(url) {
            Menu("Open in Another Profile", systemImage: "arrow.up.forward.square") {
                targets(Kagi.withoutToken(url))
            }
        }
    }

    private func targets(_ url: URL? = nil) -> some View {
        ForEach(profiles.choices.filter { $0.id != browser.profile.id }) { item in
            Button {
                perform {
                    Task { await scene.select(item.id, opening: url.map { .init(url: $0) }) }
                }
            } label: {
                Label { Text(item.name) } icon: {
                    if item.locked { Image(systemName: "lock") }
                    else { ProfileIcon(item: item, size: 22) }
                }
            }
        }
    }
}
