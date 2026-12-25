import SwiftUI
import Translation
import WebKit
import XenonCore

/// The address pill sits at the top or the bottom, chosen separately for the folded and the open display.
enum AddressPosition {
    static let foldedKey = "xenon.address.folded"
    static let openKey = "xenon.address.open"
    static let choices = ["Top", "Bottom"]
    static let foldedDefault = choices[1]
    static let openDefault = choices[1]
}

/// Where the button pill sits, and what the address field offers while it is typed in.
enum ToolbarOptions {
    static let rightKey = "xenon.pill.onRight"
    static let bottomKey = "xenon.pill.bottom"
    static let contextualKey = "xenon.toolbars.smartButtons"
    static let besideKey = "xenon.address.beside"
    /// A site's fixed bars stay below the status band, chosen separately for the folded and the open display.
    static let clearCameraKey = "xenon.toolbars.clearCamera"
    static let clearCameraOpenKey = "xenon.toolbars.clearCamera.open"
    static let clearCameraFoldedDefault = true
    static let clearCameraOpenDefault = false
    /// On an iPad, the status bar gives its row to an address at the top.
    static let hideStatusBarKey = "xenon.address.hideStatusBar"
    static let tabsOpenKey = "xenon.tabs.opens"
    static let tabsOpen = ["Tab Overview", "Tab List"]
    static let tabLayoutKey = "xenon.tabs.layout"
    static let tabLayouts = ["Stack", "Tiles"]
    static let suggestionsKey = "xenon.search.suggestions"
    static let pastSearchesKey = "xenon.address.pastSearches"
    static let openTabsKey = "xenon.address.openTabs"
    static let fillInKey = "xenon.address.fillIn"
    static let startPageKey = "xenon.address.startPage"
    static let standardKeyboardKey = "xenon.address.standardKeyboard"
}

extension ContextualButton.Context {
    var title: String {
        switch self {
        case .reader: PageMenuItem.reader.title
        case .listening: PageMenuItem.listen.title
        case .moveAside: PageMenuItem.moveAside.title
        case .translated: PageMenuItem.translate.title
        }
    }

    var symbol: String {
        switch self {
        case .reader: PageMenuItem.reader.symbol
        case .listening: PageMenuItem.listen.symbol
        case .moveAside: PageMenuItem.moveAside.symbol
        case .translated: PageMenuItem.translate.symbol
        }
    }
}

extension ContextualButton {
    var title: String {
        switch self {
        case .hideReader: "Hide Reader"
        case .readerAppearance: "Reader Appearance"
        case .pauseResume: "Pause and Resume"
        case .stopListening: "Stop Listening"
        case .putBack: "Put Back"
        case .showOriginal: "Show Original"
        }
    }

    var symbol: String {
        switch self {
        case .hideReader: PageMenuItem.reader.symbol
        case .readerAppearance: "textformat.size"
        case .pauseResume: "pause"
        case .stopListening: "stop"
        case .putBack: "arrow.uturn.backward"
        case .showOriginal: PageMenuItem.translate.symbol
        }
    }
}

/// Shared by the side toolbar, its Settings pages and the live What’s New preview.
struct ContextualButtonPreferences: DynamicProperty {
    @AppStorage(ToolbarOptions.contextualKey) var enabled = true
    @AppStorage(ContextualButton.hiddenKey) private var hidden = ""

    func actions(reader: Bool, listening: Bool, aside: Bool, translated: Bool) -> [ContextualButton] {
        enabled ? ContextualButton.active(reader: reader, listening: listening, aside: aside, translated: translated,
                                          hidden: hidden) : []
    }

    var toggle: some View {
        Toggle("Show Contextual Buttons", isOn: $enabled)
    }

    func visibility(_ button: ContextualButton) -> Binding<Bool> {
        Binding {
            !ContextualButton.named(hidden).contains(button)
        } set: { show in
            let excluded = ContextualButton.named(hidden)
            hidden = show ? ContextualButton.remove([button], from: excluded)
                          : ContextualButton.insert(button, at: excluded.count, into: excluded)
        }
    }
}

/// The choices kept apart for each layout. Every view that reads one asks for it by layout here.
struct LayoutPreferences: DynamicProperty {
    @AppStorage(AddressPosition.foldedKey) private var foldedAddress = AddressPosition.foldedDefault
    @AppStorage(AddressPosition.openKey) private var openAddress = AddressPosition.openDefault
    @AppStorage(ToolbarHiding.key) private var hideFolded = ToolbarHiding.onScroll.rawValue
    @AppStorage(ToolbarHiding.openKey) private var hideOpen = ToolbarHiding.onScroll.rawValue
    @AppStorage(ToolbarOptions.clearCameraKey) private var clearsCameraFolded = ToolbarOptions.clearCameraFoldedDefault
    @AppStorage(ToolbarOptions.clearCameraOpenKey) private var clearsCameraOpen = ToolbarOptions.clearCameraOpenDefault
    @AppStorage(BrowserTab.zoomFoldedKey) private var foldedZoom = 1.0
    @AppStorage(BrowserTab.zoomOpenKey) private var openZoom = 1.0
    @AppStorage(BrowserStyle.key) private var foldedStyle: String?
    @AppStorage(BrowserStyle.openKey) private var openStyle: String?

    func address(_ layout: ToolbarLayout) -> Binding<String> { layout == .compact ? $foldedAddress : $openAddress }
    func addressAtTop(_ layout: ToolbarLayout) -> Bool { address(layout).wrappedValue == AddressPosition.choices[0] }
    func hiding(_ layout: ToolbarLayout) -> Binding<String> { layout == .compact ? $hideFolded : $hideOpen }
    func clearsCamera(_ layout: ToolbarLayout) -> Binding<Bool> { layout == .compact ? $clearsCameraFolded : $clearsCameraOpen }
    func zoom(_ layout: ToolbarLayout) -> Binding<Double> { layout == .compact ? $foldedZoom : $openZoom }

    /// Kept for a display and not for a window's size: pass `BrowserWindow.display`, not its `layout`.
    func style(on display: ToolbarLayout) -> BrowserStyle {
        BrowserStyle(stored: display == .compact ? foldedStyle : openStyle)
    }
}

/// The global choice is shared by Settings, each pane and walkthrough practice.
struct HiddenToolbarPreferences: DynamicProperty {
    @AppStorage(HiddenToolbars.key) var stored = HiddenToolbars.edgeTab.rawValue
    @AppStorage(HiddenToolbars.widthKey) var width = Double(HiddenToolbars.defaultSize.width)
    @AppStorage(HiddenToolbars.heightKey) var height = Double(HiddenToolbars.defaultSize.height)

    var style: HiddenToolbars { HiddenToolbars(stored: stored) }
    var size: CGSize { HiddenToolbars.size(width: width, height: height) }
}

extension BrowserControl {
    static func showToolbars(onRight: Bool, size: CGSize, host: String? = nil, isPrivate: Bool = false,
                             action: @escaping () -> Void) -> some View {
        let target = BrowserLayout.recallTarget(for: size)
        return Button(action: action) {
            Group {
                if let host {
                    HStack(spacing: 5) {
                        if isPrivate { Image(systemName: "hand.raised.fill") }
                        Text(host).lineLimit(1).truncationMode(.middle)
                    }
                    .font(.footnote.weight(.medium))
                    .padding(.horizontal, 22)
                    .frame(height: HiddenToolbars.pillHeight)
                    .floatingBrowserControl()
                    .frame(minWidth: 44, minHeight: 44)
                } else {
                    VStack(spacing: 4) {
                        if isPrivate { Image(systemName: "hand.raised.fill").imageScale(.small) }
                        Image(systemName: onRight ? "chevron.compact.left" : "chevron.compact.right")
                    }
                    .font(.footnote.weight(.semibold))
                    .minimumScaleFactor(0.6)
                    .foregroundStyle(.secondary)
                    .frame(width: size.width, height: size.height)
                    .floatingBrowserControl()
                    .frame(width: target.width, height: target.height)
                }
            }
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isPrivate ? "Show toolbars, Private Browsing" : "Show toolbars")
        .accessibilityIdentifier("Show toolbars")
    }
}

extension SpokenArticle {
    static var voiceInstructions: String {
        let section = if #available(iOS 26, *) { "Read & Speak" } else { "Spoken Content" }
        return "Siri voices aren’t available to Xenon. To download an Enhanced or Premium voice, go back from Xenon’s settings to the main list, then choose Accessibility → \(section) → Voices."
    }

    static func openVoiceSettings(haptics: BrowserHaptics) {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        Task {
            if await UIApplication.shared.open(url) { haptics.play(.tap) }
        }
    }
}

extension ToolbarButton {
    @MainActor static func tabCount(_ count: String) -> some View {
        Image(systemName: ToolbarButton.tabs.symbol)
            .overlay(alignment: .bottomTrailing) {
                // The badge sits on a symbol of fixed size, so it stops growing where it would cover it.
                Text(count).font(.caption2.bold().monospacedDigit())
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    .minimumScaleFactor(0.6).lineLimit(1)
                    .frame(minWidth: 15, maxWidth: 25, minHeight: 15)
                    .background(.background, in: Capsule())
                    .offset(x: 6, y: 5)
            }
    }

    var title: String {
        switch self {
        case .backForward: "Back and Forward"
        case .handle: "Handle"
        case .share: "Share"
        case .tabs: "Show Tabs"
        case .profiles: "Switch Profile"
        case .search: "Search"
        case .bookmarks: "Bookmarks"
        case .newTab: "New Tab"
        case .reload: "Reload"
        case .history: "History"
        case .reader: "Reader"
        case .find: "Find on Page"
        case .addBookmark: "Add Bookmark"
        case .addReadingList: "Add to Reading List"
        case .newPrivateTab: "New Private Tab"
        case .closeTab: "Close Tab"
        case .copyLink: "Copy Link"
        case .translate: "Translate"
        case .darkPage: "Dark Page"
        case .desktopSite: "Desktop Website"
        case .contentBlockers: "Content Blockers"
        case .hideToolbars: "Hide Toolbars"
        case .settings: "Settings"
        case .pageMenu: "Page Menu"
        case .favorites: "Favorites"
        case .downloads: "Downloads"
        case .siteSettings: "Website Settings"
        case .pageZoom: PageMenuItem.zoom.title
        case .fullPageScreenshot: PageMenuItem.fullPageScreenshot.title
        case .printPage: PageMenuItem.printPage.title
        case .exportPDF: PageMenuItem.exportPDF.title
        case .markup: PageMenuItem.markup.title
        case .listen: PageMenuItem.listen.title
        case .feedback: "Send Feedback"
        case .moveAside: PageMenuItem.moveAside.title
        }
    }

    /// What the button does, where its name leaves that open.
    var detail: String? {
        switch self {
        case .backForward: "Back and Forward take two toolbar spaces. Forward appears only when there’s a page ahead."
        case .handle: "Tap to hide the toolbars. Drag to move the buttons. Hold to customize the toolbar."
        case .moveAside: "Moves the toolbars to their other edges until the next page, or until tapped again."
        default: nil
        }
    }

    var symbol: String {
        switch self {
        case .backForward: "chevron.left.forwardslash.chevron.right"
        case .handle: "minus"
        case .share: "square.and.arrow.up"
        case .tabs: "square.on.square"
        case .profiles: SettingsPage.profiles.symbol
        case .search: "magnifyingglass"
        case .bookmarks: "book"
        case .newTab: "plus"
        case .reload: "arrow.clockwise"
        case .history: "clock"
        case .reader: "doc.plaintext"
        case .find: "doc.text.magnifyingglass"
        case .addBookmark: "bookmark"
        case .addReadingList: "eyeglasses"
        case .newPrivateTab: "hand.raised"
        case .closeTab: "xmark"
        case .copyLink: "link"
        case .translate: "translate"
        case .darkPage: "moon"
        case .desktopSite: "desktopcomputer"
        case .contentBlockers: "shield.slash"
        case .hideToolbars: "arrow.down.right.and.arrow.up.left"
        case .settings: "gearshape"
        case .pageMenu: "slider.horizontal.3"
        case .favorites: "star"
        case .downloads: "arrow.down.circle"
        case .siteSettings: "globe"
        case .pageZoom: PageMenuItem.zoom.symbol
        case .fullPageScreenshot: PageMenuItem.fullPageScreenshot.symbol
        case .printPage: PageMenuItem.printPage.symbol
        case .exportPDF: PageMenuItem.exportPDF.symbol
        case .markup: PageMenuItem.markup.symbol
        case .listen: PageMenuItem.listen.symbol
        case .feedback: "exclamationmark.bubble"
        case .moveAside: PageMenuItem.moveAside.symbol
        }
    }

    /// Buttons that act on a loaded page and wait for one.
    var needsPage: Bool {
        [.share, .reload, .reader, .find, .addBookmark, .addReadingList, .copyLink, .translate, .darkPage,
         .desktopSite, .contentBlockers, .siteSettings, .pageZoom].contains(self)
    }
}

extension PageMenuItem {
    var title: String {
        switch self {
        case .reader: "Reader"
        case .listen: "Listen to Page"
        case .printPage: "Print"
        case .exportPDF: "Export PDF"
        case .fullPageScreenshot: "Full Page Screenshot"
        case .markup: "Markup"
        case .share: "Share"
        case .favorite: "Add to Favorites"
        case .bookmark: "Add Bookmark"
        case .readingList: "Add to Reading List"
        case .bookmarks: "Bookmarks"
        case .find: "Find on Page"
        case .zoom: "Page Zoom"
        case .translate: "Translate"
        case .kagiTranslate: "Translate with Kagi"
        case .kagiSummary: "Summarize with Kagi"
        case .darkPage: "Dark Page"
        case .contentBlockers: "Content Blockers"
        case .connection: "Connection"
        case .shields: "Website Settings"
        case .report: "Report a Problem with This Page"
        case .favorites: "Favorites"
        case .downloads: "Downloads"
        case .tabActions: "Tab Actions"
        case .desktopSite: "Request Desktop Website"
        case .hideToolbar: "Hide Toolbar"
        case .history: "History"
        case .readingListOpen: "Reading List"
        case .moveAside: "Move Aside"
        }
    }

    var symbol: String {
        switch self {
        case .reader: "doc.plaintext"
        case .listen: "speaker.wave.2"
        case .printPage: "printer"
        case .exportPDF: "doc"
        case .fullPageScreenshot: "camera.viewfinder"
        case .markup: "pencil.tip"
        case .share: "square.and.arrow.up"
        case .favorite: "star"
        case .bookmark: "bookmark"
        case .readingList, .readingListOpen: "eyeglasses"
        case .bookmarks: "book"
        case .find: "doc.text.magnifyingglass"
        case .zoom: "plus.magnifyingglass"
        case .translate: "translate"
        case .kagiTranslate: "character.bubble"
        case .kagiSummary: "text.badge.checkmark"
        case .darkPage: "moon"
        case .contentBlockers: "shield.slash"
        case .connection: "lock"
        case .shields: ToolbarButton.siteSettings.symbol
        case .report: "exclamationmark.bubble"
        case .favorites: "star"
        case .downloads: "arrow.down.circle"
        case .tabActions: "arrow.up.right.square"
        case .desktopSite: "desktopcomputer"
        case .hideToolbar: "arrow.down.right.and.arrow.up.left"
        case .history: "clock"
        case .moveAside: "arrow.left.arrow.right"
        }
    }
}

/// Keep the same trigger and action order for the page menu and the tab list.
///
/// The system holds a menu's own label while the menu closes, so a label inside a bar that moves on the
/// chosen action arrives after the bar. The icon is therefore drawn beside the menu, as any other button of
/// the bar is, and the menu lies over it with nothing to show.
func browserMenu<Content: View>(_ title: LocalizedStringKey, isPrivate: Bool, iconStyle: some ShapeStyle = .tint,
                                @ViewBuilder content: () -> Content) -> some View {
    let symbol = isPrivate ? ToolbarButton.newPrivateTab.symbol : ToolbarButton.pageMenu.symbol
    return Button(title, systemImage: symbol) {}
        .foregroundStyle(iconStyle)
        .allowsHitTesting(false)
        .accessibilityRepresentation { EmptyView() }
        .overlay {
            Menu(title, systemImage: symbol, content: content)
                .menuOrder(.fixed)
                .foregroundStyle(.clear)
                .help(title)
        }
}

@MainActor @ViewBuilder
func browserShortcuts<Actions: View>(haptics: BrowserHaptics, openSettings: @escaping () -> Void,
                                     @ViewBuilder actions: () -> Actions) -> some View {
    actions()
    Button(ToolbarButton.settings.title, systemImage: ToolbarButton.settings.symbol,
           action: haptics.toolbarAction(.settings, perform: openSettings))
        .keyboardShortcut(",")
}

extension EnvironmentValues {
    @Entry var hasMultipleProfiles = false
    @Entry var pageControls: [UUID: PageControls] = [:]
}

/// Resting frames in each pane's safe coordinates. The start page keeps its rail gutter
/// during address editing. Native errors and notifications also avoid both horizontal rows.
struct PageControls: PreferenceKey, Equatable {
    static let defaultValue: [UUID: PageControls] = [:]
    static func reduce(value: inout [UUID: PageControls], nextValue: () -> [UUID: PageControls]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }

    let rail: CGRect?
    let insets: EdgeInsets
    let editingAddress: Bool
    let editingToolbar: Bool
    let offersFeedbackIntro: Bool

    init(_ controls: BrowserLayout.Controls, in size: CGSize, hasButtons: Bool, direction: LayoutDirection,
         editingAddress: Bool, editingToolbar: Bool, offersFeedbackIntro: Bool) {
        self.editingToolbar = editingToolbar
        self.editingAddress = editingAddress
        self.offersFeedbackIntro = offersFeedbackIntro
        let top = controls.addressAtTop ? max(0, controls.address.maxY) : 0
        rail = hasButtons && !controls.bar ? controls.buttons : nil
        let side = rail.map { controls.onRight ? size.width - $0.minX : $0.maxX } ?? 0
        let leading = controls.onRight == (direction == .rightToLeft)
        insets = EdgeInsets(top: top, leading: leading ? side : 0,
                            bottom: controls.bottomReach(in: size, hasButtons: hasButtons), trailing: leading ? 0 : side)
    }
}

/// A pane's two floating controls: the address pill and the movable button pill.
struct BrowserChrome: View {
    @Environment(\.layoutDirection) private var direction
    @EnvironmentObject private var browser: BrowserStore
    @Environment(\.supportsMultipleWindows) private var supportsMultipleWindows
    @Environment(\.openWindow) private var openWindow
    @Environment(\.browserAnimation) private var motion
    private var profileQuestion: UUID? {
        guard let prompt = browser.profilePrompt, prompt.sourceID == tab.id else { return nil }
        return prompt.id
    }
    @ObservedObject private var speech = SpokenArticle.shared
    @ObservedObject var tab: BrowserTab
    @Environment(\.showSheet) private var showSheet
    let size: CGSize
    let lane: CGRect?
    let addressAtTop: Bool
    /// The Browser Layout of the display the window is on.
    let style: BrowserStyle
    /// The home-indicator inset under the pane, which a bottom address dips into.
    var safeBottom: CGFloat = 0
    /// How far an iPad window's own buttons reach along the row of an address at the top.
    var windowControls: CGFloat = 0
    /// Whether the address has the status bar's row to itself, with websites starting below it.
    var ownsTopRow = false
    let supportsSplit: Bool
    /// A pane beside another keeps its buttons on its outer edge.
    var pinnedRight: Bool?
    let showsNotices: Bool
    let showTabs: () -> Void
    let openPageFeedback: () -> Void
    let openSettings: (SettingsPage?) -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var customizing = false
    /// A compact popover over the page, and the control it points at.
    private struct Popout: Identifiable, Hashable {
        enum Content { case reader, pageZoom }
        enum Anchor { case address, toolbar }
        let content: Content
        let anchor: Anchor
        var id: Self { self }
    }
    @State private var popout: Popout?

    private var recall = HiddenToolbarPreferences()
    @AppStorage(ToolbarOptions.rightKey) private var storedRight = true
    @AppStorage(ToolbarOptions.bottomKey) private var atBottom = false
    private var contextual = ContextualButtonPreferences()
    @AppStorage(ToolbarOptions.besideKey) private var beside = true
    @AppStorage(ToolbarOptions.startPageKey) private var startPageWhenTapped = false
    @AppStorage("xenon.pill.fraction") private var fraction = 1.0
    private var toolbarButtons = ToolbarButtonPreferences()
    @AppStorage(PageMenuItem.key) private var hiddenMenuItems = ""
    @AppStorage(BrowserTab.translateIntoKey) private var translateInto = ""
    @GestureState(resetTransaction: Transaction(animation: .spring(.browser))) private var drag = CGSize.zero
    @State private var isEditing = false
    @State private var editorHeight = BrowserLayout.addressHeight
    @State private var handoffInset: CGFloat?
    /// Whether the address was on screen when a page's field took the keyboard.
    @State private var holdsAddress = false
    /// What has been typed into the address since it took the keyboard.
    @State private var typed = ""
    /// A suggestion to put in the address field, to be typed on to.
    @State private var refill: String?

    private var onRight: Bool { pinnedRight ?? storedRight }
    /// Whether the pill shows its grab handle. Without one it is a slot shorter, and its buttons move it.
    private var hasHandle: Bool { toolbarButtons.order.pinned.contains(.handle) }

    /// Where the controls stand, and the stored buttons they have room for: fewer on a screen too short, or a
    /// bar too narrow, for them all. Controls moved aside stand in their own place while the address is typed in.
    private var placement: (controls: BrowserLayout.Controls, buttons: ToolbarButton.Layout) {
        placement(aside: tab.controlsAside && !isEditing)
    }

    /// The same, with the controls moved `aside` or resting in their own place.
    private func placement(aside: Bool) -> (controls: BrowserLayout.Controls, buttons: ToolbarButton.Layout) {
        let classic = style == .classic ? ToolbarButton.classic(addressAtTop: addressAtTop) : nil
        // Edit the saved toolbar at this window size, before temporary actions displace its buttons.
        let order = toolbarButtons.order
        let actions = customizing ? [] : contextual.actions(reader: tab.isReader, listening: speech.tabID == tab.id,
                                                            aside: aside, translated: tab.isTranslated)
        var layout = ToolbarButton.Layout.empty
        // The layout asks last for the room of the place the buttons end up in.
        let controls = BrowserLayout.controls(pane: size, lane: lane, addressAtTop: addressAtTop, safeBottom: safeBottom,
                                              windowControls: windowControls, atBottom: atBottom, beside: beside,
                                              onRight: onRight, fraction: fraction, handle: hasHandle,
                                              aside: aside, classic: classic.map {
                                                  ($0.leading.slots(forward: tab.canGoForward),
                                                   $0.trailing.slots(forward: tab.canGoForward))
                                              }) { room, bar in
            layout = ToolbarButton.layout(order.pinnedValue, room: room, bar: bar, testFlight: browser.profile.isTestFlight,
                                          overflow: order.moreValue, contextual: actions)
            return layout.slots(forward: tab.canGoForward)
        }
        return (controls, classic?.leading ?? layout)
    }

    @Environment(\.browserTheme) private var theme
    private var onStartPage: Bool { tab.url == nil }
    private var toolbarColor: Color { onStartPage ? theme.tint : .primary }
    /// What moving the controls aside is called, in the page menu and to VoiceOver: its undoing while they are.
    /// Each name is short enough for one line of the menu's row of three.
    private var asideTitle: String { tab.controlsAside ? ContextualButton.putBack.title : PageMenuItem.moveAside.title }

    // A field can occupy the whole width above the keyboard. Leave only the edge tab
    // until editing ends. Only the page's own field counts: the keyboard also rises for the address before
    // `isEditing` follows its focus, and hiding the address then would drop that focus. An address focus request
    // keeps the address in place so it can take the keyboard from the page.
    private var typingOnPage: Bool {
        guard #available(iOS 26, *), !onStartPage, tab.pageError == nil, !isEditing, !tab.wantsAddressFocus,
              !customizing, BrowserLayout.hasKeyboard(safeBottom: safeBottom) else { return false }
        return tab.loadedWebView?.isTyping == true
    }

    private func showToolbars() {
        // Either pane in this window can own the keyboard.
        if typingOnPage { tab.loadedWebView?.window?.endEditing(true) }
        tab.controls = .shown
    }

    var body: some View {
        let (controls, buttons) = placement
        let buttonSlots = buttons.slots(forward: tab.canGoForward)
        let atTop = controls.addressAtTop
        let rest = controls.address, alone = controls.alone
        // Keep the bar and suggestions above the keyboard's old edge during
        // the gap between Split View letting go and the full window taking focus.
        let held = isEditing && !atTop ? max(0, (handoffInset ?? 0) - safeBottom) : 0
        let editingSize = CGSize(width: size.width, height: max(editorHeight, size.height - held))
        let address = isEditing ? BrowserLayout.addressFrame(pane: editingSize, lane: lane, atTop: atTop, editing: true,
                                                             safeBottom: safeBottom, windowControls: windowControls) : rest
        let pill = controls.buttons
        // Frames are in pane coordinates. An address in the status band sits above the pane.
        let band = max(0, -rest.minY)
        let tucked = tab.controls != .shown && !isEditing
        let hidden = tucked || typingOnPage
        let pageControls = PageControls(controls, in: size, hasButtons: buttonSlots > 0, direction: direction,
                                        editingAddress: isEditing || tab.wantsAddressFocus, editingToolbar: customizing,
                                        offersFeedbackIntro: !browser.profile.feedbackTipSeen && !tab.isPrivate && !hidden
                                            && buttons.shown.contains(.feedback))
        let bottom = BrowserLayout.pageBottom(
            pane: size, placement: controls, hasButtons: buttonSlots > 0, safeBottom: safeBottom,
            previousExpanded: tab.pageBottom.expanded, controls: tab.controls, editing: isEditing, hidden: recall.style)
        let recallStyle = controls.hidden(recall.style, typing: typingOnPage)
        let recallTop = BrowserLayout.recallTop(placement: controls, hidden: recall.style)
        // A page behind the address while it is typed in keeps clear of the field.
        let controlsEdge = atTop ? VerticalEdge.top : .bottom
        // Keep the outside edge anchored to the top of the pane or the keyboard as lines wrap.
        let growth = isEditing ? max(0, editorHeight - address.height) : 0
        let controlsHeight = BrowserLayout.addressHeight + 12 + growth + held
        ZStack {
            // A start page behind the field is left as it is, to be used or to show what is typed.
            let showStartPage = onStartPage || startPageWhenTapped
            if isEditing, showStartPage, tab.url != nil {
                // The start page stands in for the page while the address is typed in.
                NewTabView(tab: tab, controlsEdge: controlsEdge, controlsHeight: controlsHeight)
                    .frame(width: size.width, height: size.height)
                    .offset(y: band / 2)
                    .transition(XenonTheme.fade)
            } else if isEditing, !showStartPage, typed.isEmpty {
                Color.black.opacity(0.4)
                    .ignoresSafeArea()
                    .onTapGesture { isEditing = false }
                    .accessibilityHidden(true)
                    .transition(XenonTheme.fade)
            }
            if isEditing, !typed.isEmpty {
                AddressSuggestionsPage(tab: tab, typed: typed, onStartPage: showStartPage, controlsEdge: controlsEdge,
                                       controlsHeight: controlsHeight, statusLane: lane, fill: { refill = $0 }) { isEditing = false }
                    .id(tab.id)
                    .frame(width: size.width, height: size.height)
                    .offset(y: band / 2)
                    .transition(XenonTheme.fade)
            }
            if hidden && recallStyle == .addressPill {
                BrowserControl.showToolbars(onRight: controls.onRight, size: recall.size,
                                            host: tab.displayHost ?? "Start Page", isPrivate: tab.isPrivate,
                                            action: browser.haptics.action { showToolbars() })
                    .frame(maxWidth: alone.width)
                    .accessibilityValue(tab.displayHost ?? "")
                    .accessibilityAction(named: asideTitle) {
                        tab.controlsAside.toggle()
                        browser.haptics.play(.tap)
                    }
                    .help("Show toolbars")
                    .position(x: controls.recallPillCenter.x, y: controls.recallPillCenter.y + band)
                    .transition(.opacity)
            } else if hidden {
                let nub = BrowserLayout.recallNubFrame(pane: size, placement: controls, size: recall.size)
                let inward: CGFloat = controls.onRight ? -1 : 1
                BrowserControl.showToolbars(onRight: controls.onRight, size: nub.size, isPrivate: tab.isPrivate,
                                            action: browser.haptics.action { showToolbars() })
                // The nub follows the finger, though not off its own edge.
                .offset(x: inward * max(inward * drag.width, 0), y: drag.height)
                .highPriorityGesture(DragGesture(minimumDistance: 10, coordinateSpace: .global)
                    .updating($drag) { value, state, _ in state = value.translation }
                    .onEnded { value in
                        let move = value.translation
                        let drop = CGPoint(x: nub.midX + move.width, y: nub.midY + move.height)
                        let across = (drop.x > size.width / 2) != controls.onRight
                        if across || abs(move.height) >= abs(move.width) {
                            putDown(buttonsAt: drop)
                        } else if inward * move.width > 24 {
                            showToolbars()
                            browser.haptics.play(.tap)
                        }
                    })
                .accessibilityValue(tab.displayHost ?? "")
                .accessibilityActions { moveActions }
                .help("Show toolbars. Drag to move the buttons.")
                .position(x: nub.midX, y: nub.midY + band)
                .transition(.offset(x: -inward * BrowserLayout.recallTarget(for: nub.size).width).combined(with: .opacity))
            }
            // An address on screen stays in the window, unseen, while a page's field has the keyboard. UIKit forgets
            // which field an AutoFill suggestion belongs to when another text field leaves the window, and then
            // fills nothing.
            if !tucked || (typingOnPage && holdsAddress) {
                let anchor = atTop ? UnitPoint.top : .bottom
                addressPill
                    .frame(width: address.width, height: isEditing ? nil : address.height)
                    .fixedSize(horizontal: false, vertical: true)
                    .onGeometryChange(for: CGFloat.self, of: \.size.height) { editorHeight = $0 }
                    // Travel as one unit so buttons fading in or out stay inside the pill.
                    .geometryGroup()
                    .position(x: address.midX, y: address.midY + band + (atTop ? growth : -growth) / 2)
                    .scaleEffect(typingOnPage ? 0.4 : 1, anchor: anchor)
                    .opacity(typingOnPage ? 0 : 1)
                    .allowsHitTesting(!typingOnPage)
                    .accessibilityHidden(typingOnPage)
                    .transition(.scale(scale: 0.4, anchor: anchor).combined(with: .opacity))
            }
            if !hidden && !isEditing && controls.bar && buttonSlots > 0 {
                buttonBar(buttons.shown, in: pill, band: band)
                if let trailing = controls.trailing {
                    buttonBar(ToolbarButton.classic(addressAtTop: atTop).trailing.shown, in: trailing, band: band)
                }
            }
        }
        // The rail leaves while editing. Keep its resting gutter so the start page
        // doesn't reflow under the keyboard or during the rail's return.
        .preference(key: PageControls.self, value: onStartPage || tab.pageError != nil || pageControls.editingAddress
                    || pageControls.editingToolbar || pageControls.offersFeedbackIntro ? [tab.id: pageControls] : [:])
        .foregroundStyle(.primary)
        .labelStyle(.iconOnly)
        .frame(width: size.width, height: size.height + band)
        .overlay {
            // Classic Browser's row shares the address's edge, across the pane from a prompt.
            let obstacle = hidden || buttonSlots == 0 || controls.trailing != nil ? nil : pill.offsetBy(dx: 0, dy: band)
            PagePromptLayout(atBottom: atTop, toolbar: obstacle, bar: controls.bar) {
                if !isEditing && (profileQuestion != nil || tab.linkPrompt != nil || tab.offeredTheme != nil) {
                    PagePromptCard(tab: tab)
                        .id(tab.linkPrompt?.id)
                        .id(profileQuestion)
                        // An app icon that loads mid-slide lands inside the moving card, not at its resting place.
                        .geometryGroup()
                        .transition(.move(edge: atTop ? .bottom : .top).combined(with: .opacity))
                }
            }
            .animation(motion, value: profileQuestion)
            .animation(motion, value: tab.linkPrompt)
            .animation(motion, value: tab.offeredTheme)
        }
        .overlay {
            if showsNotices, !isEditing, profileQuestion == nil, tab.linkPrompt == nil, tab.offeredTheme == nil {
                // Clip the slide at the inner edge of the address, including when it sits in the status band.
                // Keep the same notice and expiry task while the toolbar animation moves it.
                // The hidden page already reserves space for the optional recall pill.
                let above = atTop && !hidden
                let topInset = above ? address.maxY + band : 0
                let bottomInset = hidden ? max(0, bottom.obscured - safeBottom) : atTop ? 0 : size.height - address.minY
                let rail = hidden ? nil : pageControls.rail?.offsetBy(dx: 0, dy: band - topInset)
                PagePromptLayout(atBottom: !above, toolbar: rail, bar: false,
                                 noticeCenter: hidden ? size.width / 2 : address.midX) {
                    BrowserNotices(tab: tab, downloads: browser.downloads)
                        .environment(\.noticeEdge, above ? .top : .bottom)
                }
                .clipped()
                .padding(.top, topInset)
                .padding(.bottom, bottomInset)
            }
        }
        .accessibilityHidden(customizing)
        .overlay {
            if !hidden && !isEditing && !controls.bar && (buttonSlots > 0 || hasHandle) {
                ToolbarEditor(order: toolbarButtons.binding, pane: size, placement: controls,
                              layout: buttons, editing: customizing,
                              drag: drag, settings: { confirmCustomization(); openSettings(.toolbars) },
                              done: confirmCustomization) {
                    buttonPill(buttons, resting: pill, onRight: controls.onRight)
                        .labelStyle(.iconOnly)
                        .foregroundStyle(toolbarColor)
                        .buttonStyle(BrowserIconButtonStyle(symbolSize: 20))
                }
                .offset(y: band / 2)
                .transition(.offset(x: controls.onRight ? 90 : -90).combined(with: .opacity))
            }
        }
        .offset(y: -band)
        .onChange(of: typingOnPage) { _, typing in
            holdsAddress = typing && !tucked
            // Dismissing the keyboard brings back auto-hidden controls just like scrolling up.
            // A deliberate hide or Until tapped still needs the edge tab.
            if !typing, !BrowserLayout.hasKeyboard(safeBottom: safeBottom) {
                tab.controls = tab.controls.scrolledUp
            }
        }
        .onChange(of: tab.id) { finishCustomizing() }
        .onChange(of: scenePhase) { if scenePhase == .background { finishCustomizing() } }
        .onChange(of: hidden || isEditing || !showsNotices || !hasHandle || controls.bar) { _, unavailable in
            if unavailable { finishCustomizing() }
        }
        .onDisappear(perform: finishCustomizing)
        .animation(motion, value: hidden)
        .animation(motion, value: recall.style)
        .animation(motion, value: isEditing)
        // What is typed takes the start page's place, and gives it back, without a jump.
        .animation(motion?.speed(2), value: typed.isEmpty)
        // The keyboard moves the address after the typing ends, and the icons in it are to go along.
        .animation(motion, value: address)
        .animation(motion, value: buttons)
        .animation(motion, value: buttonSlots)
        .animation(motion, value: atBottom)
        .animation(motion, value: tab.controlsAside)
        // Moved aside for a page, the controls return to their places with the next one.
        .onChange(of: tab.url) { tab.controlsAside = false; finishCustomizing() }
        // Choosing a link on either start page ends typing. A reload or redirect behind it leaves the edit alone.
        .onReceive(tab.willOpenPage) { isEditing = false }
        .onChange(of: tab.isLoading) { _, loading in if loading { finishCustomizing() } }
        .statusBarHidden(tucked || ownsTopRow)
        // The page keeps its own bars clear of what these controls take of its edges. A tab that
        // takes this pane's place is told too, whatever the tab before it was told.
        .onChange(of: pageControls.insets, initial: true) { updateReaderInsets(pageControls.insets) }
        .onChange(of: ownsTopRow) { updateReaderInsets(pageControls.insets) }
        .onChange(of: bottom, initial: true) { tab.pageBottom = bottom }
        .onChange(of: recallTop, initial: true) { tab.recallTop = recallTop }
        .onChange(of: tab.id) {
            tab.pageBottom = bottom
            tab.recallTop = recallTop
            updateReaderInsets(pageControls.insets)
        }
        .modifier(PageTranslation(tab: tab, into: translateInto))
        .alert("Get a more natural voice", isPresented: $tab.offersVoiceDownload) {
            Button("Open Settings") { SpokenArticle.openVoiceSettings(haptics: browser.haptics) }
            Button("Not Now", role: .cancel, action: toolbarAction(.listen))
        } message: {
            Text(SpokenArticle.voiceInstructions)
        }
    }

    private func updateReaderInsets(_ insets: EdgeInsets) {
        let rtl = direction == .rightToLeft
        tab.readerInsets = UIEdgeInsets(top: ownsTopRow ? 0 : insets.top, left: rtl ? insets.trailing : insets.leading,
                                       bottom: 0, right: rtl ? insets.leading : insets.trailing)
    }

    /// The popout while it `belongs` to the control asking, which alone can take it down.
    private func presents(_ belongs: @escaping (Popout) -> Bool) -> Binding<Popout?> {
        Binding { popout.flatMap { belongs($0) ? $0 : nil } } set: { next in
            if next == nil, popout.map(belongs) == true { popout = nil }
        }
    }

    private func popoutContent(_ popout: Popout) -> some View {
        Group {
            switch popout.content {
            case .reader:
                ReaderAppearance(family: tab.readerFamily) {
                    self.popout = nil
                    tab.toggleReader(haptics: browser.haptics)
                }
            case .pageZoom:
                BrowserPopover { SiteZoomPicker(tab: tab).padding(16) }
            }
        }
        .browserPalette(theme)
    }

    /// Opens a popout beside the button on the toolbar. A menu closes with its button, so from there it points at
    /// the address.
    @ViewBuilder private func popoutButton(_ content: Popout.Content, title: String, symbol: String,
                                           onToolbar: Bool) -> some View {
        let own = Popout(content: content, anchor: onToolbar ? .toolbar : .address)
        let button = Button(title, systemImage: symbol, action: browser.haptics.action { popout = own })
        if onToolbar {
            button
                .help(title)
                .popover(item: presents { $0 == own }, content: popoutContent)
                .onDisappear { if popout == own { popout = nil } }
        } else {
            button
        }
    }

    private var addressPill: some View {
        AddressField(tab: tab, isEditing: $isEditing, typed: $typed, refill: $refill,
                     handoffInset: $handoffInset, safeBottom: safeBottom, profileSettings: { openSettings(.profiles) },
                     showPageZoom: { popout = Popout(content: .pageZoom, anchor: .address) }) {
            pageMenu(iconStyle: .tint).background {
                if onStartPage { Circle().fill(theme.tint.opacity(0.12)).padding(2) }
            }
        }
        .id(tab.id)
        .popover(item: presents { $0.anchor == .address }, content: popoutContent)
        .onChange(of: tab.isReader) { if !tab.isReader, popout?.content == .reader { popout = nil } }
        // The zoom belongs to one site. Its own pages can rewrite their address as they are resized.
        .onChange(of: BrowserStore.siteHost(tab.url?.host)) { if popout?.content == .pageZoom { popout = nil } }
        .onChange(of: tab.id) { popout = nil; handoffInset = nil }
        // Pulling the address toward the middle of the screen spreads the tabs out.
        .simultaneousGesture(DragGesture(minimumDistance: 20).onEnded { drag in
            let pull = addressAtTop ? drag.translation.height : -drag.translation.height
            if !isEditing, pull > 40, pull > 2 * abs(drag.translation.width) { showTabs() }
        })
    }

    private func buttonPill(_ buttons: ToolbarButton.Layout, resting pill: CGRect, onRight: Bool) -> some View {
        VStack(spacing: 0) {
            Group {
                ForEach(buttons.shown) { pillButton($0) }
                ForEach(buttons.inline) { contextualButton($0, onToolbar: true) }
                if buttons.hasMenu { moreButtons(buttons) }
            }
                // Without a handle, each button offers VoiceOver what the handle would: the pill's moves.
                .accessibilityActions { if !hasHandle { moveActions } }
        }
        // The pill follows the finger, so the drag is measured against the screen.
        .simultaneousGesture(DragGesture(minimumDistance: 10, coordinateSpace: .global)
            .updating($drag) { value, state, _ in state = value.translation }
            .onEnded { value in
                guard !customizing else { return }
                let move = value.translation
                let outward = onRight ? move.width : -move.width
                // A swipe off the pill's own edge sends the toolbars away.
                if outward > 30, outward > abs(move.height) {
                    tab.controls = .away
                    return
                }
                putDown(buttonsAt: CGPoint(x: pill.midX + move.width, y: pill.midY + move.height))
            })
    }

    /// The pill, or the nub that stands for it while the toolbars hide, takes the place it is put down in as
    /// its own: the nearer side, at that height. Controls moved aside go back to their own place as they are
    /// put down, so the height is read against the address as it rests there.
    private func putDown(buttonsAt point: CGPoint) {
        let home = placement(aside: false)
        let rest = BrowserLayout.pillRest(droppedAt: point, pane: size, address: home.controls.address,
                                          buttons: home.buttons.slots(forward: tab.canGoForward), handle: hasHandle)
        withAnimation(motion) {
            tab.controlsAside = false
            if pinnedRight == nil { storedRight = rest.onRight }
            fraction = rest.fraction
        }
    }

    /// What VoiceOver can do to the buttons' place from a control with no handle to adjust.
    @ViewBuilder private var moveActions: some View {
        Button("Move to the other edge") { if pinnedRight == nil { storedRight.toggle() } }
        Button("Move up") { fraction = max(fraction - 0.1, 0) }
        Button("Move down") { fraction = min(fraction + 0.1, 1) }
        Button(asideTitle) { tab.controlsAside.toggle() }
    }

    /// The buttons in a row along the bottom edge, or on the top one in Classic Browser. It has no handle; a swipe
    /// off that edge sends the toolbars away.
    private func buttonBar(_ buttons: [ToolbarButton], in frame: CGRect, band: CGFloat) -> some View {
        let outward: CGFloat = frame.midY < size.height / 2 ? -1 : 1
        return HStack(spacing: 0) {
            ForEach(buttons.filter { $0 != .handle }) { pillButton($0) }
        }
        .simultaneousGesture(DragGesture(minimumDistance: 20).onEnded { drag in
            let pull = outward * drag.translation.height
            if pull > 30, pull > abs(drag.translation.width) { tab.controls = .away }
        })
        .foregroundStyle(toolbarColor)
        .buttonStyle(BrowserIconButtonStyle(symbolSize: 20))
        .frame(width: frame.width, height: frame.height)
        .clipShape(Capsule())
        .floatingBrowserControl()
        .geometryGroup()
        .position(x: frame.midX, y: frame.midY + band)
        .transition(.offset(y: outward * 90).combined(with: .opacity))
    }

    private func customize() {
        guard !customizing, showsNotices else { return }
        withAnimation(motion) { customizing = true }
        browser.haptics.play(.open)
    }

    // Navigation and lifecycle changes only clean up. An explicit exit confirms the user's action.
    private func confirmCustomization() {
        guard customizing else { return }
        finishCustomizing()
        browser.haptics.play(.close)
    }

    private func finishCustomizing() {
        guard customizing else { return }
        withAnimation(motion) { customizing = false }
    }

    private var handle: some View {
        Capsule().fill(.tertiary)
            .frame(width: 30, height: 7)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
            // A tap sends the toolbars away, for a page that does not scroll.
            .onTapGesture { if !customizing { tab.controls = .away } }
            .toolbarHold(customize)
            .help("Tap to hide the toolbars. Drag to move the buttons. Hold to customize.")
            .accessibilityElement()
            .accessibilityLabel("Move buttons")
            .accessibilityHint("Hides the toolbars. Swipe up or down to move the buttons along the edge.")
            .accessibilityAction { tab.controls = .away }
            .accessibilityValue(handleValue)
            .accessibilityAdjustableAction { direction in
                fraction = min(max(fraction + (direction == .increment ? -0.1 : 0.1), 0), 1)
            }
            .accessibilityAction(named: "Move to the other edge") { if pinnedRight == nil { storedRight.toggle() } }
            .accessibilityAction(named: asideTitle) {
                tab.controlsAside.toggle()
            }
    }

    /// Where the handle's buttons stand, as VoiceOver reads it.
    private var handleValue: String {
        let edge = (placement.controls.onRight ? "Right edge" : "Left edge")
        let height = fraction.formatted(.percent.precision(.fractionLength(0))) + " down"
        return [edge, height, tab.controlsAside ? "Moved aside" : nil].compactMap { $0 }.joined(separator: ", ")
    }

    @ViewBuilder private func contextualButton(_ action: ContextualButton, onToolbar: Bool) -> some View {
        switch action {
        case .hideReader, .putBack, .showOriginal:
            if let toggle = action.replacedButton {
                Button(action.title, systemImage: action.symbol, action: toolbarAction(toggle))
                    .help(action.title)
            }
        case .readerAppearance:
            popoutButton(.reader, title: action.title, symbol: action.symbol, onToolbar: onToolbar)
        case .pauseResume:
            if speech.paused {
                Button("Resume Listening", systemImage: "play") { speech.resume(haptics: browser.haptics) }
                    .help("Resume Listening")
            } else {
                Button("Pause Listening", systemImage: action.symbol) { speech.pause(haptics: browser.haptics) }
                    .help("Pause Listening")
            }
        case .stopListening:
            Button(action.title, systemImage: action.symbol) { speech.stop(haptics: browser.haptics) }
                .help(action.title)
        }
    }

    private func moreButtons(_ layout: ToolbarButton.Layout) -> some View {
        Menu("More Toolbar Buttons", systemImage: "ellipsis.circle") {
            ForEach(layout.inMore) { contextualButton($0, onToolbar: false) }
            ForEach(layout.left) { item in
                switch item {
                case .profiles:
                    ProfileMenu(menuSettings: { openSettings(.profiles) })
                case .pageMenu:
                    Menu(item.title, systemImage: item.symbol) { pageMenuItems }
                case .pageZoom:
                    pageZoomButton(onToolbar: false)
                case .tabs:
                    Button(item.title, systemImage: item.symbol,
                           action: browser.haptics.toolbarAction(.tabs, perform: showTabs))
                default:
                    pillButton(item)
                }
            }
        }
        .menuOrder(.fixed)
        .help("More Toolbar Buttons")
    }

    @ViewBuilder private func pillButton(_ button: ToolbarButton) -> some View {
        switch button {
        case .handle:
            handle
        case .backForward:
            historyButton(backwards: true)
            if tab.canGoForward {
                historyButton(backwards: false)
            }
        case .share:
            SharePageButton(tab: tab).help(button.title)
        case .tabs:
            let count = String(browser.siblings(of: tab).count)
            Button(action: browser.haptics.toolbarAction(.tabs, perform: showTabs)) {
                ToolbarButton.tabCount(count)
            }
                .accessibilityLabel("Tabs")
                .accessibilityValue(count)
                .dropDestination(for: URL.self) { urls, _ in
                    guard urls.count == 1, let url = urls.first, BrowserEntry.web(url) else { return false }
                    browser.newTab(isPrivate: tab.isPrivate, url: url)
                    return true
                }
                .dropDestination(for: String.self) { items, _ in
                    guard let value = items.first, let id = UUID(uuidString: value) else { return false }
                    return browser.reorder(id, onto: tab.id)
                }
                .help(button.title)
        case .profiles:
            ProfileMenu(quickSettings: { openSettings(.profiles) })
        case .pageMenu:
            pageMenu(iconStyle: toolbarColor)
        case .pageZoom:
            pageZoomButton(onToolbar: true)
        // Still here while the page is read, as when Pause and Resume is off: another tap must not start over.
        case .listen where speech.tabID == tab.id:
            contextualButton(.pauseResume, onToolbar: true)
        default:
            Button(button == .reload && tab.isLoading ? "Stop loading" : button.title,
                   systemImage: button == .reload && tab.isLoading ? "xmark" : button.symbol,
                   action: toolbarAction(button))
                .disabled(!canPerform(button))
                .help(button.title)
        }
    }

    private func canPerform(_ button: ToolbarButton) -> Bool {
        switch button {
        case .fullPageScreenshot: tab.canCaptureScreenshot
        case .printPage: tab.canOutputPage && UIPrintInteractionController.isPrintingAvailable
        case .exportPDF, .markup, .listen: tab.canOutputPage
        default: !button.needsPage || tab.url != nil
        }
    }

    private func pageZoomButton(onToolbar: Bool) -> some View {
        let button = ToolbarButton.pageZoom
        return popoutButton(.pageZoom, title: button.title, symbol: button.symbol, onToolbar: onToolbar)
            .disabled(tab.url == nil)
    }

    private func historyButton(backwards: Bool) -> some View {
        let title = backwards ? "Back" : "Forward"
        return Button(title, systemImage: backwards ? "chevron.backward" : "chevron.forward") {
            if backwards { browser.goBack(from: tab) } else { browser.perform(.forward, in: tab) }
        }
        .disabled(backwards ? !browser.canGoBack(tab) : !tab.canGoForward)
        .help(title)
        .contextMenu { historyMenu(backwards: backwards) }
    }

    private func historyMenu(backwards: Bool) -> some View {
        let entries = tab.navigationHistory(backwards: backwards)
        return ForEach(entries.indices, id: \.self) { index in
            let item = entries[index]
            Button(tab.historyTitle(item)) { tab.go(to: item) }
        }
    }

    private func toolbarAction(_ button: ToolbarButton) -> () -> Void {
        browser.haptics.toolbarAction(button) { perform(button) }
    }

    private func perform(_ button: ToolbarButton) {
        switch button {
        case .search: browser.perform(.focusAddress, in: tab)
        case .bookmarks: showSheet(.bookmarks, tab)
        case .history: showSheet(.history, tab)
        case .newTab: browser.newTab(isPrivate: tab.isPrivate)
        case .newPrivateTab: browser.newTab(isPrivate: true)
        case .closeTab: browser.close(tab)
        case .reload: browser.perform(.reload, in: tab)
        case .reader: tab.toggleReader(haptics: browser.haptics)
        case .find: browser.perform(.find, in: tab)
        case .addBookmark: browser.toggleBookmark(for: tab)
        case .addReadingList: browser.toggleReadingList(for: tab)
        case .copyLink: UIPasteboard.general.url = tab.shareableURL
        case .translate: tab.toggleTranslation()
        case .darkPage: tab.toggleDarkPage()
        case .desktopSite: tab.toggleDesktopSite()
        case .contentBlockers: browser.toggleShields(for: tab)
        case .hideToolbars: tab.controls = .away
        case .settings: openSettings(nil)
        case .favorites: showSheet(.favorites, tab)
        case .downloads: showSheet(.downloads, tab)
        case .siteSettings: showSheet(.shields, tab)
        case .moveAside: tab.controlsAside.toggle()
        case .fullPageScreenshot: Task { await tab.shareScreenshot(haptics: browser.haptics) }
        case .printPage: tab.printPage()
        case .exportPDF, .markup: Task { await tab.exportPDF(markup: button == .markup) }
        case .listen: Task { await speech.play(tab, haptics: browser.haptics) }
        case .feedback:
            browser.profile.acknowledgeFeedbackTip()
            showSheet(.feedback, tab)
        case .backForward, .handle, .share, .tabs, .pageMenu, .profiles, .pageZoom: break
        }
    }

    private func pageMenu(iconStyle: some ShapeStyle) -> some View {
        browserMenu("Xenon menu", isPrivate: tab.isPrivate, iconStyle: iconStyle) { pageMenuItems }
    }

    @ViewBuilder private var pageMenuItems: some View {
        let hidden = PageMenuItem.hidden(hiddenMenuItems)
        // Everyday items stand at the top level; the rest of a section waits in its submenu.
        ForEach(PageMenuItem.sections, id: \.self) { section in
            let shown = section.shown(hiding: hidden)
            Section {
                if section.inOneRow {
                    // The browser's own items share one row with Settings, so a phone shows them all.
                    ControlGroup {
                        browserShortcuts(haptics: browser.haptics, openSettings: { openSettings(nil) }) {
                            ForEach(shown.items) { menuItem($0) }
                        }
                    }
                } else {
                    ForEach(shown.items) { menuItem($0) }
                    if let title = section.moreTitle, shown.more.contains(where: offers) {
                        Menu(title, systemImage: section.moreSymbol) {
                            ForEach(shown.more) { menuItem($0) }
                        }
                    }
                }
            }
        }
    }

    /// Whether the menu has an entry for the item in this tab: one about the page waits for a page.
    private func offers(_ item: PageMenuItem) -> Bool {
        switch item {
        case .bookmarks, .history, .readingListOpen, .favorites, .downloads, .hideToolbar, .tabActions, .moveAside:
            true
        case .fullPageScreenshot: tab.canCaptureScreenshot
        case .kagiTranslate, .kagiSummary: tab.url != nil && browser.preferences.searchEngine == .kagi
        default: tab.url != nil
        }
    }

    /// One page menu entry. Entries about the page show only while one is loaded.
    @ViewBuilder private func menuItem(_ item: PageMenuItem) -> some View {
        switch (item, tab.url) {
        case (.bookmarks, _):
            Button(item.title, systemImage: item.symbol, action: toolbarAction(.bookmarks))
        case (.history, _):
            Button(item.title, systemImage: item.symbol, action: toolbarAction(.history))
        case (.readingListOpen, _):
            Button(item.title, systemImage: item.symbol, action: browser.haptics.action { showSheet(.reading, tab) })
        case (.favorites, _):
            Button(item.title, systemImage: item.symbol, action: toolbarAction(.favorites))
        case (.downloads, _):
            Button(item.title, systemImage: item.symbol, action: toolbarAction(.downloads))
        case (.shields, .some):
            Button(item.title, systemImage: item.symbol, action: toolbarAction(.siteSettings))
        case (.report, .some):
            Button(item.title, systemImage: item.symbol, action: openPageFeedback)
        case (.hideToolbar, _):
            Button(item.title, systemImage: item.symbol, action: toolbarAction(.hideToolbars))
        case (.moveAside, _):
            Button(asideTitle, systemImage: item.symbol, action: toolbarAction(.moveAside))
        case (.tabActions, _):
            Menu(item.title, systemImage: item.symbol) {
                Button("New Tab", systemImage: "plus") { browser.newTab() }.keyboardShortcut("t")
                Button("New Private Tab", systemImage: "hand.raised") { browser.newTab(isPrivate: true) }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                if supportsMultipleWindows {
                    Button("New Window", systemImage: "plus.rectangle.on.rectangle") {
                        openWindow(id: XenonApp.windowID)
                    }
                }
                Button("Close Tab", systemImage: "xmark") { browser.close(tab) }.keyboardShortcut("w")
                if !tab.isPrivate, !browser.undoTabs.isEmpty || !browser.recentlyClosed.isEmpty {
                    command(.reopenClosedTab, symbol: "arrow.uturn.backward")
                }
                if browser.siblings(of: tab).count > 1 {
                    command(.nextTab, symbol: "chevron.forward.square")
                    command(.previousTab, symbol: "chevron.backward.square")
                }
                if supportsSplit {
                    Button(browser.splitTab == nil ? "Open Split View" : "Close Split View",
                           systemImage: "rectangle.split.2x1", action: browser.toggleSplitView)
                }
                if tab.url != nil {
                    Button("Copy Link", systemImage: "link") { UIPasteboard.general.url = tab.shareableURL }
                }
                if tab.canGoForward { command(.forward, symbol: "chevron.forward") }
            }
        case (.reader, .some):
            if tab.isReader {
                contextualButton(.readerAppearance, onToolbar: false)
                contextualButton(.hideReader, onToolbar: false)
            } else {
                Button("Show Reader", systemImage: item.symbol, action: toolbarAction(.reader))
            }
        case (.listen, .some):
            if speech.tabID == tab.id {
                contextualButton(.pauseResume, onToolbar: false)
                contextualButton(.stopListening, onToolbar: false)
            } else {
                Button(item.title, systemImage: item.symbol, action: toolbarAction(.listen))
            }
        case (.share, .some):
            SharePageButton(tab: tab)
        case (.printPage, .some):
            if UIPrintInteractionController.isPrintingAvailable {
                Button(item.title, systemImage: item.symbol, action: toolbarAction(.printPage))
            }
        case (.fullPageScreenshot, .some):
            if offers(item) {
                Button(item.title, systemImage: item.symbol, action: toolbarAction(.fullPageScreenshot))
            }
        case (.exportPDF, .some):
            Button(item.title, systemImage: item.symbol, action: toolbarAction(.exportPDF))
        case (.markup, .some):
            Button(item.title, systemImage: item.symbol, action: toolbarAction(.markup))
        case (.favorite, let url?):
            toggle(browser.isFavorite(url), add: item.title, remove: "Remove from Favorites", symbol: item.symbol) {
                browser.toggleFavorite(for: tab)
            }
        case (.bookmark, let url?):
            toggle(browser.isBookmarked(url), add: item.title, remove: "Remove Bookmark", symbol: item.symbol) {
                browser.toggleBookmark(for: tab)
            }
        case (.readingList, let url?):
            toggle(browser.isInReadingList(url), add: item.title, remove: "Remove from Reading List",
                   symbol: item.symbol) { browser.toggleReadingList(for: tab) }
        case (.find, .some):
            command(.find, title: item.title, symbol: item.symbol)
        case (.zoom, .some):
            Picker(selection: Binding { tab.effectiveZoom } set: { tab.zoom = $0 }) {
                ForEach(BrowserTab.zoomSteps, id: \.self) { Text($0.formatted(.percent)).tag($0) }
            } label: {
                Label(item.title, systemImage: item.symbol)
            }
            .pickerStyle(.menu)
        case (.translate, .some):
            let language = BrowserTab.translationTarget(translateInto)
            let code = language.languageCode?.identifier ?? "en"
            let name = Locale.current.localizedString(forLanguageCode: code) ?? code
            let title = switch tab.translation {
            case .translating: "Cancel Translation"
            case .translated: ContextualButton.showOriginal.title
            case .failed: "Retry Translation"
            case .original: "Translate to " + name
            }
            Button(title, systemImage: item.symbol, action: tab.toggleTranslation)
        // Kagi's page tools open beside the page, in the same kind of tab, while Kagi is the search engine.
        case (.kagiTranslate, let url?), (.kagiSummary, let url?):
            if browser.preferences.searchEngine == .kagi,
               let tool = item == .kagiSummary ? Kagi.summary(of: url) : Kagi.translation(of: url) {
                Button(item.title, systemImage: item.symbol) { browser.newTab(isPrivate: tab.isPrivate, url: tool) }
            }
        case (.darkPage, .some):
            Button(tab.isDarkPage ? "Turn Off Dark Page" : "Turn On Dark Page", systemImage: item.symbol,
                   action: tab.toggleDarkPage)
        case (.contentBlockers, let url?):
            let blocking = browser.shieldsAreEnabled(for: url)
            Button(blocking ? "Turn Off Content Blockers" : "Turn On Content Blockers",
                   systemImage: blocking ? "shield.slash" : "shield") { browser.toggleShields(for: tab) }
        case (.connection, .some):
            Button(tab.connection.title, systemImage: tab.connection.symbol) { tab.showsConnection = true }
        case (.desktopSite, .some):
            Button(tab.isDesktopSite ? "Request Mobile Website" : item.title, systemImage: item.symbol,
                   action: tab.toggleDesktopSite)
        default:
            EmptyView()
        }
    }

    /// A menu item that runs a command a hardware keyboard also has, by the same code.
    private func command(_ command: BrowserCommand, title: String? = nil, symbol: String) -> some View {
        Button(title ?? command.title, systemImage: symbol) { browser.perform(command, in: tab) }
    }

    /// A menu item that adds the page to a list, or removes it once it is there.
    private func toggle(_ isOn: Bool, add: String, remove: String, symbol: String,
                        action: @escaping () -> Void) -> some View {
        Button(isOn ? remove : add, systemImage: isOn ? symbol + ".slash" : symbol, action: action)
    }
}

private struct SharePageButton: View {
    @EnvironmentObject private var browser: BrowserStore
    @ObservedObject var tab: BrowserTab

    var body: some View {
        if browser.defaultBrowser.eligible, tab.continuationURL != nil {
            Button("Share", systemImage: "square.and.arrow.up", action: tab.shareWebPage)
        } else {
            // A failed or still loading page can share its address without a rendered document.
            ShareLink(item: tab.shareableURL ?? URL(filePath: "/")) {
                Label("Share", systemImage: "square.and.arrow.up")
            }
            .disabled(tab.url == nil)
        }
    }
}

struct AddressField<Leading: View>: View {
    @Environment(\.addressProfile) private var addressProfile
    @Environment(\.tabOverviewPresented) private var overview
    @Environment(\.layoutDirection) private var direction
    @Environment(\.browserAnimation) private var motion
    @EnvironmentObject private var browser: BrowserStore
    @ObservedObject var tab: BrowserTab
    @Binding var isEditing: Bool
    /// What the user typed, without an ending Xenon filled in.
    @Binding var typed: String
    /// A suggestion to show in place of what was typed; taken, then cleared.
    @Binding var refill: String?
    @Binding var handoffInset: CGFloat?
    let safeBottom: CGFloat
    let profileSettings: () -> Void
    let showPageZoom: () -> Void
    @ViewBuilder let leading: () -> Leading
    @FocusState private var isFocused: Bool
    @State private var text = ""
    @State private var selection: TextSelection?
    /// The text as Xenon last set it, so its own changes are not read as typing.
    @State private var filled: String?
    @State private var completionURL: URL?
    @AppStorage(ToolbarOptions.fillInKey) private var fillIn = true
    @AppStorage(ToolbarOptions.standardKeyboardKey) private var standardKeyboard = false

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 0) {
                if !isEditing {
                    leading()
                        .labelStyle(.iconOnly)
                        .buttonStyle(BrowserIconButtonStyle())
                        .frame(width: 44)
                    if let addressProfile {
                        ProfileMenu(quickSettings: profileSettings, addressIcon: addressProfile)
                    }
                } else {
                    Image(systemName: tab.isPrivate ? "hand.raised.fill" : "magnifyingglass")
                        .font(.subheadline)
                        .foregroundStyle(tab.isPrivate ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                        .frame(width: tab.isPrivate ? 34 : 40)
                        .accessibilityHidden(true)
                }
                editor.padding(.vertical, isEditing ? 6 : 0)
                if !isEditing {
                    if let url = tab.continuationURL {
                        connectionControl.draggable(url)
                    } else { connectionControl }
                }
                // The trailing slot keeps its width, so the domain stays centred in the pill.
                Group {
                    if isEditing && !text.isEmpty {
                        BrowserControl(dismissing: "Clear address", symbol: "xmark.circle.fill") { text = "" }
                    } else if !isEditing && tab.url != nil {
                        BrowserControl(title: tab.isLoading ? "Stop loading" : "Reload",
                                       symbol: tab.isLoading ? "xmark" : "arrow.clockwise", feedback: .silent, action: tab.reloadOrStop)
                    }
                }
                .frame(width: 44)
            }
            .padding(.horizontal, 2)
            .frame(minHeight: BrowserLayout.addressHeight)
            .background {
                if onStartPage { outline.fill(theme.panel.opacity(0.72)) }
            }
            .floatingBrowserControl(in: outline)
            .geometryGroup()
            if isEditing {
                BrowserControl(dismissing: "Cancel") {
                    isEditing = false
                    isFocused = false
                }
                .floatingBrowserControl()
            }
        }
        // The pill's buttons fade in and out with the keyboard.
        .animation(motion, value: isEditing)
        // A sideways swipe moves between tabs, and past the last one opens a new tab.
        .simultaneousGesture(DragGesture(minimumDistance: 20).onEnded { drag in
            let offset = drag.translation
            let tabs = browser.siblings(of: tab)
            guard !isEditing, browser.selectedTabID == tab.id,
                  abs(offset.width) >= 50, abs(offset.width) > 2 * abs(offset.height),
                  let index = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
            let movesBack = (offset.width > 0) == (direction == .leftToRight)
            let adjacent = index + (movesBack ? -1 : 1)
            if tabs.indices.contains(adjacent) {
                browser.select(tabs[adjacent])
            } else if adjacent == tabs.count {
                browser.newTab(isPrivate: tab.isPrivate)
            }
        })
        .onChange(of: displayedAddress, initial: true) { _, value in
            if !isEditing { text = value }
        }
        .onChange(of: refill) { _, wanted in
            guard let wanted else { return }
            refill = nil
            completionURL = nil
            // It counts as typed, so no ending is filled in and selected after it.
            typed = wanted
            text = wanted
            selection = TextSelection(insertionPoint: wanted.endIndex)
        }
        // Let the expanding page reach the window before the keyboard changes its geometry.
        .onChange(of: tab.wantsAddressFocus && overview != nil, initial: true) { _, wanted in
            guard wanted else { return }
            tab.wantsAddressFocus = false
            Task { @MainActor in isFocused = true }
        }
        .onChange(of: isEditing) { _, editing in
            handoffInset = nil
            tab.editingAddress = editing
            if !editing { isFocused = false }
            if editing { tab.controls = .shown }
            browser.endSuggestions(in: tab)
            completionURL = nil
            typed = ""
            text = editing ? tab.editableAddress : displayedAddress
            filled = text
            // Select the initial address once, in the same update as the text. A later
            // tap belongs to the editor, even if the user hasn't typed anything yet.
            selection = editing && !text.isEmpty ? TextSelection(range: text.startIndex..<text.endIndex) : nil
        }
        // Dragging the system Split View divider hides the keyboard and briefly
        // takes focus before the resize begins. Keep the same edit when iOS
        // returns focus, including the typed prefix and selected completion.
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { note in
            if isFocused, isEditing,
               note.userInfo?[UIResponder.keyboardIsLocalUserInfoKey] as? Bool == false,
               note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect == .zero {
                handoffInset = safeBottom
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in
            handoffInset = nil
        }
        .onChange(of: isFocused) { _, focused in
            if !focused && handoffInset != nil { return }
            if isEditing != focused { isEditing = focused }
        }
    }

    private var outline: RoundedRectangle { RoundedRectangle(cornerRadius: BrowserLayout.addressHeight / 2) }

    private func edited(_ new: String) -> Bool {
        guard isEditing, new != filled else { return false }
        let typedForward = new.count > typed.count && new.hasPrefix(typed)
        typed = new
        filled = nil
        completionURL = nil
        return typedForward && fillIn && new.count >= 2
    }

    @Environment(\.browserTheme) private var theme

    private var onStartPage: Bool { tab.url == nil }

    private var editor: some View {
        FillingField(text: $text, filled: $filled, selection: $selection, editing: isEditing,
                     startPrompt: onStartPage, edited: edited, submit: submit) { prefix in
            guard isFocused, isEditing, typed == prefix, fillIn else { return nil }
            let work = browser.suggestions(for: prefix, in: tab)
            let result = await work.value
            guard !Task.isCancelled, !work.isCancelled, isEditing, isFocused, typed == prefix,
                  let match = result.completion else { return nil }
            completionURL = match.url
            return match.text
        }
        .accessibilityLabel(tab.isPrivate ? "Address, Private Browsing" : "Address")
        .font(isEditing ? .subheadline : .subheadline.weight(.medium))
        .multilineTextAlignment(isEditing ? .leading : .center)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .keyboardType(standardKeyboard ? .default : .webSearch)
        .submitLabel(.go)
        .focused($isFocused)
        .onSubmit(submit)
        .contextMenu {
            if !isEditing {
                if let url = tab.shareableURL {
                    Button("Copy URL", systemImage: "doc.on.doc") { UIPasteboard.general.url = url }
                    SharePageButton(tab: tab)
                }
                Button("Paste and Go", systemImage: "arrow.up.forward") {
                    if let pasted = pastedAddress { browser.navigate(pasted, in: tab) }
                }
                Button("Paste and Search", systemImage: "magnifyingglass") {
                    if let pasted = pastedAddress { browser.search(pasted, in: tab) }
                }
            }
        }
    }

    private func submit() {
        guard isEditing, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if text == filled, let completionURL { tab.load(completionURL) }
        else { browser.navigate(text, in: tab) }
        isEditing = false
        isFocused = false
    }

    private var pastedAddress: String? {
        let pasteboard = UIPasteboard.general
        return pasteboard.string ?? pasteboard.url?.absoluteString
    }

    private var connectionControl: some View {
        let connection = tab.connection
        return BrowserControl(title: connection.title, symbol: connection.symbol) { tab.showsConnection = true }
            .foregroundStyle(onStartPage ? theme.tint : Color.primary)
            .popover(isPresented: $tab.showsConnection) {
                ConnectionPanel(tab: tab, showPageZoom: showPageZoom)
                    .frame(idealWidth: 380, idealHeight: 680)
                    .browserPalette(theme)
                    .presentationDetents([.medium, .large])
                    .presentationCompactAdaptation(.sheet)
            }
    }

    private var displayedAddress: String {
        tab.displayHost ?? ""
    }
}

extension Binding where Value == String {
    // A vertical field can deliver Return as a replacement anywhere in the text,
    // including over a selected completion. Submit the address before that edit.
    @MainActor func submittingAddress(selection: TextSelection?, _ submit: @escaping () -> Void) -> Self {
        Binding { wrappedValue } set: { value in
            guard let newline = value.firstIndex(where: \.isNewline) else {
                wrappedValue = value
                return
            }
            // A paste may have the same prefix and suffix as the old query.
            // Only submit when the entire edit is a single Return.
            var previous = wrappedValue
            var proposed = value
            if case .selection(let range) = selection?.indices, !range.isEmpty,
               range.upperBound <= previous.endIndex {
                previous.replaceSubrange(range, with: "\n")
            } else {
                proposed.remove(at: newline)
            }
            if proposed == previous {
                submit()
            } else {
                // Pasted lines form a single query. Keeping the field free of
                // embedded breaks lets the next Return submit from any line.
                wrappedValue = String(value.map { $0.isNewline ? " " : $0 })
            }
        }
    }
}

/// The address text field with a filled-in ending kept selected, so typing on replaces it.
private struct FillingField: View {
    @Environment(\.browserTheme) private var theme
    @Binding var text: String
    @Binding var filled: String?
    @Binding var selection: TextSelection?
    let editing: Bool
    let startPrompt: Bool
    let edited: (String) -> Bool
    let submit: () -> Void
    let completion: (String) async -> String?
    @State private var prefix: String?

    var body: some View {
        let prompt = Text("Search or enter website"), ink = theme.ink.opacity(0.72)
        // At rest plain text stands in for the field's own, which UIKit moves out of the safe area: in the status
        // band that left the pill empty. A host too long for the band keeps its end, which names the site.
        // While editing it only sizes the field to the current width, as the native editor can keep the narrow
        // display's line count after unfolding.
        (!text.isEmpty ? Text(verbatim: text) : editing ? Text(verbatim: " ") : prompt)
            .foregroundStyle(text.isEmpty ? ink : .primary)
            .minimumScaleFactor(editing ? 1 : 0.75)
            .truncationMode(text.isEmpty ? .tail : .head)
            .opacity(editing ? 0 : 1)
            .accessibilityHidden(true)
            .frame(maxWidth: .infinity)
            .overlay {
                TextField("Search or enter website", text: $text.submittingAddress(selection: selection, submit),
                          selection: $selection.valid(in: text),
                          prompt: startPrompt ? prompt.foregroundColor(editing ? ink : .clear) : nil,
                          axis: .vertical)
                    .foregroundStyle(editing ? Color.primary : .clear)
            }
            .lineLimit(1...(editing ? 4 : 1))
            .onChange(of: text) { _, new in
                guard text == new else { return }
                prefix = edited(new) ? new : nil
            }
            // Update results on every edit, but never select a generated suffix in the middle
            // of a burst of keystrokes. The next edit cancels the previous completion.
            .task(id: prefix) {
                guard let prefix else { return }
                do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
                guard !Task.isCancelled, text == prefix,
                      let whole = await completion(prefix), !Task.isCancelled, text == prefix,
                      case .selection(let range) = selection?.indices,
                      range.isEmpty, range.lowerBound == text.endIndex else { return }
                filled = whole
                text = whole
                selection = TextSelection(range: whole.index(whole.startIndex, offsetBy: prefix.count)..<whole.endIndex)
            }
    }
}

/// Answers the page menu's Translate with a system translation session.
private struct PageTranslation: ViewModifier {
    @ObservedObject var tab: BrowserTab
    /// The stored target language; empty follows the device.
    let into: String
    @State private var configuration: TranslationSession.Configuration?

    func body(content: Content) -> some View {
        #if DEBUG && targetEnvironment(simulator)
        if UserDefaults.standard.bool(forKey: BrowserTab.simulatedTranslationKey) {
            content.task(id: tab.translation.request) {
                guard let request = tab.translation.request else { return }
                await tab.simulateTranslation(request: request)
            }
        } else {
            system(content)
        }
        #else
        system(content)
        #endif
    }

    private func system(_ content: Content) -> some View {
        content
            // The session lasts as long as the page is shown translated, for the text the page adds, and
            // starts over for another tab that is shown translated.
            .onChange(of: tab.translation.request, initial: true) {
                if tab.translation.request == nil {
                    configuration = nil
                } else if configuration == nil {
                    configuration = TranslationSession.Configuration(target: BrowserTab.translationTarget(into))
                } else {
                    configuration?.invalidate()
                }
            }
            .translationTask(configuration) { [request = tab.translation.request] session in
                guard let request else { return }
                await tab.translate(with: session, request: request)
            }
    }
}
