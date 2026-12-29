import SwiftUI
import XenonCore

struct TabSearch: View {
    @Binding var tools: TabTools

    var body: some View {
        if tools.search != nil {
            HStack(spacing: 4) {
                SheetSearchField(prompt: "Search tabs", query: Binding { tools.search ?? "" } set: { tools.search = $0 })
                BrowserControl(dismissing: "End tab search") { tools.search = nil }
            }
            .padding(4)
            .floatingBrowserControl()
            .frame(maxWidth: 500)
            .padding(.horizontal)
        }
    }
}

/// Search and Tab List use the same actions, accessible titles and private icon treatment.
struct TabRows: View {
    @Environment(BrowserStore.self) private var browser
    @Environment(\.browserTheme) private var theme
    @Environment(\.dynamicTypeSize) private var typeSize
    let tabs: [BrowserTab]
    @Binding var tools: TabTools
    var supportsSplit = false
    var compact = false
    let close: () -> Void

    var body: some View {
        List {
            ForEach(tabs) { tab in
                let selected = tools.selection?.contains(tab.id) ?? (tab.id == browser.tabManager.selectedTabID)
                Button {
                    guard tools.shouldOpen(tab.id) else { return }
                    browser.tabManager.select(tab)
                    close()
                } label: {
                    HStack(spacing: 12) {
                        if tools.selection != nil {
                            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(.tint)
                        } else {
                            tab.previewIcon(size: 36, theme: theme)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text(tab.title).fontWeight(.semibold)
                                .lineLimit(typeSize.isAccessibilitySize ? 4 : 1)
                            if let detail = tab.displayHost, detail != tab.title {
                                Text(detail).font(.subheadline).foregroundStyle(.secondary)
                                    .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                            }
                        }
                        Spacer(minLength: 0)
                        if tab.isPinned { Image(systemName: "pin.fill").font(.footnote) }
                        if selected, tools.selection == nil {
                            Image(systemName: "checkmark").foregroundStyle(.tint)
                        }
                    }
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .foregroundStyle(theme.ink)
                .accessibilityLabel(tab.spokenTitle)
                .accessibilityValue(tab.displayHost ?? "")
                .accessibilityAddTraits(selected ? .isSelected : [])
                .listRowInsets(compact ? EdgeInsets(top: 4, leading: 14, bottom: 4, trailing: 14) : nil)
                .listRowBackground(theme.panel)
                .listRowSeparator(.hidden)
                .modifier(TabActions(tab: tab, sorting: false, supportsSplit: supportsSplit, finish: close))
                .moveDisabled(!tools.sorting)
                .deleteDisabled(tools.sorting || tools.selection != nil)
            }
            .onMove { [tabs] indices, destination in
                guard let index = indices.first else { return }
                let target = destination > index ? destination - 1 : destination
                guard tabs.indices.contains(target) else { return }
                browser.tabManager.reorder(tabs[index].id, onto: tabs[target].id)
            }
            .onDelete { [tabs] offsets in
                if let index = offsets.first { browser.tabManager.close(tabs[index], swiped: true) }
            }
        }
        .scrollContentBackground(.hidden)
        .contentMargins(.top, tools.search == nil ? nil : 0, for: .scrollContent)
        .environment(\.editMode, .constant(tools.sorting ? .active : .inactive))
        .overlay {
            if tabs.isEmpty && !tools.query.isEmpty {
                if compact {
                    Label("No matching tabs", systemImage: "magnifyingglass").foregroundStyle(theme.ink)
                } else { ContentUnavailableView.search(text: tools.query) }
            }
        }
    }
}

/// A page with no tabs says so; the private one says what it is for.
struct EmptyTabs<Undo: View>: View {
    @Environment(\.browserAnimation) private var motion
    let isPrivate: Bool
    @ViewBuilder let undo: Undo

    var body: some View {
        ViewThatFits(in: .vertical) {
            message
            ScrollView { message }
        }
        .transition(motion == nil ? .opacity : XenonTheme.rise)
    }

    private var message: some View {
        ContentUnavailableView {
            EmptyScene(symbol: isPrivate ? "hand.raised.fill" : nil)
            Text(isPrivate ? "Private Browsing" : "No Tabs").font(.title2.bold())
        } description: {
            if isPrivate {
                // The scene draws behind the text, where a secondary color is hard to read.
                Text("Private tabs stay out of your history, and their cookies go when you close them.")
                    .foregroundStyle(Color.primary)
            }
        } actions: {
            undo.padding(.top, 12)
        }
    }
}

/// The open tabs as a plain list, for a Tabs button set to open one.
struct TabList: View {
    @Environment(\.browserTheme) private var regularTheme
    @Environment(\.privateBrowserTheme) private var privateTheme
    private var theme: XenonTheme { showsPrivate ? privateTheme : regularTheme }
    @Environment(BrowserStore.self) private var browser
    @Environment(\.browserAnimation) private var motion
    @State var page: TabSet
    @State private var tools = TabTools()
    let close: () -> Void

    private var showsPrivate: Bool { page.isPrivate }
    private func switchGroup(_ id: UUID?) { page = TabSet(isPrivate: false, group: id) }
    private var tabs: [BrowserTab] { browser.tabManager.listedTabs(in: page, matching: tools.query) }
    private var locked: Bool { showsPrivate && browser.privacy.privateIsLocked }

    private func undoButton(includeRecent: Bool = false) -> some View {
        UndoCloseButton(includeRecent: includeRecent) { restore in
            restore()
            close()
        }
    }

    var body: some View {
        let empty = tabs.isEmpty && tools.query.isEmpty && !locked
        NavigationStack {
            TabRows(tabs: tabs, tools: $tools, close: close)
            .safeAreaInset(edge: .top) { TabSearch(tools: $tools) }
            .background {
                theme.tabBackdrop(isPrivate: showsPrivate)
            }
            .overlay {
                ZStack {
                    if empty {
                        EmptyTabs(isPrivate: showsPrivate) {
                            if !showsPrivate { undoButton(includeRecent: true) }
                        }
                    }
                }
                .animation(motion, value: empty)
            }
            .overlay { if locked { PrivateLock() } }
            .safeAreaInset(edge: .bottom) {
                if !showsPrivate && !empty { undoButton() }
            }
            .modifier(TabDialogs(tools: $tools, page: page, tabs: tabs, finish: close, show: switchGroup))
            .navigationTitle(showsPrivate ? "Private Tabs" : browser.tabManager.groups.first { $0.id == page.group }?.name ?? "Tabs")
            .navigationBarTitleDisplayMode(.inline)
            .statusClusterInCorner()
            .toolbar {
                ToolbarItemGroup(placement: .cancellationAction) {
                    TabOptions(tools: $tools, page: page, tabs: tabs, show: switchGroup)
                    BrowserControl(title: showsPrivate ? "Show regular tabs" : "Show private tabs",
                                   symbol: showsPrivate ? "hand.raised.fill" : "hand.raised") {
                        page = TabSet(isPrivate: !showsPrivate, group: browser.tabManager.currentGroup)
                    }
                }
                ToolbarItemGroup(placement: .confirmationAction) {
                    BrowserControl(title: showsPrivate ? "New private tab" : "New tab", symbol: "plus", feedback: .actionOwned) {
                        browser.tabManager.newTab(in: page)
                        close()
                    }
                    BrowserControl(dismissing: "Close", action: close)
                }
            }
        }
        .browserPalette(theme)
        .sheetSurface(theme)
        .presentationDetents([.medium, .large])
    }
}

/// Choose the axis before the outer group pager begins. Only browsing accepts both directions.
struct TabPan: UIGestureRecognizerRepresentable {
    let axis: Axis
    var browsing = false
    var enabled = true
    var onTouch: (() -> Void)?
    private let tracking: (space: Namespace.ID, update: (CGPoint?, Bool) -> Void)?
    private let action: ((CGPoint, CGFloat, CGFloat, Bool) -> Void)?

    /// Observe the first touch without competing with a page's scrolling, selection or links.
    init(enabled: Bool, onTouch: @escaping () -> Void) {
        axis = .horizontal
        self.enabled = enabled
        self.onTouch = onTouch
        tracking = nil
        action = nil
    }

    init(axis: Axis, browsing: Bool = false, enabled: Bool, onTouch: (() -> Void)? = nil,
         action: @escaping (CGPoint, CGFloat, CGFloat, Bool) -> Void) {
        self.axis = axis
        self.browsing = browsing
        self.enabled = enabled
        self.onTouch = onTouch
        self.action = action
        tracking = nil
    }

    init(space: Namespace.ID, enabled: Bool, track: @escaping (CGPoint?, Bool) -> Void) {
        axis = .horizontal
        browsing = true
        self.enabled = enabled
        tracking = (space, track)
        action = nil
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func updateUIGestureRecognizer(_ pan: UIPanGestureRecognizer, context: Context) {
        context.coordinator.axis = axis
        context.coordinator.browsing = browsing
        context.coordinator.onTouch = onTouch
        context.coordinator.recognizesPan = action != nil || tracking != nil
        pan.isEnabled = enabled
    }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.delegate = context.coordinator
        return pan
    }

    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
        // A tile lifts on a horizontal pan but follows both axes, even outside its
        // scroll view. A cancelled pan never supplies a drop point.
        if let (space, track) = tracking {
            switch pan.state {
            case .began, .changed, .ended:
                track(context.converter.location(in: .named(space)), pan.state == .ended)
            case .cancelled, .failed: track(nil, true)
            default: break
            }
            return
        }
        guard let action else { return }
        let held = context.coordinator
        let delta = pan.translation(in: nil)
        let velocity = pan.velocity(in: nil)
        let offset = browsing ? delta.x : min(0, axis == .vertical ? delta.y : delta.x)
        switch pan.state {
        // The view has not moved yet, so this is a point on it.
        case .began:
            held.start = context.converter.localLocation
            action(held.start, offset, 0, false)
        case .changed: action(held.start, offset, 0, false)
        case .ended: action(held.start, offset, axis == .vertical ? velocity.y : velocity.x, true)
        case .cancelled, .failed: action(held.start, 0, 0, true)
        default: break
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var start = CGPoint.zero
        var axis = Axis.horizontal
        var browsing = false
        var onTouch: (() -> Void)?
        var recognizesPan = true

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            onTouch?()
            return recognizesPan
        }

        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let pan = recognizer as? UIPanGestureRecognizer else { return false }
            let velocity = pan.velocity(in: pan.view)
            if axis == .vertical { return velocity.y < 0 && abs(velocity.y) > abs(velocity.x) }
            return (browsing || velocity.x < 0) && abs(velocity.x) > abs(velocity.y)
        }

        func gestureRecognizer(_ recognizer: UIGestureRecognizer,
                               shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            other.view is UIScrollView
        }
    }
}
