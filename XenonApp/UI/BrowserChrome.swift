import SwiftUI
import WebKit
import XenonCore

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
            hidden = button.settingVisibility(show, hidden: hidden)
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

    @Environment(\.supportsMultipleWindows) private var supportsMultipleWindows

    func canHideStatusBar(in layout: ToolbarLayout, style: BrowserStyle) -> Bool {
        supportsMultipleWindows && layout == .wide && style == .xenon
    }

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
}

extension BrowserTab {
    /// Reload, or Stop while the page loads, for the toolbar and the address field.
    var reloadControl: (title: String, symbol: String, action: () -> Void) {
        isLoading ? ("Stop loading", "xmark", reloadOrStop)
            : (ToolbarButton.reload.title, ToolbarButton.reload.symbol, reloadOrStop)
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
    let addressEdge: VerticalEdge
    let insets: EdgeInsets
    let editingAddress: Bool
    /// Suggestions, or the start page that stands in while the address is typed in, hide the whole page.
    let coversPage: Bool
    let editingToolbar: Bool
    let offersFeedbackIntro: Bool

    init(_ controls: BrowserLayout.Controls, in size: CGSize, hasButtons: Bool, direction: LayoutDirection,
         editingAddress: Bool, coversPage: Bool, editingToolbar: Bool, offersFeedbackIntro: Bool) {
        self.editingToolbar = editingToolbar
        self.editingAddress = editingAddress
        self.coversPage = coversPage
        self.offersFeedbackIntro = offersFeedbackIntro
        addressEdge = controls.addressAtTop ? .top : .bottom
        let top = controls.addressAtTop && controls.address.minY >= 0 ? controls.address.maxY : 0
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
    @Environment(BrowserStore.self) private var browser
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
    @Environment(\.browserWindow) private var window
    let page: CGRect
    let chrome: CGRect
    let margins: EdgeInsets
    let railTop: CGFloat
    @Binding var storedRight: Bool
    private var size: CGSize { chrome.size }
    let lane: CGRect?
    let addressAtTop: Bool
    /// The Browser Layout of the display the window is on.
    let style: BrowserStyle
    var bleed = EdgeInsets()
    private var safeBottom: CGFloat { bleed.bottom }
    let hasKeyboard: Bool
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
    @AppStorage(ToolbarOptions.bottomKey) private var atBottom = false
    private var contextual = ContextualButtonPreferences()
    @AppStorage(ToolbarOptions.besideKey) private var beside = true
    @AppStorage(ToolbarOptions.startPageKey) private var startPageWhenTapped = false
    @AppStorage("xenon.pill.fraction") private var fraction = 1.0
    private var toolbarButtons = ToolbarButtonPreferences()
    @AppStorage(PageMenuItem.key) private var hiddenMenuItems = ""
    @AppStorage(BrowserTab.translateIntoKey) private var translateInto = ""
    /// The language the page menu names. Until the system has listed its languages, the choice or the
    /// device's first. Each page asks again, because the list grows after the device starts.
    @State private var translationTarget: Locale.Language?
    @GestureState private var drag: CGSize?
    @State private var isEditing = false
    @State private var editorHeight = BrowserLayout.addressHeight
    @State private var handoffInset: CGFloat?
    /// Whether the address was on screen when a page's field took the keyboard.
    @State private var holdsAddress = false
    /// What has been typed into the address since it took the keyboard.
    @State private var typed = ""
    /// A suggestion to put in the address field, to be typed on to.
    @State private var refill: String?
    /// The suggestion a hardware keyboard has moved to.
    @State private var choice = SuggestionChoice()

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
        let actions = customizing ? [] : contextual.actions(reader: tab.reader.isReader, listening: speech.tabID == tab.id,
                                                            aside: aside, translated: tab.translator.isTranslated)
        return toolbarButtons.placement(size: size, style: style, addressAtTop: addressAtTop,
                                        beside: beside, onRight: onRight, fraction: fraction, lane: lane,
                                        safeBottom: safeBottom, windowControls: windowControls, railTop: railTop,
                                        aside: aside, forward: tab.canGoForward, actions: actions)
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
              !customizing, hasKeyboard else { return false }
        return tab.loadedWebView?.isTyping == true
    }

    private func showToolbars() {
        // Either pane in this window can own the keyboard.
        if typingOnPage { tab.loadedWebView?.window?.endEditing(true) }
        tab.controls = .shown
    }

    var body: some View {
        #if DEBUG || XENON_DEV
        let _ = tab.chromeEvaluations += 1
        #endif
        let offersDesktop = browser.privacy.offersDesktop(in: tab, folds: window.folds)
        let hasPrompt = profileQuestion != nil || tab.linkPrompt != nil || tab.offeredTheme != nil || tab.formReload != nil || offersDesktop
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
        // A start page behind the field is left as it is, to be used or to show what is typed.
        let showStartPage = onStartPage || startPageWhenTapped
        let pageControls = PageControls(controls, in: size, hasButtons: buttonSlots > 0, direction: direction,
                                        editingAddress: isEditing || tab.wantsAddressFocus,
                                        coversPage: isEditing && (!typed.isEmpty || showStartPage && !onStartPage),
                                        editingToolbar: customizing,
                                        offersFeedbackIntro: !browser.profile.feedbackTipSeen && !tab.isPrivate && !hidden
                                            && buttons.shown.contains(.feedback))
        let bottom = BrowserLayout.pageBottom(
            pane: size, placement: controls, hasButtons: buttonSlots > 0, safeBottom: safeBottom,
            keyboard: hasKeyboard, previousExpanded: tab.pageBottom.expanded, controls: tab.controls,
            editing: isEditing, hidden: recall.style)
        let recallStyle = controls.hidden(recall.style, typing: typingOnPage)
        let recallTop = BrowserLayout.recallTop(placement: controls, hidden: recall.style)
        // A page behind the address while it is typed in keeps clear of the field.
        let controlsEdge = atTop ? VerticalEdge.top : .bottom
        // Keep the outside edge anchored to the top of the pane or the keyboard as lines wrap.
        let growth = isEditing ? max(0, editorHeight - address.height) : 0
        let reach = atTop ? address.maxY : editingSize.height - address.minY
        let controlsHeight = BrowserLayout.addressRoom(reach: reach) + growth + held
        ZStack {
            if isEditing {
                // The editing surface covers the page, even when the field occupies just one leaf.
                ZStack {
                    if showStartPage, !onStartPage {
                        NewTabView(tab: tab, controlsEdge: controlsEdge, controlsHeight: controlsHeight,
                                   topInset: bleed.top, sideInset: bleed.leading, paneWidth: size.width, margins: margins)
                            .environment(\.pageControls, [tab.id: pageControls])
                    } else if !showStartPage, typed.isEmpty {
                        Color.black.opacity(0.4)
                            .ignoresSafeArea()
                            .onTapGesture { isEditing = false }
                            .accessibilityHidden(true)
                    }
                    if !typed.isEmpty {
                        AddressSuggestionsPage(tab: tab, typed: $typed, choice: choice, onStartPage: showStartPage, controlsEdge: controlsEdge,
                                               controlsHeight: controlsHeight, statusLane: lane, margins: margins,
                                               fill: { refill = $0 }) { isEditing = false }
                            .id(tab.id)
                            .transition(XenonTheme.fade)
                    }
                }
                .frame(width: page.width, height: page.height)
                .offset(x: page.midX - chrome.midX, y: band / 2)
                // The full-width backdrop must not widen the stack that positions the field.
                .frame(width: size.width, height: size.height)
                .transition(XenonTheme.fade)
            }
            if hidden && recallStyle == .addressPill {
                BrowserControl.showToolbars(onRight: controls.onRight, size: recall.size,
                                            host: tab.displayHost ?? "Start Page", isPrivate: tab.isPrivate,
                                            action: browser.haptics.action { showToolbars() })
                    .frame(maxWidth: alone.width)
                    .accessibilityValue(tab.displayHost ?? "")
                    .accessibilityAction(named: asideTitle, toggleAside)
                    .help("Show toolbars")
                    .position(x: controls.recallPillCenter.x, y: controls.recallPillCenter.y + band)
                    .transition(.opacity)
            } else if hidden {
                let nub = BrowserLayout.recallNubFrame(pane: size, placement: controls, size: recall.size)
                let inward: CGFloat = controls.onRight ? -1 : 1
                let shift = drag ?? .zero
                BrowserControl.showToolbars(onRight: controls.onRight, size: nub.size, isPrivate: tab.isPrivate,
                                            action: browser.haptics.action { showToolbars() })
                // The nub follows the finger, though not off its own edge.
                .offset(x: inward * max(inward * shift.width, 0), y: controls.bar ? 0 : shift.height)
                .highPriorityGesture(DragGesture(minimumDistance: 10, coordinateSpace: .global)
                    .updating($drag) { value, state, _ in state = value.translation }
                    .onEnded { value in
                        let move = value.translation
                        let drop = CGPoint(x: nub.midX + move.width, y: nub.midY + move.height)
                        let across = (drop.x + chrome.minX > page.midX) != controls.onRight
                        let vertical = abs(move.height) >= abs(move.width)
                        if controls.bar && vertical { return }
                        if controls.bar && across {
                            withAnimation(motion) { switchEdge() }
                        } else if across || vertical {
                            putDown(buttonsAt: drop)
                        } else if inward * move.width > 24 {
                            showToolbars()
                            browser.haptics.play(.tap)
                        }
                    })
                .accessibilityValue(tab.displayHost ?? "")
                .accessibilityActions { moveActions(bar: controls.bar) }
                .help(controls.bar ? "Show toolbars. Drag across to switch edges." : "Show toolbars. Drag to move the buttons.")
                .position(x: nub.midX, y: nub.midY + band)
                .transition(.offset(x: -inward * BrowserLayout.recallTarget(for: nub.size).width).combined(with: .opacity))
            }
            // An address on screen stays in the window, unseen, while a page's field has the keyboard. UIKit forgets
            // which field an AutoFill suggestion belongs to when another text field leaves the window, and then
            // fills nothing.
            if !tucked || (typingOnPage && holdsAddress) {
                let anchor = atTop ? UnitPoint.top : .bottom
                addressPill(controls)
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
            // The pane already ends at the keyboard. Reserve the visible address and
            // horizontal toolbar before testing the card against the side rail.
            let topInset = band + (hidden ? 0 : pageControls.insets.top)
            let bottomInset = hidden ? max(0, bottom.obscured - safeBottom) : pageControls.insets.bottom
            let rail = hidden ? nil : pageControls.rail?.offsetBy(dx: 0, dy: band - topInset)
            PagePromptLayout(atBottom: atTop, toolbar: rail) {
                if !isEditing && hasPrompt {
                    PagePromptCard(tab: tab)
                        .id(tab.linkPrompt?.id)
                        .id(profileQuestion)
                        // An app icon that loads mid-slide lands inside the moving card, not at its resting place.
                        .geometryGroup()
                        .transition(.move(edge: atTop ? .bottom : .top).combined(with: .opacity))
                }
            }
            .padding(.top, topInset)
            .padding(.bottom, bottomInset)
            .animation(motion, value: profileQuestion)
            .animation(motion, value: tab.linkPrompt)
            .animation(motion, value: tab.offeredTheme)
            .animation(motion, value: tab.formReload)
            .animation(motion, value: offersDesktop)
        }
        .overlay {
            if showsNotices, !isEditing, !hasPrompt {
                // Clip the slide at the inner edge of the address, including when it sits in the status band.
                // Keep the same notice and expiry task while the toolbar animation moves it.
                // The hidden page already reserves space for the optional recall pill.
                let above = atTop && !hidden
                let topInset = above ? address.maxY + band : 0
                let bottomInset = hidden ? max(0, bottom.obscured - safeBottom) : atTop ? 0 : size.height - address.minY
                let rail = hidden ? nil : pageControls.rail?.offsetBy(dx: 0, dy: band - topInset)
                PagePromptLayout(atBottom: !above, toolbar: rail,
                                 noticeCenter: hidden ? size.width / 2 : address.midX) {
                    if let downloads = tab.downloads {
                        BrowserNotices(tab: tab, downloads: downloads, openSettings: openSettings)
                            .environment(\.noticeEdge, above ? .top : .bottom)
                    }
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
                              drag: drag ?? .zero, settings: { confirmCustomization(); openSettings(.toolbars) },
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
        .onChange(of: isEditing || typingOnPage) { _, typing in
            if typing { browser.tabManager.activatePane(tab) }
        }
        .onChange(of: typingOnPage) { _, typing in
            holdsAddress = typing && !tucked
            // Dismissing the keyboard brings back auto-hidden controls just like scrolling up.
            // A deliberate hide or Until tapped still needs the edge tab.
            if !typing, !hasKeyboard {
                tab.controls = tab.controls.scrolledUp
            }
        }
        .onChange(of: tab.id) { finishCustomizing() }
        .onChange(of: scenePhase) { if scenePhase == .background { finishCustomizing() } }
        .onChange(of: hidden || isEditing || !showsNotices || !hasHandle || controls.bar) { _, unavailable in
            if unavailable { finishCustomizing() }
        }
        .onDisappear(perform: finishCustomizing)
        .animateDragReset(drag, with: motion)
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
        .onChange(of: tab.id) { old, _ in
            // The pane outlives its tab, but an address edit ends with it. A new tab that wants the address
            // starts its own.
            if isEditing {
                browser.tabManager.tabs.first { $0.id == old }?.editingAddress = false
                isEditing = false
            }
            tab.pageBottom = bottom
            tab.recallTop = recallTop
            updateReaderInsets(pageControls.insets)
        }
        .modifier(PageTranslation(tab: tab, into: translateInto))
        .task(id: [translateInto, tab.url?.absoluteString]) {
            let target = await TabTranslationController.translationTarget(translateInto)
            if !Task.isCancelled { translationTarget = target }
        }
        .alert("Get a more natural voice", isPresented: $tab.offersVoiceDownload) {
            Button("Open Settings") { SpokenArticle.openVoiceSettings(haptics: browser.haptics) }
            Button("Not Now", role: .cancel, action: toolbarAction(.listen))
        } message: {
            Text(SpokenArticle.voiceInstructions)
        }
    }

    private func updateReaderInsets(_ insets: EdgeInsets) {
        let rtl = direction == .rightToLeft
        tab.reader.readerInsets = UIEdgeInsets(top: ownsTopRow ? 0 : insets.top, left: rtl ? insets.trailing : insets.leading,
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
                ReaderAppearance(family: tab.reader.readerFamily) {
                    self.popout = nil
                    tab.reader.toggleReader(haptics: browser.haptics)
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

    private func addressPill(_ controls: BrowserLayout.Controls) -> some View {
        AddressField(tab: tab, isEditing: $isEditing, typed: $typed, refill: $refill, choice: choice,
                     handoffInset: $handoffInset, safeBottom: safeBottom, restingWidth: controls.address.width,
                     profileSettings: { openSettings(.profiles) },
                     pageTools: { connectionTools }) {
            pageMenu(iconStyle: .tint).background {
                if onStartPage { Circle().fill(theme.tint.opacity(0.12)).padding(2) }
            }
        }
        .id(tab.id)
        .popover(item: presents { $0.anchor == .address }, content: popoutContent)
        .onChange(of: tab.reader.isReader) { if !tab.reader.isReader, popout?.content == .reader { popout = nil } }
        // The zoom belongs to one site. Its own pages can rewrite their address as they are resized.
        .onChange(of: DomainName.normalize(tab.url?.host)) { if popout?.content == .pageZoom { popout = nil } }
        .onChange(of: tab.id) { popout = nil; handoffInset = nil }
        // Pulling the address toward the middle of the screen spreads the tabs out.
        .simultaneousGesture(DragGesture(minimumDistance: 20).onEnded { drag in
            let pull = controls.addressAtTop ? drag.translation.height : -drag.translation.height
            if !isEditing, pull > 40, pull > 2 * abs(drag.translation.width) {
                showTabs()
                browser.haptics.play(.tap)
            }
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
                .accessibilityActions { if !hasHandle { moveActions() } }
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
                    hideToolbars()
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
        let rest = BrowserLayout.pillRest(droppedAt: CGPoint(x: point.x + chrome.minX - page.minX, y: point.y),
                                          pane: page.size, address: home.controls.address,
                                          buttons: home.buttons.slots(forward: tab.canGoForward), handle: hasHandle, railTop: railTop)
        guard tab.controlsAside || (pinnedRight == nil && storedRight != rest.onRight) || fraction != rest.fraction else { return }
        withAnimation(motion) {
            tab.controlsAside = false
            if pinnedRight == nil { storedRight = rest.onRight }
            fraction = rest.fraction
        }
        browser.haptics.play(.tap)
    }

    /// What VoiceOver can do to the buttons' place from a control with no handle to adjust.
    @ViewBuilder private func moveActions(bar: Bool = false) -> some View {
        Button("Move to the other edge", action: switchEdge)
        if !bar {
            Button("Move up") { move(to: max(fraction - 0.1, 0)) }
            Button("Move down") { move(to: min(fraction + 0.1, 1)) }
        }
        Button(asideTitle, action: toggleAside)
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
            if pull > 30, pull > abs(drag.translation.width) { hideToolbars() }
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
            .toolbarHold(customize, tap: hideToolbars)
            .help("Tap to hide the toolbars. Drag to move the buttons. Hold to customize.")
            .accessibilityElement()
            .modifier(ToolbarHandleAccessibility(onRight: placement.controls.onRight, fraction: fraction,
                                                 aside: tab.controlsAside, move: move(to:),
                                                 switchEdge: switchEdge))
            .accessibilityAction { hideToolbars() }
            .accessibilityAction(named: ToolbarButton.hideToolbars.title, hideToolbars)
            .accessibilityAction(named: asideTitle, toggleAside)
    }

    private func hideToolbars() {
        guard !customizing, tab.controls != .away else { return }
        tab.controls = .away
        browser.haptics.play(.tap)
    }

    private func toggleAside() {
        tab.controlsAside.toggle()
        browser.haptics.play(.tap)
    }

    private func move(to position: Double) {
        guard fraction != position else { return }
        fraction = position
        browser.haptics.play(.tap)
    }

    private func switchEdge() {
        guard pinnedRight == nil else { return }
        storedRight.toggle()
        browser.haptics.play(.tap)
    }

    @ViewBuilder private func contextualButton(_ action: ContextualButton, onToolbar: Bool) -> some View {
        switch action {
        case .hideReader, .putBack, .showOriginal:
            if let toggle = action.replacedButton {
                actionButton(toggle, title: action.title, symbol: action.symbol)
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
                    pillButton(item, inMenu: true)
                }
            }
        }
        .menuOrder(.fixed)
        .help("More Toolbar Buttons")
    }

    @ViewBuilder private func pillButton(_ button: ToolbarButton, inMenu: Bool = false) -> some View {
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
            let count = String(browser.tabManager.siblings(of: tab).count)
            Button(action: browser.haptics.toolbarAction(.tabs, perform: showTabs)) {
                ToolbarButton.tabCount(count)
            }
                .accessibilityLabel("Tabs")
                .accessibilityValue(count)
                .dropDestination(for: URL.self) { urls, _ in
                    guard urls.count == 1, let url = urls.first, BrowserEntry.web(url) else { return false }
                    browser.tabManager.newTab(isPrivate: tab.isPrivate, url: url)
                    return true
                }
                .dropDestination(for: String.self) { items, _ in
                    guard let value = items.first, let id = UUID(uuidString: value) else { return false }
                    return browser.tabManager.reorder(id, onto: tab.id)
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
            let reload = button == .reload ? tab.reloadControl : nil
            actionButton(button, title: reload?.title, symbol: reload?.symbol, inMenu: inMenu)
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
            if backwards { browser.tabManager.goBack(from: tab) } else { browser.tabManager.perform(.forward, in: tab) }
        }
        .disabled(backwards ? !browser.tabManager.canGoBack(tab) : !tab.canGoForward)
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

    /// A button for the toolbar or a menu. The name and symbol can say what the action does right now.
    @ViewBuilder private func actionButton(_ button: ToolbarButton, title: String? = nil, symbol: String? = nil,
                                           inMenu: Bool = false) -> some View {
        if button == .darkPage && tab.siteIsDark {
            Button(action: toolbarAction(button)) {
                Label {
                    Text(button.title).foregroundStyle(.secondary)
                } icon: {
                    // System menus supply their own tint. Keep the moon grey there too.
                    if inMenu, let moon = UIImage(systemName: button.symbol) {
                        Image(uiImage: moon.withTintColor(.secondaryLabel, renderingMode: .alwaysOriginal))
                    } else {
                        Image(systemName: button.symbol).foregroundStyle(.secondary).opacity(0.6)
                    }
                }
                if inMenu { Text(BrowserTab.alreadyDarkTitle) }
            }
            .accessibilityLabel(button.title)
            .accessibilityValue(BrowserTab.alreadyDarkTitle)
            .accessibilityHint("Explains why Xenon leaves the colors unchanged.")
        } else {
            Button(title ?? button.title, systemImage: symbol ?? button.symbol, action: toolbarAction(button))
        }
    }

    private func toolbarAction(_ button: ToolbarButton) -> () -> Void {
        browser.haptics.toolbarAction(button) { perform(button) }
    }

    /// Every action the toolbar and the page menu share runs here.
    private func perform(_ button: ToolbarButton) {
        if !undoes(button), button != .newPrivateTab { browser.count(.action(button.rawValue), in: tab) }
        switch button {
        case .search: browser.tabManager.perform(.focusAddress, in: tab)
        case .bookmarks: showSheet(.bookmarks, tab)
        case .history: showSheet(.history, tab)
        case .newTab: browser.tabManager.newTab(isPrivate: tab.isPrivate)
        case .newPrivateTab: browser.tabManager.newTab(isPrivate: true)
        case .closeTab: browser.tabManager.close(tab)
        case .reload: tab.reloadControl.action()
        case .reader: tab.reader.toggleReader(haptics: browser.haptics)
        case .find: browser.tabManager.perform(.find, in: tab)
        case .addBookmark: browser.library.toggleBookmark(for: tab)
        case .addReadingList: browser.library.toggleReadingList(for: tab)
        case .copyLink: UIPasteboard.general.copyLink(tab.shareableURL, isPrivate: tab.isPrivate)
        case .translate: tab.translator.toggleTranslation()
        case .darkPage: tab.performDarkPageAction()
        case .desktopSite: tab.toggleDesktopSite()
        case .contentBlockers: browser.privacy.toggleShields(for: tab)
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

    /// Whether the button would now turn something off or take it back.
    private func undoes(_ button: ToolbarButton) -> Bool {
        switch button {
        case .reader: tab.reader.isReader
        case .translate: tab.translator.translation.request != nil
        case .darkPage: tab.isDarkPage
        case .addBookmark: tab.url.map(browser.library.isBookmarked) == true
        case .addReadingList: tab.url.map(browser.library.isInReadingList) == true
        default: false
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

    /// The page menu's tools as Connection offers them, those Settings hides from that menu included.
    private var connectionTools: some View {
        ForEach(PageMenuItem.pageTools.items + PageMenuItem.pageTools.more) { item in
            switch item {
            case .connection: EmptyView()
            // This one saves the site's zoom. The page menu's own lasts only as long as its tab.
            case .zoom: pageZoomButton(onToolbar: false)
            case .share: SharePageButton(tab: tab)
            default: menuItem(item)
            }
        }
    }

    /// Whether the menu has an entry for the item in this tab: one about the page waits for a page.
    private func offers(_ item: PageMenuItem) -> Bool {
        switch item {
        case .bookmarks, .history, .readingListOpen, .favorites, .downloads, .hideToolbar, .tabActions, .moveAside:
            true
        case .fullPageScreenshot: tab.canCaptureScreenshot
        case .printPage: tab.url != nil && UIPrintInteractionController.isPrintingAvailable
        case .kagiTranslate, .kagiSummary: tab.url != nil && browser.profile.preferences.searchEngine == .kagi
        default: tab.url != nil
        }
    }

    /// One page menu entry. Entries about the page show only while one is loaded.
    @ViewBuilder private func menuItem(_ item: PageMenuItem) -> some View {
        switch (item, tab.url) {
        case (.readingListOpen, _):
            Button(item.title, systemImage: item.symbol, action: browser.haptics.action { showSheet(.reading, tab) })
        case (.report, .some):
            Button(item.title, systemImage: item.symbol, action: openPageFeedback)
        case (.moveAside, _):
            actionButton(.moveAside, title: asideTitle)
        case (.tabActions, _):
            Menu(item.title, systemImage: item.symbol) {
                command(.newTab, symbol: ToolbarButton.newTab.symbol)
                command(.newPrivateTab, symbol: ToolbarButton.newPrivateTab.symbol)
                if supportsMultipleWindows {
                    Button("New Window", systemImage: "plus.rectangle.on.rectangle") {
                        openWindow(id: XenonApp.windowID)
                    }
                }
                command(.closeTab, symbol: ToolbarButton.closeTab.symbol)
                if !tab.isPrivate, !browser.tabManager.undoTabs.isEmpty || !browser.tabManager.recentlyClosed.isEmpty {
                    command(.reopenClosedTab, symbol: "arrow.uturn.backward")
                }
                if browser.tabManager.siblings(of: tab).count > 1 {
                    command(.nextTab, symbol: "chevron.forward.square")
                    command(.previousTab, symbol: "chevron.backward.square")
                }
                if supportsSplit {
                    Button(browser.tabManager.splitTab == nil ? "Open Split View" : "Close Split View",
                           systemImage: "rectangle.split.2x1", action: browser.tabManager.toggleSplitView)
                }
                if tab.url != nil { actionButton(.copyLink) }
                if tab.canGoForward { command(.forward, symbol: "chevron.forward") }
            }
        case (.reader, .some):
            if tab.reader.isReader {
                contextualButton(.readerAppearance, onToolbar: false)
                contextualButton(.hideReader, onToolbar: false)
            } else {
                actionButton(.reader, title: "Show Reader")
            }
        case (.listen, .some):
            if speech.tabID == tab.id {
                contextualButton(.pauseResume, onToolbar: false)
                contextualButton(.stopListening, onToolbar: false)
            } else {
                actionButton(.listen)
            }
        case (.share, .some):
            SharePageButton(tab: tab)
        case (.favorite, let url?):
            toggle(browser.library.isFavorite(url), add: item.title, remove: "Remove from Favorites", symbol: item.symbol) {
                browser.library.toggleFavorite(for: tab)
            }
        case (.bookmark, let url?):
            toggle(browser.library.isBookmarked(url), add: item.title, remove: "Remove Bookmark", symbol: item.symbol,
                   action: toolbarAction(.addBookmark))
        case (.readingList, let url?):
            toggle(browser.library.isInReadingList(url), add: item.title, remove: "Remove from Reading List",
                   symbol: item.symbol, action: toolbarAction(.addReadingList))
        case (.zoom, .some):
            Picker(selection: Binding { tab.effectiveZoom } set: { tab.zoom = $0 }) {
                ForEach(BrowserTab.zoomSteps, id: \.self) { Text($0.formatted(.percent)).tag($0) }
            } label: {
                Label(item.title, systemImage: item.symbol)
            }
            .pickerStyle(.menu)
        case (.translate, .some):
            let language = translationTarget
                ?? Locale.Language(identifier: translateInto.isEmpty ? Locale.preferredLanguages.first ?? "en" : translateInto)
            let code = language.languageCode?.identifier ?? "en"
            let name = Locale.current.localizedString(forLanguageCode: code) ?? code
            let title = switch tab.translator.translation {
            case .translating: "Cancel Translation"
            case .translated: ContextualButton.showOriginal.title
            case .failed: "Retry Translation"
            case .original: "Translate to " + name
            }
            actionButton(.translate, title: title)
        // Kagi's page tools open beside the page, in the same kind of tab, while Kagi is the search engine.
        case (.kagiTranslate, let url?), (.kagiSummary, let url?):
            if browser.profile.preferences.searchEngine == .kagi,
               let tool = item == .kagiSummary ? Kagi.summary(of: url) : Kagi.translation(of: url) {
                Button(item.title, systemImage: item.symbol) { browser.tabManager.newTab(isPrivate: tab.isPrivate, url: tool) }
            }
        case (.darkPage, .some):
            actionButton(.darkPage, title: tab.isDarkPage ? "Turn Off Dark Page" : "Turn On Dark Page", inMenu: true)
        case (.contentBlockers, let url?):
            let blocking = browser.privacy.shieldsAreEnabled(for: url, isPrivate: tab.isPrivate)
            actionButton(.contentBlockers, title: blocking ? "Turn Off Content Blockers" : "Turn On Content Blockers",
                         symbol: blocking ? nil : "shield")
        case (.connection, .some):
            Button(tab.connection.title, systemImage: tab.connection.symbol) { tab.showsConnection = true }
        case (.desktopSite, .some):
            actionButton(.desktopSite, title: tab.isDesktopSite ? "Request Mobile Website" : nil)
        default:
            if offers(item), let button = item.toolbarButton { actionButton(button) }
        }
    }

    /// A menu item that runs a command a hardware keyboard also has, by the same code.
    private func command(_ command: BrowserCommand, symbol: String) -> some View {
        Button(command.title, systemImage: symbol) { browser.tabManager.perform(command, in: tab) }
    }

    /// A menu item that adds the page to a list, or removes it once it is there.
    private func toggle(_ isOn: Bool, add: String, remove: String, symbol: String,
                        action: @escaping () -> Void) -> some View {
        Button(isOn ? remove : add, systemImage: isOn ? symbol + ".slash" : symbol, action: action)
    }
}

struct SharePageButton: View {
    @Environment(BrowserStore.self) private var browser
    @ObservedObject var tab: BrowserTab

    var body: some View {
        Button(PageMenuItem.share.title, systemImage: PageMenuItem.share.symbol) {
            if browser.profile.defaultBrowser.eligible, tab.continuationURL != nil {
                tab.shareWebPage()
            } else {
                tab.shareAddress()
            }
        }
        .disabled(tab.url == nil)
    }
}
