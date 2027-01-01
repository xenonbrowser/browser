import SwiftUI
import WebKit
import XenonCore

struct BrowserWebView: UIViewRepresentable {
    @ObservedObject var tab: BrowserTab
    /// The status band above the page, which the page takes while the controls are hidden.
    let top: CGFloat
    /// Whether `top` is final even at 0. Otherwise a 0 is a status band that hides for a moment, and the page keeps the last one.
    var topIsFinal = false
    /// Whether this pane touches the top edge of the window (false for the lower half of a horizontal split).
    let atWindowTop: Bool
    var paneSize: CGSize = .zero
    var addressEdge: VerticalEdge = .bottom
    /// Whether the page stays below that band, with its own fixed bars clear of the status icons, or fills
    /// the window and starts inset, so that it scrolls up under them.
    let keepsBarsBelowTop: Bool
    /// The Website Settings zoom for this display, which a tab follows until it is given its own.
    let defaultZoom: Double
    /// Which display's Hide Toolbars choice applies.
    let folded: Bool
    private var layouts = LayoutPreferences()
    @AppStorage(BrowserWebView.bounceKey) private var bounces = true
    @AppStorage(BrowserWebView.linkPreviewsKey) private var linkPreviews = true

    static let bounceKey = "xenon.site.scrollBounce"
    static let linkPreviewsKey = "xenon.features.linkPreviews"
    /// Pinching a page smaller than it goes spreads the tabs out.
    let onPinchClosed: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(tab: tab) }

    func makeUIView(context: Context) -> PageHost {
        let webView = tab.displayWebView()
        DiagnosticLog.record("tab[\(tab.shortID)] BrowserWebView.makeUIView webView.superview=\(webView.superview != nil) win=\(webView.window != nil)")
        let host = PageHost()
        host.tabShortID = tab.shortID
        host.clipsToBounds = true
        host.addSubview(webView)
        host.show(tab.displayedWebView ?? webView, over: webView, coordinator: context.coordinator)
        host.addSubview(host.cover)
        host.cover.isUserInteractionEnabled = host.usesObscuredInsets
        if #available(iOS 26, *) {
            for event in [UIResponder.keyboardWillHideNotification, UIResponder.keyboardWillShowNotification,
                          UIResponder.keyboardWillChangeFrameNotification] {
                NotificationCenter.default.addObserver(host, selector: #selector(PageHost.keyboardChanged),
                                                       name: event, object: nil)
            }
            NotificationCenter.default.addObserver(host, selector: #selector(PageHost.keyboardShown),
                                                   name: UIResponder.keyboardDidShowNotification, object: nil)
        }
        return host
    }

    static func dismantleUIView(_ host: PageHost, coordinator: Coordinator) {
        coordinator.reveal = nil
        coordinator.stopBandAnimation()
        coordinator.tab.cancelScreenshot()
        DiagnosticLog.record("tab[\(coordinator.tab.shortID)] BrowserWebView.dismantleUIView")
        coordinator.tab.snapshots.capturePagePreview()
        if let page = host.page, page.scrollView.delegate === coordinator { page.scrollView.delegate = nil }
    }

    func updateUIView(_ host: PageHost, context: Context) {
        host.motion = context.environment.browserAnimation
        #if DEBUG || XENON_DEV
        tab.webViewUpdates += 1
        #endif
        guard let source = tab.loadedWebView, let webView = tab.displayedWebView else { return }
        if host.page !== webView {
            context.coordinator.reveal = nil
            context.coordinator.stopBandAnimation()
            host.show(webView, over: source, coordinator: context.coordinator)
        }
        context.coordinator.onPinchClosed = onPinchClosed
        let choice = layouts.hiding(folded ? .compact : .wide).wrappedValue
        context.coordinator.hiding = ToolbarHiding(rawValue: choice) ?? .onScroll
        let style: UIUserInterfaceStyle = context.environment.colorScheme == .dark ? .dark : .light
        if webView.overrideUserInterfaceStyle != style { webView.overrideUserInterfaceStyle = style }
        if tab.defaultZoom != defaultZoom { tab.defaultZoom = defaultZoom }
        if webView.allowsLinkPreview != linkPreviews { webView.allowsLinkPreview = linkPreviews }
        let marker = tab.navigationMarker
        if webView.accessibilityIdentifier != marker { webView.accessibilityIdentifier = marker }
        // SwiftUI's `accessibilityHidden` does not reach a web view's content, and keeps the host's own flag to itself.
        let covered = context.environment.panesAccessibilityHidden
            || context.environment.pageControls[tab.id]?.coversPage == true
        if webView.accessibilityElementsHidden != covered { webView.accessibilityElementsHidden = covered }
        let scroll = webView.scrollView
        if scroll.bounces != bounces { scroll.bounces = bounces }
        // iOS fades what scrolls under the status bar. A lower pane has none, so the fade would veil a site's header.
        if #available(iOS 26, *), scroll.topEdgeEffect.isHidden == atWindowTop { scroll.topEdgeEffect.isHidden = !atWindowTop }
        // Chrome publishes its bottom on the next update. It can arrive after the top
        // has already started moving, or be the only edge that needs to move.
        let shown = tab.controls == .shown
        let bottomChanged = host.bottom != tab.pageBottom
        let toolbarChange = host.controlsShown != shown || (bottomChanged && host.bottomControlsShown != shown)
        if bottomChanged {
            host.bottom = tab.pageBottom
            host.bottomControlsShown = shown
        }
        if host.keepsBarsBelowTop != keepsBarsBelowTop { host.keepsBarsBelowTop = keepsBarsBelowTop }
        if host.pinsItsBottom != tab.pinsItsBottom { host.pinsItsBottom = tab.pinsItsBottom }
        host.controlsShown = shown
        // Where the web view takes no obscured insets, WebKit hangs a page's bottom bar as far below its place
        // as the page rests inset below the status band. A page with such a bar is held below the band instead.
        let framed = !host.usesObscuredInsets && tab.pinsItsBottom
        let from = scroll.contentOffset.y
        let layout = BrowserLayout.pageTop(
            top: top,
            atWindowTop: atWindowTop,
            previousShownTop: topIsFinal ? top : context.coordinator.shownTop,
            controls: tab.controls,
            recallTop: tab.recallTop,
            topBar: tab.pinsItsTop ? tab.topBar : 0,
            dragging: scroll.isDragging,
            keepsBarsBelowTop: keepsBarsBelowTop || framed,
            pinsItsTop: tab.pinsItsTop || framed,
            previousBand: host.band,
            previousInset: scroll.contentInset.top,
            offset: from,
            mounted: host.window != nil,
            usesObscuredInsets: host.usesObscuredInsets
        )
        context.coordinator.shownTop = layout.shownTop
        let bandChanged = host.band != layout.band
        let insetChanged = scroll.contentInset.top != layout.inset
        // A change of layout replaces even an in-flight toolbar slide. Keep its scroll
        // offset and insets in the same update as the new page size.
        let pane = PageHost.Pane(size: paneSize, folded: folded, addressEdge: addressEdge,
                                 editing: tab.editingAddress, topIsFinal: topIsFinal)
        let samePane = host.pane == pane
        host.pane = pane
        // A page is cut off at the band only below a bar of its own, which nothing is to show above. One
        // with no bar fills the window and scrolls up through its top inset, behind the status icons.
        if scroll.clipsToBounds != layout.clipsToBounds { scroll.clipsToBounds = layout.clipsToBounds }
        // WebKit places a page's pinned bars where the page will come to rest, at once, even inside a UIView
        // animation: a tab bar would drop below the window and ride back up. Wherever WebKit lays the page
        // out against these edges, they move frame by frame instead, and the page with them.
        // WebKit already shortens the visual viewport for the keyboard. Keep the
        // address reservation behind it so the page never expands between the two.
        let bottom = tab.editingAddress ? tab.pageBottom.expanded : tab.pageBottom.obscured
        let edges = Coordinator.Edges(band: layout.band, inset: layout.inset, bottom: bottom)
        let standing = Coordinator.Edges(band: host.band, inset: scroll.contentInset.top, bottom: host.shownBottom)
        let animated = host.window != nil && context.environment.browserAnimation != nil && samePane
            && (toolbarChange || context.coordinator.slidingTo == edges)
        if animated, host.usesObscuredInsets || (layout.clipsToBounds && !insetChanged),
           edges != standing || context.coordinator.slidingTo == edges {
            context.coordinator.slideEdges(of: host, from: standing, to: edges, lift: layout.offset - from)
            return
        }
        context.coordinator.stopBandAnimation()
        host.setBackdrop(tab.bandColour, floor: tab.floorColour)
        host.shownBottom = edges.bottom
        if bandChanged || insetChanged {
            host.band = layout.band
            // That scroll is the web view's, not the finger's, and is not to hide or show the controls.
            context.coordinator.anchor += layout.offset - from
            let settle = {
                if insetChanged {
                    scroll.contentInset.top = layout.inset
                    scroll.verticalScrollIndicatorInsets.top = layout.inset
                    host.setNeedsLayout()
                }
                if bandChanged { host.layoutIfNeeded() }
                if scroll.contentOffset.y != layout.offset { scroll.contentOffset.y = layout.offset }
            }
            if animated {
                UIView.animate(withDuration: 0.3, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction],
                               animations: settle)
            } else {
                UIView.performWithoutAnimation(settle)
            }
        }
    }

    /// The window a pane's page fills, with the web view held `band` below its top edge and the page's own
    /// bottom bars held clear of the controls on the bottom edge: by WebKit where it takes obscured insets,
    /// and otherwise by ending the web view above them.
    final class PageHost: UIView {
        private weak var reader: WKWebView?
        var page: WKWebView? { reader ?? subviews.first as? WKWebView }

        // The second pane can surface WebKit's document through the host even when the web view
        // hides its elements. Use the displayed page's flag for that traversal too.
        override var accessibilityElements: [Any]? {
            get { foldCover != nil || page?.accessibilityElementsHidden == true ? [] : super.accessibilityElements }
            set { super.accessibilityElements = newValue }
        }

        /// Keep the live document mounted at its own scroll position under Reader.
        func show(_ view: WKWebView, over source: WKWebView, coordinator: Coordinator) {
            endFold()
            if let page, page !== view {
                page.findInteraction?.dismissFindNavigator()
                page.scrollView.delegate = nil
                if page !== source { page.removeFromSuperview() }
            }
            source.isHidden = view !== source
            if view !== source {
                source.endEditing(true)
                insertSubview(view, aboveSubview: source)
            }
            reader = view === source ? nil : view
            // A web view coming from a controller may still autoresize before this host sees the fold.
            // Only layoutPageIfReady should give it the destination size.
            view.autoresizingMask = []
            view.scrollView.contentInsetAdjustmentBehavior = .never
            view.scrollView.delegate = coordinator
            setNeedsLayout()
        }

        var tabShortID = ""
        var usesObscuredInsets: Bool {
            if #available(iOS 26, *) { return true }
            return false
        }
        /// Over the band where the web view runs under it, and otherwise over what a page that pins its bottom
        /// leaves the controls.
        let cover = UIView()
        var band: CGFloat = 0 { didSet { if band != oldValue { setNeedsLayout() } } }
        var bottom = BrowserLayout.PageBottom.none { didSet { if bottom != oldValue { setNeedsLayout() } } }
        /// How much of the bottom edge the controls take right now, on its way to `bottom.obscured`.
        var shownBottom: CGFloat = 0 { didSet { if shownBottom != oldValue { setNeedsLayout() } } }
        /// The page's top inset is on its way to where it will rest, and the page is told of it as it goes.
        var sliding = false
        var keepsBarsBelowTop = false { didSet { if keepsBarsBelowTop != oldValue { setNeedsLayout() } } }
        var pinsItsBottom = false { didSet { if pinsItsBottom != oldValue { setNeedsLayout() } } }
        struct Pane: Equatable {
            let size: CGSize
            let folded: Bool
            let addressEdge: VerticalEdge
            let editing: Bool
            let topIsFinal: Bool
        }
        var pane: Pane?
        var bottomControlsShown = true
        var controlsShown = true { didSet { if controlsShown != oldValue { setNeedsLayout() } } }
        /// Whether WebKit has yet to seat the page that just took the web view, which it does at the top it is
        /// told of. Until then that top is the whole band, wherever the page before it was scrolled to.
        private var seating = false
        private var keyboard: (screen: UIScreen, bounds: CGRect, frame: CGRect, hiding: Bool)?
        /// How far the page runs below the pane, out of sight, while a whole page screenshot is taken.
        private var extraHeight: CGFloat = 0
        /// What the pane shows, and takes touches with, meanwhile.
        private var still: UIView?
        var isPageCovered: Bool { still != nil || foldCover != nil }

        /// Never let a tap land on a page the person cannot see.
        static func place(_ cover: UIView, above page: WKWebView, in host: UIView) {
            cover.frame = page.frame
            cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            cover.isUserInteractionEnabled = true
            cover.accessibilityElementsHidden = true
            host.insertSubview(cover, aboveSubview: page)
        }

        weak var foldingTab: BrowserTab?
        var motion: Animation?
        private var display: ToolbarLayout?
        private var foldCover: UIView?
        private var foldDeadline: Task<Void, Never>?

        private func endFold() {
            foldingTab = nil
            foldDeadline?.cancel()
            foldDeadline = nil
            foldCover?.removeFromSuperview()
            foldCover = nil
        }

        /// Check the whole window at the width change. A split pane can be narrow on either display,
        /// and SwiftUI can deliver the new toolbar choice after UIKit has already laid out the page.
        private func resize(_ page: WKWebView, to frame: CGRect) {
            let previous = display
            display = window.map { ToolbarLayout(window: $0.bounds.size) }
            guard let tab = foldingTab, let previous, let display, previous != display || foldCover != nil,
                  !page.bounds.isEmpty else {
                page.frame = frame
                return
            }
            // Further width corrections need a fresh paint, but must not extend the same fold's deadline.
            if previous != display {
                foldDeadline?.cancel()
                foldDeadline = Task { [weak self, clock = tab.clock] in
                    do { try await clock.sleep(for: .seconds(2)) } catch { return }
                    if !Task.isCancelled { self?.endFold() }
                }
            }
            foldCover?.removeFromSuperview()
            let shield = UIView()
            shield.backgroundColor = page.underPageBackgroundColor ?? tab.bandColour
            tab.snapshots.releaseHeldPage()
            if let still {
                tab.cancelScreenshot()
                still.removeFromSuperview()
                self.still = nil
            }
            page.frame = frame
            Self.place(shield, above: page, in: self)
            foldCover = shield
            let start = CACurrentMediaTime()
            page.takeSnapshot(with: .layoutProbe) { [weak self, weak shield] image, _ in
                guard let self, let shield, foldCover === shield, image != nil else { return }
                // Never spend longer fading a ready page in than WebKit spent drawing it.
                guard let motion, CACurrentMediaTime() - start >= Spring.browser.settlingDuration / 2 else {
                    return endFold()
                }
                UIView.animate(motion.speed(2)) {
                    shield.alpha = 0
                } completion: { [weak self] in
                    if self?.foldCover === shield { self?.endFold() }
                }
            }
        }

        /// Lays the page out as on a taller screen, behind a picture of how it looks now.
        func lengthenPage(by height: CGFloat) -> Bool {
            guard let page else { return false }
            if still == nil {
                guard let picture = page.snapshotView(afterScreenUpdates: false) else { return false }
                Self.place(picture, above: page, in: self)
                still = picture
            }
            extraHeight = height
            layoutPageIfReady()
            return true
        }

        func restorePageHeight() {
            guard extraHeight != 0 else { return }
            extraHeight = 0
            layoutPageIfReady()
        }

        func uncoverPage() {
            restorePageHeight()
            still?.removeFromSuperview()
            still = nil
        }

        /// Whether the page is held still under the keyboard and brings the field up inside itself. A field can keep
        /// the page's focus while the keyboard is away, so this stands until the next field or page.
        private var revealsInside = false
        /// What the controls took of the bottom edge as such a page's keyboard rose. They leave while it is typed in,
        /// behind the keyboard, and the page would lay itself out for that as well as for their return.
        private var typedBottom: CGFloat?

        /// A field on the page took the focus.
        func fieldFocused(revealsInside: Bool) {
            self.revealsInside = revealsInside
            guard let keyboard, !keyboard.hiding else { return }
            holdBottom()
            revealField(rising: true)
        }

        private func fitsInPane(_ scroll: UIScrollView) -> Bool {
            scroll.contentSize.height <= bounds.height - scroll.contentInset.top - (typedBottom ?? 0) + 1
        }

        private func holdBottom() {
            guard typedBottom == nil, let page, page.isTyping else { return }
            // A one-screen form can measure the keyboard itself from the difference
            // between its layout and visual viewports. Keep the former stable too.
            guard revealsInside || fitsInPane(page.scrollView) else { return }
            // Chrome can publish zero before WebKit reports focus. The expanded
            // inset keeps the pre-keyboard height unless the toolbars were hidden.
            typedBottom = controlsShown ? bottom.expanded : shownBottom
            layoutPageIfReady()
        }

        private func revealField(rising: Bool) {
            guard let page, page.isTyping, revealsInside || !rising else { return }
            let insets = page.scrollView.contentInset
            let visible = (bounds.height - insets.top - insets.bottom) / max(page.pageZoom, 0.1)
            page.callAsyncJavaScript(PageTools.revealField, arguments: ["rising": rising, "visible": visible], in: nil,
                                     in: .defaultClient, completionHandler: nil)
        }

        private func keyboardScreen(for note: Notification) -> UIScreen? {
            guard let screen = window?.windowScene?.screen else { return nil }
            if let source = note.object as? UIScreen, source !== screen { return nil }
            return screen
        }

        @objc func keyboardChanged(_ note: Notification) {
            guard let screen = keyboardScreen(for: note) else { return }
            keyboard = nil
            if let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect,
               frame.intersects(screen.bounds) {
                let hiding = note.name == UIResponder.keyboardWillHideNotification
                keyboard = (screen, screen.bounds, hiding ? frame : withBar(frame, on: screen), hiding)
            }
            let up = keyboard?.hiding == false, held = typedBottom != nil
            if up { holdBottom() }
            // WebKit starts revealing the focused field before the next layout pass.
            layoutPageIfReady()
            if up {
                revealField(rising: true)
            } else if held {
                page?.callAsyncJavaScript(PageTools.lowerField, in: nil, in: .defaultClient, completionHandler: nil)
            }
        }

        /// The keyboard's frame with the Done bar over its keys. iOS counts the bar in, but can announce another frame
        /// without it right after its first keyboard is up, while the bar stays on screen.
        private func withBar(_ frame: CGRect, on screen: UIScreen) -> CGRect {
            guard let bar = page?.typingView?.inputAccessoryView, let window = bar.window,
                  window.windowScene?.screen === screen else { return frame }
            let shown = window.convert(bar.convert(bar.bounds, to: window), to: screen.coordinateSpace)
            return shown.minY < frame.minY && shown.maxY >= frame.minY ? frame.union(shown) : frame
        }

        @objc func keyboardShown(_ note: Notification) {
            guard let screen = keyboardScreen(for: note) else { return }
            // A rising notification can arrive before the field is first responder or before the keyboard frame is on
            // screen; refresh from the final on-screen frame once the keyboard is up so inner scrollers still reveal it.
            if let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect,
               frame.intersects(screen.bounds) {
                keyboard = (screen, screen.bounds, withBar(frame, on: screen), false)
                holdBottom()
                layoutPageIfReady()
                revealField(rising: true)
            }
            revealField(rising: false)
        }

        /// A new page has taken the web view.
        func seatPage() {
            seating = true
            revealsInside = false
            typedBottom = nil
            layoutPageIfReady()
        }

        /// The page moved. A page that scrolls up under the status band uncovers as much of the band.
        func pageScrolled(_ scroll: UIScrollView) {
            // ponytail: a fling that outlasts the old page does not seat the new one, but a finger still
            // dragging as a page arrives does, and that page starts under the band. Asking WebKit for its
            // seat is the upgrade.
            if !scroll.isDecelerating { seating = false }
            // WebKit slides the page up under a rising keyboard, and the field is already on its way up inside it.
            // A page it zooms into for small text is its to place, and so is one that has come to scroll.
            if revealsInside, keyboard?.hiding == false, page?.isTyping == true,
               fitsInPane(scroll),
               scroll.contentOffset.y != -scroll.contentInset.top, scroll.zoomScale == scroll.minimumZoomScale,
               !scroll.isTracking, !scroll.isDecelerating, !scroll.isZooming {
                UIView.performWithoutAnimation { scroll.contentOffset.y = -scroll.contentInset.top }
                // The slide is an animation, and would play out on screen all the same.
                scroll.layer.removeAllAnimations()
                return
            }
            // WebKit sends a page to the top it was last told of, and a page that scrolls up under the band was
            // told of none while it was scrolled. Sent to its top by a script or the status bar, not a finger,
            // it comes to rest below the band as a new page does.
            // ponytail: a page resting part way up the band is not sent on, as WebKit then moves nothing.
            if usesObscuredInsets, controlsShown, !keepsBarsBelowTop, scroll.contentOffset.y == 0,
               scroll.contentInset.top > 0, !scroll.isTracking, !scroll.isDecelerating, !scroll.isZooming {
                scroll.contentOffset.y = -scroll.contentInset.top
                return
            }
            layoutPageIfReady()
        }

        func setBackdrop(_ color: UIColor, floor: UIColor?) {
            if backgroundColor != color { backgroundColor = color }
            let covering = usesObscuredInsets ? color : floor
            if cover.backgroundColor != covering { cover.backgroundColor = covering }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            DiagnosticLog.record("tab[\(tabShortID)] PageHost.didMoveToWindow win=\(window != nil) bounds=\(NSCoder.string(for: bounds))")
            if let window {
                display = ToolbarLayout(window: window.bounds.size)
                layoutPageIfReady()
            } else {
                endFold()
                display = nil
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            layoutPageIfReady()
        }

        private func layoutPageIfReady() {
            guard bounds.width > 0, bounds.height > band else { return }
            if #available(iOS 26, *), let page {
                // WebKit keeps sticky elements below the cover without moving
                // the scroll view or taking over an in-flight gesture.
                let frame = CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height + extraHeight)
                if page.frame.width != frame.width { resize(page, to: frame) }
                else if page.frame != frame { page.frame = frame }
                cover.frame = CGRect(x: 0, y: 0, width: bounds.width, height: band)
                let scroll = page.scrollView
                // Restoring the entire camera inset during a scroll makes WebKit drag fixed
                // content down with the document. Without a pinned header, let the page scroll
                // under it until the gesture and its coast finish. A sticky header still follows band.
                let covered = page.obscuredContentInsets.top
                let moving = scroll.isDragging || scroll.isDecelerating
                let restore = !moving || seating || covered >= scroll.contentInset.top
                let top = BrowserLayout.obscuredTop(
                    band: band, inset: scroll.contentInset.top, offset: seating ? -.infinity : scroll.contentOffset.y,
                    previous: covered, shown: controlsShown || seating || sliding,
                    clipped: scroll.clipsToBounds, keepsBarsBelowTop: keepsBarsBelowTop && restore)
                if covered != top {
                    page.obscuredContentInsets.top = top
                    // A script that scrolls a page resting below the band is placed by WebKit against that
                    // band. The band uncovers in the same step, which would leave the page as much short of
                    // where it asked to be.
                    if top == 0, covered == scroll.contentInset.top, scroll.contentOffset.y >= 0, !sliding,
                       !scroll.isTracking, !scroll.isDecelerating, !scroll.isZooming {
                        scroll.contentOffset.y += covered
                    }
                }
                var coveredBottom = shownBottom
                var keyboardInset: CGFloat = 0
                if let keyboard, let window, keyboard.screen === window.windowScene?.screen,
                   keyboard.bounds == keyboard.screen.bounds {
                    let frame = window.convert(keyboard.frame, from: keyboard.screen.coordinateSpace)
                    let pane = convert(bounds, to: window)
                    if keyboard.hiding {
                        if !controlsShown, scroll.clipsToBounds {
                            coveredBottom = BrowserLayout.obscuredBottom(
                                shown: shownBottom, page: pane, hiddenKeyboard: frame,
                                scrolling: scroll.isDragging || scroll.isDecelerating)
                        }
                    } else if frame.maxY >= pane.maxY, frame.minX <= pane.minX, frame.maxX >= pane.maxX {
                        keyboardInset = pane.intersection(frame).height
                    }
                }
                if let typedBottom {
                    // Until the controls are back, or were put away for good.
                    if keyboard?.hiding != false, shownBottom >= typedBottom || !controlsShown {
                        self.typedBottom = nil
                    } else {
                        coveredBottom = max(coveredBottom, typedBottom)
                    }
                }
                // WebKit picks the offset. With automatic adjustment off, allow it to scroll
                // the end of the document above a docked keyboard without resizing the page.
                if scroll.contentInset.bottom != keyboardInset {
                    scroll.contentInset.bottom = keyboardInset
                }
                if page.obscuredContentInsets.bottom != coveredBottom {
                    page.obscuredContentInsets.bottom = coveredBottom
                }
                // The large viewport, and so `100vh`, keeps the window's height. Only the small one ends above
                // the controls. WebKit throws at an inset the web view has no height for.
                let small = bottom.expanded < bounds.height ? bottom.expanded : 0
                if page.maximumViewportInset.bottom != small {
                    page.setMinimumViewportInset(.zero, maximumViewportInset:
                        UIEdgeInsets(top: 0, left: 0, bottom: small, right: 0))
                }
                return
            }
            let place = BrowserLayout.legacyPage(bounds: bounds, band: band, obscured: shownBottom,
                                                 pinsItsBottom: pinsItsBottom)
            cover.frame = place.cover
            for page in subviews where page !== cover {
                var frame = place.frame
                if page is WKWebView { frame.size.height += extraHeight }
                guard page.frame != frame else { continue }
                DiagnosticLog.record("tab[\(tabShortID)] PageHost.layoutSubviews frame=\(NSCoder.string(for: frame)) win=\(window != nil)")
                page.frame = frame
            }
            if let scroll = page?.scrollView, scroll.contentInset.bottom != place.inset {
                scroll.contentInset.bottom = place.inset
                scroll.verticalScrollIndicatorInsets.bottom = place.inset
            }
        }

        /// A page that shows through the band takes the touches that land on it there.
        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            if let foldCover, bounds.contains(point) { return foldCover }
            let hit = super.hitTest(point, with: event)
            guard hit === self, let scroll = page?.scrollView, !scroll.clipsToBounds else {
                return hit
            }
            return scroll.subviews.lazy.compactMap { $0.hitTest(self.convert(point, to: $0), with: event) }.first ?? hit
        }
    }

    @MainActor final class Coordinator: NSObject, UIScrollViewDelegate {
        let tab: BrowserTab
        var onPinchClosed: () -> Void = {}
        var hiding = ToolbarHiding.onScroll
        var shownTop: CGFloat = 0
        /// Where the scroll that hides and shows the controls is measured from.
        var anchor: CGFloat = 0
        /// How scrolling last left the controls.
        private var left = ControlsVisibility.shown
        fileprivate var reveal: UIUpdateLink? {
            willSet { reveal?.isEnabled = false }
        }
        private var pinchedClosed = false
        /// Where the page last stood, and how far it has moved under the finger or coasting since that was counted.
        private var stood: CGFloat = 0
        private var travelled: CGFloat = 0
        private weak var slidingHost: PageHost?
        private var backdropDeadline: Task<Void, Never>?
        /// Where a page's edges stand: the band over its top, its top inset, and what the controls take of
        /// its bottom.
        struct Edges: Equatable {
            var band: CGFloat, inset: CGFloat, bottom: CGFloat

            static func position(from: CGFloat, to: CGFloat, progress: CGFloat, scale displayScale: CGFloat) -> CGFloat {
                let scale = max(1, displayScale)
                return ((from + (to - from) * progress) * scale).rounded() / scale
            }
        }
        /// `start` is the frame the slide's first step follows, and is unknown until that step.
        private var slide: (link: CADisplayLink, start: CFTimeInterval?, from: Edges, to: Edges,
                            lift: CGFloat, lifted: CGFloat)?
        var slidingTo: Edges? { slide?.to }

        init(tab: BrowserTab) { self.tab = tab }

        // WebKit lays out sticky elements at the model offset immediately, even
        // inside a UIView animation. Move the viewport and offset in lockstep.
        // `lift` is how far the page's scroll moves on the way, where WebKit takes obscured insets.
        func slideEdges(of host: PageHost, from: Edges, to target: Edges, lift: CGFloat) {
            guard slide?.to != target else { return }
            stopBandAnimation()
            let link = CADisplayLink(target: self, selector: #selector(stepBand))
            // A display link left to itself runs at 60 a second beside controls that move at 120.
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
            slidingHost = host
            host.sliding = from.inset != target.inset
            slide = (link, nil, from, target, lift, 0)
            link.add(to: .main, forMode: .common)
        }

        func stopBandAnimation() {
            guard slide != nil else { return }
            backdropDeadline?.cancel()
            backdropDeadline = nil
            slide?.link.invalidate()
            slide = nil
            slidingHost?.sliding = false
            slidingHost = nil
        }

        @objc private func stepBand() {
            guard let slide, let host = slidingHost, let view = tab.displayedWebView,
                  view.superview === host else { return stopBandAnimation() }
            // The edges move on the controls' own curve, so a site's bar keeps pace with them. That curve starts
            // with the first frame drawn after the change, however late a busy main thread lets it come: timed
            // from the change itself, a late first frame would find the curve over and drop the bar in one step.
            let start = slide.start ?? slide.link.timestamp
            self.slide?.start = start
            let time = max(0, slide.link.targetTimestamp - start)
            let done = time >= Spring.browser.settlingDuration
            let eased = Spring.browser.value(target: 1.0, time: time)
            // UIScrollView rounds offsets to pixels. Round the absolute position
            // before taking its delta so rounding errors cannot accumulate.
            let scale = host.traitCollection.displayScale
            func at(_ from: CGFloat, _ to: CGFloat) -> CGFloat {
                done ? to : Edges.position(from: from, to: to, progress: eased, scale: scale)
            }
            let band = at(slide.from.band, slide.to.band), inset = at(slide.from.inset, slide.to.inset)
            let scroll = view.scrollView
            let from = scroll.contentOffset.y
            let offset: CGFloat
            if host.usesObscuredInsets {
                // A page resting at its top rides its inset exactly, whatever the rounding.
                let lifted = slide.lift == slide.from.inset - slide.to.inset ? slide.from.inset - inset
                    : at(0, slide.lift)
                offset = from + lifted - slide.lifted
                self.slide?.lifted = lifted
            } else {
                offset = from > 0 ? max(0, from + band - host.band) : from
            }
            anchor += offset - from
            host.band = band
            host.shownBottom = at(slide.from.bottom, slide.to.bottom)
            if scroll.contentInset.top != inset {
                scroll.contentInset.top = inset
                scroll.verticalScrollIndicatorInsets.top = inset
                host.setNeedsLayout()
            }
            host.layoutIfNeeded()
            if scroll.contentOffset.y != offset { scroll.contentOffset.y = offset }
            guard done else { return }
            slide.link.invalidate()
            guard band > 0 else { return stopBandAnimation() }
            // The last sample belongs to the moving viewport. Keep the old
            // backdrop until WebKit has painted and reported the final edge.
            // Do not join a stalled WebKit task. Either callback may win, and
            // a late reply must never stop the next slide.
            let finish: @MainActor @Sendable () -> Void = { [weak self, weak link = slide.link] in
                guard let self, let link, self.slide?.link === link else { return }
                let host = self.slidingHost
                self.stopBandAnimation()
                host?.setBackdrop(self.tab.bandColour, floor: self.tab.floorColour)
            }
            backdropDeadline = Task { [clock = tab.clock] in
                do { try await clock.sleep(for: .milliseconds(250)) } catch { return }
                finish()
            }
            view.callAsyncJavaScript("await globalThis.__xenonSettledBackground?.()", in: nil,
                                     in: .defaultClient) { _ in finish() }
        }

        func scrollViewWillBeginDragging(_ scroll: UIScrollView) {
            reveal = nil
            anchor = scroll.contentOffset.y
            stood = anchor
            left = tab.controls
        }

        func scrollViewDidEndDragging(_ scroll: UIScrollView, willDecelerate decelerate: Bool) {
            if !decelerate { scrollViewDidEndDecelerating(scroll) }
        }

        func scrollViewDidEndDecelerating(_ scroll: UIScrollView) {
            (tab.displayedWebView?.superview as? PageHost)?.setNeedsLayout()
            if travelled >= 1 { tab.count(.tally(.pointsScrolled, Int(travelled))) }
            travelled = 0
        }

        func scrollViewDidZoom(_ scroll: UIScrollView) {
            guard scroll.isZooming, !pinchedClosed, scroll.zoomScale < scroll.minimumZoomScale * 0.8 else { return }
            pinchedClosed = true
            onPinchClosed()
        }

        func scrollViewDidEndZooming(_ scroll: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
            pinchedClosed = false
        }

        func scrollViewDidScroll(_ scroll: UIScrollView) {
            (tab.displayedWebView?.superview as? PageHost)?.pageScrolled(scroll)
            tab.notePinnedTop()
            if scroll.isDragging || scroll.isDecelerating { travelled += abs(scroll.contentOffset.y - stood) }
            stood = scroll.contentOffset.y
            // A flung page still reports a drag while it coasts. The coast goes on with what its drag did to
            // the controls, and leaves alone what a tap has done to them since, until the next drag.
            guard scroll.isDragging, !scroll.isDecelerating || tab.controls == left else { return }
            let offset = scroll.contentOffset.y
            let top = -scroll.contentInset.top
            let end = scroll.contentSize.height + scroll.contentInset.bottom - scroll.bounds.height
            guard let next = hiding.dragged(tab.controls, from: anchor, to: offset, within: top...max(top, end)) else { return }
            anchor = offset
            left = next
            guard tab.controls != next else { return }
            // Commit the finger's movement before SwiftUI rebuilds the toolbars. A second
            // drag, a different page or a manual hide can supersede the pending return.
            guard next == .shown, scroll.window != nil else {
                tab.controls = next
                return
            }
            guard reveal == nil else { return }
            let link = UIUpdateLink(view: scroll)
            link.addAction(to: .afterCATransactionCommit) { [weak self, weak scroll] link, _ in
                link.isEnabled = false
                guard let self, self.reveal === link else { return }
                self.reveal = nil
                guard let scroll, self.tab.displayedWebView?.scrollView === scroll,
                      self.left == .shown, self.tab.controls == .tucked else { return }
                self.tab.controls = .shown
            }
            link.requiresContinuousUpdates = true
            reveal = link
            link.isEnabled = true
        }
    }
}

extension WKWebView {
    /// WebKit's content view, inside the page's scroll view, holds the keyboard for a field on the page.
    var typingView: UIView? { scrollView.subviews.first(where: \.isFirstResponder) }
    var isTyping: Bool { typingView != nil }
}
