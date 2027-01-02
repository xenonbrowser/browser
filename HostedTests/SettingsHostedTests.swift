import SwiftUI
import WebKit
import XCTest
@testable import Xenon
@testable import XenonCore

extension HostedView {
    func help(_ text: String, in window: UIWindow) async throws -> NSObject {
        var body: NSObject?
        try await awaitCondition("Help containing \(text)") {
            body = self.elements(in: window, firstOnly: true) {
                $0.accessibilityLabel?.contains(text) == true && !$0.accessibilityFrame.isEmpty
            }.first
            return body != nil
        }
        return try XCTUnwrap(body)
    }

    @discardableResult
    func navigationBar(_ title: String, in window: UIWindow) async throws -> UINavigationBar {
        var bar: UINavigationBar?
        try await awaitCondition("Navigation bar for \(title)") {
            bar = self.elements(in: window) { $0 is UINavigationBar }.compactMap { $0 as? UINavigationBar }
                .last { $0.topItem?.title == title && !$0.isHidden && !$0.bounds.isEmpty }
            return bar != nil
        }
        return try XCTUnwrap(bar)
    }

    /// Measure from the first laid-out row through the navigation transition, including the final layout.
    @discardableResult
    func arrives(_ name: String, on page: String, in window: UIWindow, before: CGRect? = nil) async throws -> NSObject {
        // The outgoing navigation title can have the same name as the returning link.
        func matches(_ element: NSObject) -> Bool {
            !element.accessibilityFrame.isEmpty && (page != "Settings" || element.accessibilityTraits.contains(.button))
        }
        let first = try await control(name, in: window, matching: matches).accessibilityFrame
        let bar = try await navigationBar(page, in: window)
        let navigation = try XCTUnwrap(bar.delegate as? UINavigationController)
        var movement: CGFloat = 0
        try await awaitCondition("Completed slide to \(page)") {
            guard let row = self.accessible(name, in: window, matching: matches) else { return false }
            movement = max(movement, abs(row.accessibilityFrame.minY - first.minY))
            return navigation.transitionCoordinator == nil
        }
        try await commitDisplay(of: window)
        let row = try await control(name, in: window, matching: matches)
        XCTAssertLessThanOrEqual(movement, 1, name)
        XCTAssertEqual(row.accessibilityFrame.minY, first.minY, accuracy: 1, name)
        if let before { XCTAssertEqual(row.accessibilityFrame.minY, before.minY, accuracy: 1, name) }
        return row
    }

    func lockedChoice(_ name: String, on page: String, selected: String? = nil, in window: UIWindow) async throws {
        try await value(name, equals: "Locked", in: window)
        let gallery = try frontView(in: window)
        func selectedCount(_ title: String) -> Int {
            elements(in: gallery) { $0.accessibilityLabel == title && $0.accessibilityTraits.contains([.button, .selected]) }.count
        }
        if let selected { XCTAssertEqual(selectedCount(selected), 1) }
        let before = try await press(name, in: window).accessibilityFrame
        try await arrives("Thank you!", on: "Support Xenon", in: window)
        try await press("Back to Settings", in: window)
        let returned = try await arrives(name, on: page, in: window, before: before)
        XCTAssertEqual(returned.accessibilityValue, "Locked")
        XCTAssertFalse(returned.accessibilityTraits.contains(.selected))
        if let selected { XCTAssertEqual(selectedCount(selected), 1) }
    }
}

final class SettingsHostedTests: HostedView {
    func testDeletingAFilteredBangKeepsItsNeighborsBelowTheChips() async throws {
        let host = try await HostedBrowser(in: self)
        let window = try host.mount(.settings(.bangs), variant: .init(size: CGSize(width: 475, height: 669), style: .dark))
        try await press("Filter", in: window)
        let input = try await field(in: window) { $0.isFirstResponder }
        input.insertText("github")
        try await press("Close filter", in: window)
        let chip = try await settledElement("Remove filter github", in: window)
        let first = try await settledElement("Favorite !gh", in: window)
        let list = try await reader(for: first, in: window)
        // Row heights become exact as they enter the viewport.
        try await awaitCondition("Last filtered result is inside the window") {
            let bottom = list.contentSize.height + list.adjustedContentInset.bottom - list.bounds.height
            if abs(list.contentOffset.y - bottom) > 1 {
                list.setContentOffset(CGPoint(x: 0, y: bottom), animated: false)
                list.layoutIfNeeded()
                return false
            }
            guard let last = self.accessible("Favorite !xbps", in: window) else { return false }
            return window.bounds.contains(last.accessibilityFrame)
        }
        // Deleting the tall penultimate row used to push the last result down and then back up.
        for key in ["sisku", "qun"] {
            let star = "Favorite !" + key
            let row = try await settledElement(star, in: window).accessibilityFrame
            let start = CGPoint(x: row.minX - 20, y: row.midY)
            try await gesture(in: window, from: start, to: CGPoint(x: start.x - 100, y: start.y))
            _ = try await settledElement(star, in: window) { $0.accessibilityFrame.midX < row.midX - 32 }
            let last = try await settledElement("Favorite !xbps", in: window)
            let view = try XCTUnwrap(list as? UICollectionView)
            func cell(_ star: NSObject) throws -> UICollectionViewCell {
                let point = view.convert(star.accessibilityActivationPoint, from: window.screen.coordinateSpace)
                return try XCTUnwrap(view.cellForItem(at: XCTUnwrap(view.indexPathForItem(at: point))))
            }
            let anchor = try cell(last)
            let neighbor = try cell(await settledElement("Favorite !perdola", in: window))
            let before = anchor.convert(anchor.bounds, to: window).midY
            let prior = neighbor.convert(neighbor.bounds, to: window).midY
            var positions = [CGFloat]()
            try await gesture(in: window, from: CGPoint(x: row.midX, y: row.midY))
            var settled = Stillness<CGFloat>()
            var movement: CGFloat = 0
            try await awaitCondition("Last result settled after removing !" + key) {
                guard let layer = anchor.layer.presentation(), let moving = neighbor.layer.presentation(),
                      let screen = window.layer.presentation() else { return false }
                let y = layer.convert(layer.bounds, to: screen).midY
                let position = moving.convert(moving.bounds, to: screen).midY
                positions.append(position)
                movement = max(movement, abs(y - before))
                return host.browser.profile.preferences.bangs.removed.contains(key)
                    && self.accessible(star, in: window) == nil && settled.settles(at: position)
            }
            let final = try XCTUnwrap(positions.last)
            XCTAssertTrue(positions.contains { $0 > prior + 2 && $0 < final - 2 },
                          "The gap snapped shut for !\(key): \(prior) → \(positions)")
            XCTAssertLessThanOrEqual(movement, 2, "The last result jumped while removing !" + key)
        }
        let previous = try await settledElement("Favorite !perdola", in: window)
        let next = try await settledElement("Favorite !rclippy", in: window)
        XCTAssertLessThan(previous.accessibilityFrame.midY, next.accessibilityFrame.midY)
        XCTAssertGreaterThanOrEqual(list.convert(list.bounds, to: window.screen.coordinateSpace).minY, chip.accessibilityFrame.maxY,
                                    "Scrolling results pass behind the active filter")
    }

    func testAddingABangFromAnExampleSearch() async throws {
        let host = try await HostedBrowser(in: self)
        let window = try host.mount(.settings(.bangs), variant: .fastPadPortrait)
        try await press("Filter", in: window)
        let input = try await field(in: window) { $0.isFirstResponder }
        input.insertText("!mycatalog")
        try await press("Close filter", in: window)
        try await awaitElement("Tap + to create !mycatalog.", in: window)
        try await press("Add Bang", in: window)
        let name = try await field(in: window) { $0.placeholder == "Name" }
        name.text = "Catalog"
        name.sendActions(for: .editingChanged)
        let address = try XCTUnwrap(elements(in: window) { $0 is UITextView }.first as? UITextView)
        address.insertText("https://example.org/search?q=cats")
        try await press("Replace “cats” with {query}", in: window)
        try await press("Save bang", in: window)
        try await awaitElement("!mycatalog, Catalog, example.org, Yours", in: window)
        let resolver = BangResolver(bangs: host.browser.profile.preferences.bangs)
        XCTAssertEqual(resolver.resolve("dogs !mycatalog")?.url.absoluteString, "https://example.org/search?q=dogs")
    }

    func testFavoriteBangShowsItsAliasesAbovePersonalShortcutsWithoutTheCatalog() async throws {
        let host = try await HostedBrowser(in: self)
        await BangTable.loading.value
        let mine = try BangShortcut.custom(key: "tasks", name: "Tasks", template: "https://work.example/{query}")
        host.browser.profile.preferences.bangs.save(mine)
        host.browser.profile.preferences.bangs.setFavorite(true, key: "ghr")
        let window = try host.mount(.settings(.bangs), variant: .fastPadPortrait)
        let personal = try await settledElement("Favorite !tasks", in: window)
        XCTAssertNil(accessible("Favorite !01net", in: window), "The full catalog should start collapsed")
        let favorite = try XCTUnwrap(accessible("Favorite !ghr", in: window), "Favorite missing above personal shortcuts")
        XCTAssertLessThan(favorite.accessibilityFrame.midY, personal.accessibilityFrame.midY)
        let row = try await awaitElement("!ghr, GitHub Repo, github.com", in: window)
        XCTAssertTrue(row.accessibilityValue?.contains("!ghrepo") == true)
        try await press("Browse Built-in Bangs", in: window)
        try await awaitElement("Favorite !01net", in: window)
    }

    func testBangListAndFilterAcceptInputWhileIndexIsHeld() async throws {
        let host = try await HostedBrowser(in: self)
        let gate = AsyncStream<Void>.makeStream()
        let index = Task {
            for await _ in gate.stream { break }
            return await BangIndex.build(.builtIn)
        }
        defer { gate.continuation.finish() }
        let search = BangSearch(table: .builtIn, index: index)
        let window = try host.mount(NavigationStack {
            BangSettings(search: search).settingsPage(SettingsPage.bangs.title)
        }, variant: .fastPadPortrait)
        try await press("Browse Built-in Bangs", in: window)
        try await awaitElement("Favorite !g", in: window)
        try await press("Filter", in: window)
        let input = try await field(in: window) { $0.isFirstResponder }
        input.insertText("Wikipedia")
        try await press("Close filter", in: window)
        try await awaitElement("Remove filter Wikipedia", in: window)
        try await awaitElement("Favorite !g", in: window)
        gate.continuation.finish()
        try await awaitNoElement("Favorite !g", in: window)
        try await awaitElement("Favorite !w", in: window)
    }

    func testCustomBangFromSettingsSearchSavesAnOverrideAndStarsIt() async throws {
        let host = try await HostedBrowser(in: self)
        let window = try host.mount(.settings(), variant: .fastPadPortrait)
        try await searchSettings("bangs", in: window)
        try await press("Bangs, in Search & Address Bar › Bangs", in: window)
        try await press("Browse Built-in Bangs", in: window)
        try await press("!01net, 01net, www.01net.com", in: window)
        try await press("Save bang", in: window)
        try await awaitElement("!01net, 01net, www.01net.com, Yours", in: window)
        try await press("Favorite !01net", in: window)
        try await awaitCondition("The profile owns the selected override") {
            let bangs = host.browser.profile.preferences.bangs
            return bangs.custom.count == 1 && BangResolver(bangs: bangs).favorites == bangs.custom
        }
    }

    func testBangsOpenFromSearchSettingsAndAnnounceFavoriteState() async throws {
        let host = try await HostedBrowser(in: self)
        let window = try host.mount(.settings(.search), variant: .fastPadPortrait)
        try await settledElement("Search Suggestions", in: window)
        let link = try XCTUnwrap(accessible("Bangs", in: window), "Missing Bangs beside the search engine")
        XCTAssertTrue(HostedAccessibility.activate(link))
        try await press("Filter", in: window)
        let search = try await field(in: window) { $0.isFirstResponder }
        search.insertText("wikipedia.org")
        try await press("Close filter", in: window)
        try await awaitElement("!w, Wikipedia, wikipedia.org", in: window)
        let star = "Favorite !w"
        try await control(star, in: window, matching: { !$0.accessibilityTraits.contains(.selected) })
        try await press(star, in: window)
        try await control(star, in: window, matching: { $0.accessibilityTraits.contains(.selected) })
        try await press(star, in: window)
        try await control(star, in: window, matching: { !$0.accessibilityTraits.contains(.selected) })
    }

    func testFoldedToolbarPreviewMatchesTheDuoCover() async throws {
        let host = try await toolbarBrowser()
        let window = try host.mount(.settings(.toolbars), variant: .init(size: HostedSize.duoInner))
        try await press("Folded", in: window)
        try await control("Folded", in: window, matching: { $0.accessibilityTraits.contains(.selected) })
        let preview = try await settledElement("Toolbar preview", in: window).accessibilityFrame
        let cover = HostedSize.duoOuter
        XCTAssertEqual(preview.width, preview.height * cover.width / cover.height, accuracy: 1)
    }

    func testNarrowWindowOnOpenDuoUsesFoldedSettingsButSaysCompact() async throws {
        let host = try await toolbarBrowser()
        let size = CGSize(width: 475, height: 669)
        let metrics = BrowserWindow(size: size, folds: true, display: .wide)
        let view = ToolbarSettings().settingsPage("Toolbars & Menus").environment(\.browserWindow, metrics)
        let window = try host.mount(NavigationStack { view }, variant: .init(size: size))
        try await control("Folded", in: window, matching: { $0.accessibilityTraits.contains(.selected) })
        try await settledElement("Toolbar preview", in: window)
        let header = elements(in: window) {
            [$0.accessibilityLabel, $0.accessibilityValue].contains { $0?.contains("in use") == true }
        }.first
        let label = try XCTUnwrap(header)
        let text = [label.accessibilityLabel, label.accessibilityValue].compactMap { $0 }.joined(separator: " ")
        XCTAssertTrue(text.contains("Compact in use"), text)
        try await press("About Layout", in: window)
        _ = try await help("Narrow windows use the Folded settings", in: window)
    }

    func testKeyboardChecksEachWindowOnceWithThreeSettingsPages() async throws {
        final class Probe: UIWindow {
            var reads = 0
            override var rootViewController: UIViewController? {
                get { reads += 1; return super.rootViewController }
                set { super.rootViewController = newValue }
            }
        }
        let window = try hostWindow(VStack {
            ForEach(1...3, id: \.self) { index in
                Text("Content \(index)").settingsPage("Page \(index)")
            }
        })
        try await awaitElement("Content 3", in: window)
        let probe = Probe(windowScene: try XCTUnwrap(window.windowScene))
        defer { probe.windowScene = nil }
        probe.reads = 0
        NotificationCenter.default.post(name: UIResponder.keyboardWillShowNotification, object: nil)
        if #available(iOS 27.1, *) {
            XCTAssertEqual(probe.reads, 1)
        } else {
            XCTAssertEqual(probe.reads, 0, "No vertical bar to disable")
        }
    }

    func testAddingToolbarButtonKeepsNearbyChoicesInView() async throws {
        let host = try await toolbarBrowser()
        let window = try host.mount(.settings(.toolbars), variant: .fastPadPortrait)
        try await press("Toolbar Buttons", in: window)
        try await settledElement("Show Share", in: window)
        _ = try await requireElementScrolling("Show Markup", in: window)
        try await settledElement("Show Export PDF", in: window) { self.isHittable($0, in: window) }

        try await press("Show Markup", in: window)
        try await awaitNoElement("Show Markup", in: window)
        try await commitDisplay(of: window)
        let next = try XCTUnwrap(accessible("Show Export PDF", in: window), "The list jumped away from the next choice")
        XCTAssertTrue(isHittable(next, in: window))
    }

    func testClassicToolbarDoesNotOfferAnIneffectiveStatusBarSwitch() async throws {
        let host = try await toolbarBrowser { defaults in
            defaults.set(BrowserStyle.classic.rawValue, forKey: BrowserStyle.openKey)
        }
        let window = try host.mount(ToolbarSettings(), variant: .fastPadPortrait)
        try await settledElement("Toolbar preview", in: window)
        try await control("Hide Toolbars,", in: window, prefix: true)
        XCTAssertNil(accessible("Hide Status Bar", in: window))
    }

    func testToolbarPreviewShowsTheButtonsBeforeTheWindowHasASize() async throws {
        let host = try await toolbarBrowser("tabs,handle,share")
        let view = ToolbarSettings().environment(\.browserWindow, BrowserWindow(size: .zero, folds: false))
        let window = try host.mount(view)
        let preview = try await settledElement("Toolbar preview", in: window)
        let summary = try XCTUnwrap(preview.accessibilityValue)
        XCTAssertTrue(summary.contains("Tabs") && summary.contains("Share"), summary)
        XCTAssertFalse(summary.contains("More, "), summary)
    }

    /// SwiftUI can redraw while it is being told of the change, and is not told a second time.
    func testSettingsIsAlreadyOpenWhenItsPresenterHearsOfTheChange() {
        let settings = SettingsView.Presentation()
        for open in [true, false] {
            var heard: Bool?
            withObservationTracking { _ = settings.isPresented } onChange: {
                MainActor.assumeIsolated { heard = settings.isPresented }
            }
            settings.isPresented = open
            XCTAssertEqual(heard, open)
        }
    }

    func testDeletingAGroupCountsPinnedTabsInTheCloseAction() async throws {
        let host = try await HostedBrowser(in: self)
        let manager = host.browser.tabManager
        manager.newGroup(named: "Reading")
        manager.togglePin(try XCTUnwrap(manager.selectedTab))
        manager.newTab(select: false)
        let window = try host.mount(.settings(.tabGroups))
        try choose("Delete Tab Group", from: await menu("Group options for Reading", in: window))
        try await answer("Keep Tabs in Main List", in: window) { alert in
            XCTAssertEqual(alert.actions.first { $0.style == .destructive }?.title, "Close 2 Tabs")
            XCTAssertEqual(alert.message, "Closing the group’s tabs also closes pinned tabs.")
        }
    }

    private func settings(_ page: SettingsPage? = nil, text: UIContentSizeCategory = .large) async throws -> UIWindow {
        let host = try await HostedBrowser(in: self)
        return try host.mount(.settings(page), variant: .init(size: HostedSize.padPortrait, textSize: text))
    }

    // Keep space above the row free of other help buttons, which can force a side placement.
    private func helpRow(_ title: String, variant: HostedVariant, spaceAbove: CGFloat = 0) async throws -> UIWindow {
        let host = try await HostedBrowser(in: self)
        return try host.mount(Form {
            settingToggle(title, isOn: .constant(false), "About this setting")
                .padding(.top, spaceAbove)
        }.settingsPage("Settings"), variant: variant)
    }

    func testSettingHelpPointsDownWhenThereIsRoomAbove() async throws {
        let title = SettingsPage.Control.scrollBounce
        let window = try await helpRow(title, variant: .init(size: HostedSize.padPortrait), spaceAbove: 200)
        let button = try await settledElement("About " + title, in: window) { self.isHittable($0, in: window) }
        let source = button.accessibilityFrame
        XCTAssertTrue(HostedAccessibility.activate(button))
        let body = try await help("About this setting", in: window)
        let scroll = try await reader(for: body, in: window)
        let frame = scroll.convert(scroll.bounds, to: window.screen.coordinateSpace)
        XCTAssertLessThanOrEqual(frame.maxY, source.minY)
        XCTAssertLessThan(frame.minX, source.midX)
        XCTAssertGreaterThan(frame.maxX, source.midX)
    }

    func testPrivacyHelpLeavesTheSwitchUnchanged() async throws {
        let window = try await settings(.privacy)
        let privacy = "Global Privacy Control", cleaning = "Clean Tracking Links"
        let privacySwitch = try await awaitElement(privacy, in: window)
        let original = try XCTUnwrap(privacySwitch.accessibilityValue)
        let initialCleaning = try XCTUnwrap(accessible(cleaning, in: window)?.accessibilityValue)
        var switchFrame = CGRect.zero
        let button = try await control("About " + privacy, in: window, matching: { info in
            // The Form publishes the row label before the native switch has its final bounds.
            let row = info.accessibilityFrame
            guard !row.isEmpty, let toggle = self.elements(in: window, firstOnly: true, matching: {
                guard let view = $0 as? UISwitch, view.window === window, !view.bounds.isEmpty else { return false }
                switchFrame = view.convert(view.bounds, to: window.screen.coordinateSpace)
                return switchFrame.minY <= row.midY && switchFrame.maxY >= row.midY
            }).first else { return false }
            return !toggle.accessibilityTraits.contains(.notEnabled)
        })
        let second = try await settledElement("About " + cleaning, in: window) { self.isHittable($0, in: window) }
        XCTAssertTrue(isHittable(button, in: window))
        XCTAssertLessThanOrEqual(button.accessibilityFrame.maxX, switchFrame.minX)
        let target = second.accessibilityActivationPoint
        // A transparent interception layer must invalidate the same accessible help button.
        let blocker = UIView(frame: window.convert(button.accessibilityFrame, from: window.screen.coordinateSpace))
        window.addSubview(blocker)
        XCTAssertFalse(isHittable(button, in: window), "An overlay is intercepting the help button")
        blocker.removeFromSuperview()
        try await commitDisplay(of: window)
        let uncovered = try await settledElement("About " + privacy, in: window) { self.isHittable($0, in: window) }
        let frame = uncovered.accessibilityFrame
        try await gesture(in: window, from: CGPoint(x: frame.midX, y: frame.midY))
        let explanation = try await help("sell or share", in: window)
        let text = try XCTUnwrap(explanation.accessibilityLabel)
        try await settledElement("Close help", in: window)
        let modal = elements(in: window) { $0.accessibilityViewIsModal }
        XCTAssertTrue(modal.contains { accessible(text, in: $0) != nil && accessible("Close help", in: $0) != nil },
                      "VoiceOver must enter a modal containing the explanation and Close help")
        try await press("About " + privacy, in: window)
        try await awaitNoElement(text, in: window)
        try await value(privacy, equals: original, in: window)
        try await press("About " + privacy, in: window)
        try await awaitElement(text, in: window)
        try await gesture(in: window, from: target)
        let tracking = try await help("tracking tags", in: window)
        let other = try XCTUnwrap(tracking.accessibilityLabel)
        try await awaitElement(cleaning, in: window)
        try await awaitNoElement(text, in: window)
        try await press("About " + privacy, in: window)
        try await awaitElement(text, in: window)
        try await awaitElement(privacy, in: window)
        try await awaitNoElement(other, in: window)
        try await press("Close help", in: window)
        try await awaitNoElement(text, in: window)
        try await value(privacy, equals: original, in: window)
        try await value(cleaning, equals: initialCleaning, in: window)
    }

    func testAccessibilityTextKeepsTheHelpLabelAboveItsSwitch() async throws {
        let title = SettingsPage.Control.excludeAdultSites
        let window = try await helpRow(title, variant: .init(size: HostedSize.phone, textSize: .accessibilityExtraExtraExtraLarge))
        let info = try await settledElement("About " + title, in: window)
        let toggle = try XCTUnwrap(elements(in: window) { $0 is UISwitch }.first as? UISwitch)
        let frame = toggle.convert(toggle.bounds, to: window.screen.coordinateSpace)
        XCTAssertFalse(frame.isEmpty)
        XCTAssertGreaterThanOrEqual(frame.minY, info.accessibilityFrame.maxY)
        XCTAssertGreaterThan(frame.midX, window.convert(window.bounds, to: window.screen.coordinateSpace).midX)
        XCTAssertGreaterThanOrEqual(info.accessibilityFrame.width, 44)
        XCTAssertGreaterThanOrEqual(info.accessibilityFrame.height, 44)
        XCTAssertTrue(isHittable(info, in: window))
    }

    func testCloseHelpStaysVisibleWhenReadingLargeText() async throws {
        let window = try await settings(.privacy, text: .accessibilityLarge)
        let title = "Global Privacy Control"
        let info = try await requireElementScrolling("About " + title, in: window)
        let original = try XCTUnwrap(accessible(title, in: window)?.accessibilityValue)
        XCTAssertTrue(HostedAccessibility.activate(info))
        let body = try await help("sell or share", in: window)
        let text = try XCTUnwrap(body.accessibilityLabel)
        let start = try await awaitElement("Close help", in: window).accessibilityFrame
        let scroll = try await reader(for: body, in: window)
        let end = max(-scroll.adjustedContentInset.top, scroll.contentSize.height + scroll.adjustedContentInset.bottom - scroll.bounds.height)
        scroll.setContentOffset(CGPoint(x: 0, y: end), animated: false)
        try await commitDisplay(of: window)
        let last = try await awaitElement(text, in: window)
        XCTAssertLessThanOrEqual(last.accessibilityFrame.maxY, scroll.convert(scroll.bounds, to: window.screen.coordinateSpace).maxY + 1)
        let close = try await settledElement("Close help", in: window) { self.isHittable($0, in: window) }
        XCTAssertEqual(close.accessibilityFrame.midY, start.midY, accuracy: 1)
        try await press("Close help", in: window)
        try await awaitNoElement(text, in: window)
        try await value(title, equals: original, in: window)
    }

    func testOpeningAnAssignedLinkHerePreservesBackHistory() async throws {
        let host = try await HostedBrowser(in: self) { $0.defaults.set("backForward,handle,tabs", forKey: ToolbarButton.key) }
        let page = try LocalPageFixture { path in
            switch path {
            case "/saved": ("text/html", Data("<main>Saved destination</main><a href='/companion'>Continue</a>".utf8))
            case "/companion": ("text/html", Data("<main>Companion</main>".utf8))
            default: nil
            }
        }
        let work = host.profiles.create(name: "Work")
        try await host.load(page, path: "/saved")
        // Assign the destination only after the source is already open in Default.
        host.profiles.setWebsite("127.0.0.1", profile: work.uuidString)
        let window = try host.mount(.browser, variant: .init(size: HostedSize.duoInner))
        let tab = try XCTUnwrap(host.browser.tabManager.selectedTab)
        let web = try XCTUnwrap(tab.loadedWebView)
        try await awaitCondition("Saved page in browser") { web.window === window }
        try await web.evaluateJavaScript("document.querySelector('a').click()")
        let here = try await awaitElement("Open in This Profile", in: window)
        XCTAssertNil(window.rootViewController?.presentedViewController as? UIAlertController)
        XCTAssertEqual(page.count("/companion"), 0)
        guard await completedNavigation(of: tab, action: { XCTAssertTrue(HostedAccessibility.activate(here)) }) else { return }
        let destination = try await web.evaluateJavaScript("document.querySelector('main').innerText")
        XCTAssertEqual(destination as? String, "Companion")
        let back = try await control("Back", in: window, matching: { !$0.accessibilityTraits.contains(.notEnabled) })
        guard await completedNavigation(of: tab, action: { XCTAssertTrue(HostedAccessibility.activate(back)) }) else { return }
        let source = try await web.evaluateJavaScript("document.querySelector('main').innerText")
        XCTAssertEqual(source as? String, "Saved destination")
    }

    private func website(_ host: HostedBrowser, page: LocalPageFixture, privateTab: Bool) async throws -> UIWindow {
        if privateTab { host.browser.tabManager.newTab(isPrivate: true).wantsAddressFocus = false }
        try await host.load(page)
        let window = try host.mount(.browser, variant: .init(size: HostedSize.padPortrait))
        try choose("Website Settings", from: await menu("Xenon menu", in: window, submenu: "More Page Tools"))
        try await awaitElement("Content Blockers", in: window)
        return window
    }

    func testWebsiteProfileAsksBeforeLeavingThePage() async throws {
        let host = try await HostedBrowser(in: self) { $0.defaults.set("handle,profiles,tabs", forKey: ToolbarButton.key) }
        let work = host.profiles.create(name: "Work")
        let page = try article()
        let window = try await website(host, page: page, privateTab: false)
        try choose("Work", from: await menu("Open in Profile", in: window))
        try await awaitElement("Include Subdomains", in: window)
        XCTAssertEqual(host.profiles.websites["127.0.0.1"]?.profile, work.uuidString)
        try await press("Close", in: window)
        try await awaitNoElement("Website Settings", in: window)
        try await awaitCondition("Website panel dismissed") { window.rootViewController?.presentedViewController == nil }
        let before = page.traffic("/next")
        let next = try page.url("/next").absoluteString
        let address = try XCTUnwrap(elements(in: window) { $0 is UITextView }.first as? UITextView)
        let tab = try XCTUnwrap(host.browser.tabManager.selectedTab)
        XCTAssertTrue(address.becomeFirstResponder())
        try await awaitCondition("Editing current address") {
            tab.editingAddress && address.text == tab.editableAddress && address.selectedRange.length > 0
        }
        address.insertText(next)
        try await awaitCondition("Typed address") { address.text == next && address.selectedRange.length == 0 }
        try await commitDisplay(of: window)
        address.insertText("\n")
        try await awaitElement("Open in Work", in: window)
        try await press("Close", in: window)
        try await awaitNoElement("Open in Work", in: window)
        let after = page.traffic("/next")
        XCTAssertEqual(after.requests, before.requests)
        XCTAssertEqual(after.responses, before.responses)
        try await checkArticle(in: XCTUnwrap(host.browser.tabManager.selectedTab))
        try await value("Switch Profile", equals: "Default", in: window)
    }

    func testAddingASavedWebsiteAppliesOnlyOnSave() async throws {
        let host = try await HostedBrowser(in: self)
        let window = try host.mount(.settings(.savedWebsites), variant: .fastPadPortrait)
        try await press("Add website", in: window)
        let input = try await field(in: window) { $0.isFirstResponder }
        input.insertText("https://www.example.com/page")
        try await flip("Request Desktop Website", from: BrowserTab.prefersDesktopSite, in: window)
        XCTAssertTrue(host.browser.profile.siteSettings.isEmpty)
        try await press("Save website settings", in: window)
        try await awaitCondition("Only the normalized host receives the saved override") {
            host.browser.profile.siteSettings == ["example.com": SiteSettings(desktopUnfolded: !BrowserTab.prefersDesktopSite)]
        }
    }

    func testPassStopsOfferingShareWhenLocalStatsAreErased() async throws {
        let host = try await HostedBrowser(in: self)
        let window = try host.mount(.settings(.about), variant: .fastPadPortrait)
        let pass = try await control("Xenon Browser", in: window, prefix: true,
                                     matching: { $0.accessibilityTraits.contains(.button) })
        XCTAssertTrue(HostedAccessibility.activate(pass))
        let share = "Share Xenon Pass image and website"
        try await awaitElement(share, in: window)
        host.browser.profile.setCountsTotals(false)
        try await awaitNoElement(share, in: window)
    }

    func testWebsiteSettingsExcludesTheCurrentSite() async throws {
        let host = try await HostedBrowser(in: self) { $0.defaults.set("handle,settings", forKey: ToolbarButton.key) }
        let page = try article()
        let window = try await website(host, page: page, privateTab: false)
        try await flip("Don’t Record", from: false, in: window)
        try await press("Close", in: window)
        try await awaitNoElement("Website Settings", in: window)
        try await awaitCondition("Website panel dismissed") { window.rootViewController?.presentedViewController == nil }
        try await press("Settings", in: window)
        try await openSettingsRow("History & Website Data", in: window)
        try await press("Unrecorded Sites", in: window)
        try await awaitElement(XCTUnwrap(page.url().host), in: window)
    }

    #if XENON_FEATURE_STATS_SYNC
    func testStatsSearchFollowsTheActiveProfileLink() async throws {
        let host = try await HostedBrowser(in: self)
        let work = host.profiles.create(name: "Work")
        await host.scene.select(work)
        XCTAssertEqual(host.browser.profile.id, work)
        let window = try host.mount(.settings(), variant: .fastPadPortrait)
        let action = "Link This Profile, in History & Website Data"
        let code = "Profile Link Code, in History & Website Data"
        try await searchSettings("profile link", in: window)
        try await awaitCondition("Search returned the profile action or no matches") {
            self.accessible(action, in: window) != nil || self.accessible("No matching settings", in: window) != nil
        }
        XCTAssertNotNil(accessible(action, in: window), "An unlinked profile must offer Link This Profile")
        XCTAssertNil(accessible(code, in: window))
        host.browser.profile.linkStats(UUID())
        try await awaitElement(code, in: window)
        try await awaitNoElement(action, in: window)
        host.browser.profile.setSyncsStats(false)
        try await awaitElement("No matching settings", in: window)
    }
    #endif

    func testStatsSyncAsksWhichCopyToKeep() async throws {
        let host = try await HostedBrowser(in: self)
        let window = try host.mount(.settings(.historyData))
        #if XENON_FEATURE_STATS_SYNC
        let title = SettingsPage.Control.syncStats
        let profile = host.browser.profile
        profile.count(.page(host: "example.org"))
        _ = try await requireElementScrolling(title, in: window)
        try await flip(title, from: true, in: window, asksFirst: true)
        try await answer("Remove iCloud Copy", in: window) { _ in XCTAssertTrue(profile.syncsStats) }
        try await toggle(title, isOn: false, in: window)
        let summary = await profile.browsingSummary()
        XCTAssertEqual(summary?.pages, 1)
        try await flip(title, from: false, in: window)
        XCTAssertTrue(profile.syncsStats)
        #else
        _ = try await requireElementScrolling("Local Browsing Stats", in: window, atRest: true)
        XCTAssertNil(accessible("Sync Stats with iCloud", in: window))
        #endif
    }

    func testTurningOffBrowsingTotalsAsksFirst() async throws {
        let host = try await HostedBrowser(in: self)
        let window = try host.mount(.settings(.historyData))
        var taps = 0
        host.browser.haptics.output = { _ in taps += 1 }
        let stats = SettingsPage.Control.browsingTotals
        _ = try await requireElementScrolling(stats, in: window)
        try await flip(stats, from: true, in: window, asksFirst: true)
        try await answer("Turn Off and Erase", in: window) { _ in
            XCTAssertTrue(host.browser.profile.countsTotals, "Nothing changes before the answer")
            XCTAssertEqual(taps, 0)
        }
        try await toggle(stats, isOn: false, in: window)
        XCTAssertFalse(host.browser.profile.countsTotals)
        XCTAssertEqual(taps, 1)
    }

    func testYourAppsReadsOutWhetherIOSWasAskedAboutAnApp() async throws {
        let host = try await HostedBrowser(in: self)
        let window = try host.mount(.settings(.openLinks), variant: .fastPadPortrait)
        try await press(SettingsPage.Control.yourApps, in: window)
        // Every simulator has Maps, and none has the App Store's apps.
        try await awaitCondition("Maps was found") { host.browser.installedApps.contains("Apple Maps") }
        for (name, status, isOn) in [("Airbnb", "Not checked", true), ("Amazon", "Not found", false), ("Apple Maps", "Found", true)] {
            _ = try await requireElementScrolling("\(name), \(status)", in: window) { $0.accessibilityValue == (isOn ? "1" : "0") }
        }
        try await flip("Airbnb, Not checked", from: true, in: window)
        XCTAssertEqual(host.browser.profile.linkRules.offered, ["Airbnb": false])
    }

    func testUnrecordedSitesLockHidesTheEditor() async throws {
        let host = try await HostedBrowser(in: self) {
            $0.defaults.set(true, forKey: PrivacyController.unrecordedSitesLockKey)
            try $0.write(["example.org"], key: "browser.unrecordedSites.v1")
        }
        let window = try host.mount(.settings(.historyData))
        try await press("Unrecorded Sites", in: window)
        try await awaitElement("Unrecorded Sites Are Locked", in: window)
        XCTAssertNil(accessible("example.org", in: window))
        XCTAssertNil(accessible("Website address", in: window))
    }

    func testPrivateDarkPagesCanReturnToWebsiteSettings() async throws {
        let host = try await HostedBrowser(in: self) { $0.defaults.set("On", forKey: "xenon.site.darkPages") }
        let window = try host.mount(.settings(.privateBrowsing), variant: .init(size: HostedSize.padPortrait))
        try await toggle("Always Open Private Tabs", isOn: false, in: window)
        try await toggle("Show Favorites in Private Search", isOn: true, in: window)
        let name = "Dark Pages"
        try await pick("Off", from: name, in: window)
        try await pick("Default", from: name, in: window)
    }

    func testContextualButtonsShowReaderAndListeningControls() async throws {
        let window = try await settings(.toolbars)
        try await press("Contextual Buttons", in: window)
        try await toggle("Show Contextual Buttons", isOn: true, in: window)
        try await press("Reader", in: window)
        try await toggle("Reader Appearance", isOn: true, in: window)
        try await toggle("Hide Reader", isOn: true, in: window)
        try await back(from: "Reader", in: window)
        try await press("Listen to Page", in: window)
        try await awaitElement("Pause and Resume", in: window)
        try await toggle("Stop Listening", isOn: true, in: window)
    }

    func testListenVoiceCanFollowSystemSpeech() async throws {
        let window = try await settings(.reading)
        defer { SpokenArticle.shared.stop() }
        try await pick("System Voice", from: "Reading Voice", in: window)
        try await press("Preview Voice", in: window)
        try await press("Stop Preview", in: window)
        try await awaitElement("Preview Voice", in: window)
        try await pick("Automatic", from: "Reading Voice", in: window)
    }

    func testHapticGeneratorsFollowTheKeyWindowAndDetachOnDisconnect() throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let haptics = BrowserHaptics(defaults: fixture.defaults)
        let first = try hostWindow(EmptyView())
        haptics.connect(to: try XCTUnwrap(first.windowScene))
        defer { haptics.connect(to: nil) }

        func generators(in window: UIWindow) -> [UIImpactFeedbackGenerator] {
            window.interactions.compactMap { $0 as? UIImpactFeedbackGenerator }
        }

        haptics.play(.tap)
        let light = try XCTUnwrap(generators(in: first).first, "Keep the light generator attached between ticks")
        for _ in 0..<20 {
            haptics.play(.pull(.middle))
            haptics.play(.pull(.armed))
        }
        XCTAssertEqual(generators(in: first).count, 2)
        XCTAssertTrue(generators(in: first).contains { $0 === light })

        let second = try hostWindow(EmptyView())
        XCTAssertTrue(generators(in: first).isEmpty)
        haptics.play(.tap)
        XCTAssertEqual(generators(in: second).count, 1)
        haptics.connect(to: nil)
        XCTAssertTrue(generators(in: second).isEmpty)
    }

    func testHapticStrengthPersistsWhenOpenedFromSearch() async throws {
        let host = try await HostedBrowser(in: self) {
            $0.defaults.set("Off", forKey: BrowserHaptics.Strength.key)
        }
        let window = try host.mount(.settings())
        try await searchSettings("vibration", in: window)
        try await press("Haptic Strength, in Haptics", in: window)
        let preview = "Try Haptics"
        try await control(preview, in: window, matching: { $0.accessibilityTraits.contains(.notEnabled) })
        try choose("Strong", from: await menu("Haptic Strength", in: window))
        try await control(preview, in: window, matching: { !$0.accessibilityTraits.contains(.notEnabled) })
        XCTAssertEqual(host.defaults.string(forKey: BrowserHaptics.Strength.key), "Strong")
        try choose("Off", from: await menu("Haptic Strength", in: window))
        try await control(preview, in: window, matching: { $0.accessibilityTraits.contains(.notEnabled) })
        XCTAssertEqual(host.defaults.string(forKey: BrowserHaptics.Strength.key), "Off")
        hostedScene.dismantleWindows()
        let reopened = try host.mount(.settings(.haptics))
        let restored = try await awaitElement(preview, in: reopened)
        XCTAssertTrue(restored.accessibilityTraits.contains(.notEnabled))
    }

    func testBangButtonDefaultsOnAndPersistsFromSearch() async throws {
        let host = try await HostedBrowser(in: self)
        let window = try host.mount(.settings(), variant: .fastPadPortrait)
        try await searchSettings("bang", in: window)
        let title = "Show ! Button"
        let result = title + ", in Search & Address Bar"
        try await awaitCondition("Settings finished searching for bang") {
            self.accessible(result, in: window) != nil || self.accessible("No matching settings", in: window) != nil
        }
        let row = try XCTUnwrap(accessible(result, in: window), "Missing bang setting in search results")
        XCTAssertTrue(HostedAccessibility.activate(row))
        try await flip(title, from: true, in: window)
        hostedScene.dismantleWindows()
        let reopened = try host.mount(.settings(.search), variant: .fastPadPortrait)
        try await flip(title, from: false, in: reopened)
        XCTAssertTrue(host.defaults.bool(forKey: "xenon.address.showBangButton"))
    }

    func testClearingSettingsSearchAcceptsANewQuery() async throws {
        let window = try await settings()
        try await searchSettings("private", in: window)
        try await press("Clear search", in: window)
        let input = try await field(in: window) { $0.isFirstResponder && $0.text == "" }
        input.insertText("zoom")
        try await awaitElement("Page Zoom, in Website Defaults", in: window)
    }

    func testBackgroundLockClosesPrivateWebsiteSettings() async throws {
        let host = try await HostedBrowser(in: self)
        await host.browser.privacy.setPrivateLock(true)
        let window = try await website(host, page: article(), privateTab: true)
        _ = try await presentedController(UIViewController.self, in: window)

        host.browser.noteBackgrounding()
        host.browser.returnToForeground()
        try await checkLockedWebsite(in: window)
    }

    func testOtherWindowLocksPrivateWebsiteSettings() async throws {
        let host = try await HostedBrowser(in: self)
        let other = host.fixture.launch(sceneID: "other", sharing: host.browser)
        await other.tabManager.finishRestoration()
        let window = try await website(host, page: article(), privateTab: true)
        _ = try await presentedController(UIViewController.self, in: window)

        await other.privacy.setPrivateLock(true)
        try await checkLockedWebsite(in: window)
    }

    private func checkLockedWebsite(in window: UIWindow) async throws {
        try await awaitElement("Private Browsing Is Locked", in: window)
        try await commitDisplay(of: window)
        XCTAssertNil(accessible("Content Blockers", in: window), "Website Settings exposed over the private lock")
        try await awaitCondition("Website Settings dismissed") { window.rootViewController?.presentedViewController == nil }
    }

    func testWebsiteSettingsPanel() async throws {
        let host = try await HostedBrowser(in: self, feedbackPreview: FeedbackPreview())
        let window = try await website(host, page: article(), privateTab: true)
        XCTAssertNil(accessible("Don’t Record", in: window))
        for title in ["Request Desktop Website", "Show protection details", "Report a Problem with This Page"] {
            let row = try await requireElementScrolling(title, in: window)
            XCTAssertTrue(isHittable(row, in: window))
        }
        try await press("Report a Problem with This Page", in: window)
        try await awaitElement("Report a Problem", in: window)
        try await awaitElement("Include Page URL", in: window)
        try await control("What went wrong?", in: window, prefix: true)
        XCTAssertNil(accessible("Attach Current Page Screenshot", in: window))
    }

    func testALinkFromOutsideWaitsForTheOpenReport() async throws {
        let host = try await HostedBrowser(in: self, feedbackPreview: FeedbackPreview())
        let page = try article()
        let window = try await website(host, page: page, privateTab: true)
        _ = try await requireElementScrolling("Report a Problem with This Page", in: window)
        try await press("Report a Problem with This Page", in: window)
        try await navigationBar("Report a Problem", in: window)
        let address = try page.url("/").absoluteString
        try await settledElement(address, in: window)
        await host.scene.receive(BrowserEntry.link("bookmarks"))?.value
        // The window holds the page it was asked for only while the report is up.
        try await awaitCondition("Bookmarks waiting for the report") { host.browser.libraryDestination == .bookmarks }
        try await settledElement(address, in: window) { self.isHittable($0, in: window) }
        try await press("Close", in: window)
        try await navigationBar("Bookmarks", in: window)
    }

    func testSettingsSearchOpensToolbarsOnTheActiveLayout() async throws {
        let host = try await HostedBrowser(in: self) {
            $0.defaults.set(false, forKey: ToolbarOptions.bottomKey)
            $0.defaults.set("tabs,handle,share", forKey: ToolbarButton.key)
            $0.defaults.set("history,downloads,settings", forKey: ToolbarButton.overflowKey)
        }
        let window = try host.mount(.settings(), variant: .init(size: HostedSize.duoInner))
        let search = try await settledElement("Search Settings", in: window) { self.isHittable($0, in: window) }
        XCTAssertFalse(search is UITextField)
        let done = try await awaitElement("Done", in: window)
        // In a cold process the list's first frame sits lower than where it rests.
        let row = try await settledElement("Browser Theme", in: window)
        let inset = row.accessibilityFrame.minY - done.accessibilityFrame.minY
        try await press("Search Settings", in: window)
        let input = try await field(in: window) { $0.isFirstResponder }
        let first = try await arrives("Browser Theme", on: "Settings", in: window)
        let close = try await awaitElement("Close search", in: window)
        XCTAssertEqual(first.accessibilityFrame.minY - done.accessibilityFrame.minY, inset, accuracy: 1)
        XCTAssertEqual(input.accessibilityFrame.midY, close.accessibilityFrame.midY, accuracy: 4)
        input.insertText("toolbar")
        try await press("Toolbar Buttons, in Toolbars & Menus", in: window)
        try await awaitElement("Toolbars & Menus", in: window)
        try await control("Unfolded", in: window, matching: { $0.accessibilityTraits.contains(.selected) })
        try await awaitElement("Contextual Buttons", in: window)
        try await awaitElement("Folded", in: window)
        let preview = try await awaitElement("Toolbar preview", in: window)
        XCTAssertNil(accessible("In More:", in: window, prefix: true))
        XCTAssertTrue(preview.accessibilityValue?.contains("Downloads") == true)
        try await back(from: "Toolbars & Menus", in: window)
        try await press("Close search", in: window)
        try await awaitElement("Search Settings", in: window)
    }

    func testPrivateWebsiteLayoutChoicesStayOutOfSavedSettings() async throws {
        let host = try await HostedBrowser(in: self)
        let browser = host.browser
        let url = try XCTUnwrap(URL(string: "https://layout.example.test/"))
        let tab = browser.tabManager.newTab(isPrivate: true, url: url)
        let window = try host.mount(.siteSettings, variant: .init(size: HostedSize.padPortrait))
        let camera = try await control(SettingsPage.Control.moveButtonsClearOfCamera, in: window, prefix: true)
        try choose("On", from: await menu(XCTUnwrap(camera.accessibilityLabel), in: window))
        try await awaitCondition("Camera clearance on") { tab.siteSettings(url).clearCamera == true }
        try await flip("Request Desktop Website", from: BrowserTab.prefersDesktopSite, in: window)
        let peer = browser.tabManager.newTab(isPrivate: true, select: false, url: url)
        XCTAssertEqual(peer.isDesktopSite, !BrowserTab.prefersDesktopSite)
        XCTAssertEqual(peer.siteSettings(url).clearCamera, true)
        XCTAssertEqual(browser.privacy.site(for: url), SiteSettings())
        XCTAssertEqual(tab.isDesktopSite, !BrowserTab.prefersDesktopSite)
        // Asking for the device's own layout again is a choice, not the default. WebKit's default keeps some sites on
        // mobile, and an unfolded Duo asks about a site without one.
        try await flip("Request Desktop Website", from: !BrowserTab.prefersDesktopSite, in: window)
        XCTAssertEqual(tab.siteSettings(url), SiteSettings(clearCamera: true, desktopUnfolded: BrowserTab.prefersDesktopSite))
    }

    func testWebsiteSettingsNameInheritedValuesAndResetOnlyThisSite() async throws {
        let host = try await HostedBrowser(in: self)
        let window = try await website(host, page: article(), privateTab: true)
        try await awaitElement("Default (100%)", in: window)
        let reset = "Reset This Website"
        let initial = try await awaitElement(reset, in: window)
        XCTAssertTrue(initial.accessibilityTraits.contains(.notEnabled))
        try await flip("Content Blockers", from: true, in: window)
        var taps = 0
        host.browser.haptics.output = { _ in taps += 1 }
        try await press(reset, in: window)
        try await control(reset, in: window, matching: { $0.accessibilityTraits.contains(.notEnabled) })
        XCTAssertEqual(taps, 1, "Reset confirms once after removing the exception")
        try await toggle("Content Blockers", isOn: true, in: window)
        try await control("Protection details apply to all websites", in: window, prefix: true)
    }

    func testSmallHeaderAloneEnablesStartPageReset() async throws {
        let host = try await HostedBrowser(in: self)
        let window = try host.mount(.settings(.startPage), variant: .fastPadPortrait)
        let reset = "Reset Start Page"
        let initial = try await settledElement(reset, in: window)
        XCTAssertTrue(initial.accessibilityTraits.contains(.notEnabled))
        _ = try XCTUnwrap(accessible("Small Header", in: window))
        try await flip("Small Header", from: false, in: window)
        XCTAssertTrue(host.defaults.bool(forKey: "xenon.start.smallHeader"))
        try await press(reset, in: window)
        try await toggle("Small Header", isOn: false, in: window)
        XCTAssertFalse(host.defaults.bool(forKey: "xenon.start.smallHeader"))
    }

    func testBackgroundChoicesOpenWhileReorderingStartSections() async throws {
        let window = try await settings(.startPage)
        try await awaitElement("Start Page", in: window)
        try await press("Background", in: window)
        try await awaitElement("Background", in: window)
        try await awaitElement("Match Theme", in: window)
    }

    func testPrivateThemeOpensSupportForNonSubscribers() async throws {
        let window = try await settings()
        try await press("Private Browsing", in: window)
        try await lockedChoice("Private Theme", on: "Private Browsing", in: window)
    }

    func testOpenThemeGalleryFollowsSignificantTimeChanges() async throws {
        let host = try await HostedBrowser(in: self)
        let window = try host.mount(.settings())
        try await press("Browser Theme", in: window)
        try await awaitElement("Aurora", in: window)
        XCTAssertNil(accessible("Automatic Holiday Themes", in: window))
        host.defaults.set("2026-12-22T12:00:00Z", forKey: "xenon.appearance.previewDate")
        NotificationCenter.default.post(name: UIApplication.significantTimeChangeNotification, object: UIApplication.shared)
        try await awaitElement("Automatic Holiday Themes", in: window)
    }

    func testLockedBrowserThemeOpensSupportWithoutSelectingIt() async throws {
        let host = try await HostedBrowser(in: self) {
            $0.defaults.set("2026-12-27T12:00:00Z", forKey: "xenon.appearance.previewDate")
        }
        let window = try host.mount(.settings())
        try await press("Browser Theme", in: window)
        try await awaitElement("Aurora", in: window)
        for name in ["Automatic Holiday Themes", "Christmas", "Snowfall", "T3 Code"] {
            XCTAssertNil(accessible(name, in: window), name)
        }
        try await lockedChoice("Aurora", on: "Browser Theme", selected: "Default", in: window)
    }

    func testLockedAppIconOpensSupportWithoutChangingTheIcon() async throws {
        let window = try await settings()
        try await press("App Icon", in: window)
        try await awaitElement("Aurora", in: window)
        XCTAssertNil(accessible("Discoveries", in: window))
        try await lockedChoice("Aurora", on: "App Icon", selected: "Xenon", in: window)
    }

    /// The handle stands in for the drag, so VoiceOver and the keyboard get the whole window too.
    func testSettingsOpensFullScreenAgainOnceTheHandleFilledTheWindow() async throws {
        let host = try await HostedBrowser(in: self) { $0.defaults.set("handle,settings", forKey: ToolbarButton.key) }
        let window = try host.mount(.browser, variant: .init(size: HostedSize.padLandscape, fastMotion: true))
        try await press("Settings", in: window)
        try await settledElement("Full Screen", in: window)
        let sheet = try XCTUnwrap(window.rootViewController?.presentedViewController)
        try await press("Full Screen", in: window)
        try await awaitCondition("both halves") {
            XCTAssertNotEqual(sheet.transitionCoordinator?.isAnimated, true, "The sheet must not slide away first")
            return self.accessible("Close", in: window) != nil
        }
        try await settledElement("Exit Full Screen", in: window)
        try await press("Haptics", in: window)
        let page = try await settledElement("Try Haptics", in: window)
        let row = try await settledElement("Haptics", in: window) { $0.accessibilityTraits.contains(.selected) }
        XCTAssertLessThan(row.accessibilityFrame.maxX, page.accessibilityFrame.minX, "The list must stand beside the page")

        try await press("Exit Full Screen", in: window)
        try await settledElement("Full Screen", in: window)
        try await settledElement("Try Haptics", in: window)
        try await press("Full Screen", in: window)
        try await settledElement("Exit Full Screen", in: window)
        try await press("Close", in: window)
        try await awaitCondition("Settings to close") { window.rootViewController?.presentedViewController == nil }
        try await press("Settings", in: window)
        try await settledElement("Exit Full Screen", in: window)

        let kept = try XCTUnwrap(host.defaults.data(forKey: PaneFold.Kept.key), "The choice must outlast the app")
        let next = try await HostedBrowser(in: self) {
            $0.defaults.set("handle,settings", forKey: ToolbarButton.key)
            $0.defaults.set(kept, forKey: PaneFold.Kept.key)
        }
        let relaunched = try next.mount(.browser, variant: .init(size: HostedSize.padLandscape, fastMotion: true))
        try await press("Settings", in: relaunched)
        try await press("Exit Full Screen", in: relaunched)
        try await settledElement("Full Screen", in: relaunched)
        try await press("Done", in: relaunched)
        try await awaitCondition("Settings to close") { relaunched.rootViewController?.presentedViewController == nil }
        try await press("Settings", in: relaunched)
        try await settledElement("Full Screen", in: relaunched)
    }

    /// Both halves share one surface, and iOS puts a plain color over it behind a page that opens from another.
    func testAPageOpenedBesideTheListKeepsTheSurfaceOfBoth() async throws {
        let host = try await HostedBrowser(in: self) {
            $0.defaults.set("handle,settings", forKey: ToolbarButton.key)
            $0.defaults.set(try JSONEncoder().encode(PaneFold.Kept(isExpanded: true)), forKey: PaneFold.Kept.key)
        }
        let window = try host.mount(.browser, variant: .init(size: HostedSize.padLandscape, style: .dark))
        try await press("Settings", in: window)
        try await press("Toolbars & Menus", in: window)
        try await settledElement("Contextual Buttons", in: window)
        let edge = [120, window.bounds.midY].map { CGPoint(x: window.bounds.maxX - 4, y: $0) }
        let surface = try await windowPixels(window, at: edge)
        try await press("Contextual Buttons", in: window)
        try await awaitNoElement("More Toolbar Buttons", in: window)
        _ = try await windowPixels(window, at: edge) { now in
            zip(now, surface).allSatisfy { abs($0.red - $1.red) + abs($0.green - $1.green) + abs($0.blue - $1.blue) < 6 }
        }
    }

    // Exercise the real sheet and its inset list, including the lazy rows below the fold.
    private func visit(_ name: String) async throws -> (UIWindow, CGRect) {
        let host = try await HostedBrowser(in: self) { $0.defaults.set("handle,settings", forKey: ToolbarButton.key) }
        let window = try host.mount(.browser, variant: .init(size: HostedSize.padPortrait))
        try await press("Settings", in: window)
        let before = try await openSettingsRow(name, in: window)
        return (window, before)
    }

    func testSupportUsesTheSelectedThemeBelowTheSky() async throws {
        let host = try await HostedBrowser(in: self)
        let window = try host.mount(NavigationStack {
            SupportSettings().settingsPage("Support Xenon")
        }.browserPalette(.rewind))
        try await settledElement("Restore Purchases", in: window)
        let paper = try await windowPixels(window, at: [CGPoint(x: 20, y: window.bounds.height - 30)])[0]
        // Rewind has warm paper. The purple Support Sky ends above the body.
        XCTAssertGreaterThan(paper.red, paper.blue)
    }

    func testSupportXenonOpensFromSettingsWithoutAnAccount() async throws {
        let (window, before) = try await visit("Support Xenon")
        try await arrives("Thank you!", on: "Support Xenon", in: window)
        for title in ["Restore Purchases", "Manage Subscriptions", "Privacy Policy", "Terms of Use"] {
            let target = try await settledElement(title, in: window)
            XCTAssertGreaterThanOrEqual(target.accessibilityFrame.height, 44, title)
        }
        try await press("Back to Settings", in: window)
        try await arrives("Support Xenon", on: "Settings", in: window, before: before)
    }

    func testWebsiteDefaultsOpensAndReturnsWithoutMoving() async throws {
        let (window, before) = try await visit("Website Defaults")
        try await arrives("Link Previews", on: "Website Defaults", in: window)
        try await back(from: "Website Defaults", in: window)
        try await arrives("Website Defaults", on: "Settings", in: window, before: before)
    }
}
