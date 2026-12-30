import SwiftUI
import XCTest
@testable import Xenon
import XenonCore

final class ProfileHostedTests: HostedView {
    private let themeRow = "Profile browser theme"
    private let portrait = HostedVariant(size: HostedSize.padPortrait)

    private func browser() async throws -> HostedBrowser {
        try await HostedBrowser(in: self) {
            $0.defaults.set("handle,tabs,settings", forKey: ToolbarButton.key)
            $0.defaults.set(true, forKey: "xenon.appearance.t3Unlocked")
            $0.defaults.set("2026-12-27T12:00:00Z", forKey: "xenon.appearance.previewDate")
        }
    }

    private func openProfiles(_ host: HostedBrowser, variant: HostedVariant, bySearch: Bool = false) async throws -> UIWindow {
        let window = try host.mount(.browser, variant: variant)
        try await press("Settings", in: window)
        if bySearch {
            try await searchSettings("profiles", in: window)
            try await press("Profiles, in Profiles", in: window)
        } else {
            try await openSettingsRow("Profiles", in: window)
        }
        try await awaitElement("Edit Default", in: window)
        return window
    }

    func testManageProfilesFromSettings() async throws {
        let host = try await browser()
        let window = try await openProfiles(host, variant: .fastPadPortrait, bySearch: true)
        try await press("Add profile", in: window)
        try await awaitElement("Choose symbol", in: window)
        let create = try await awaitElement("Create profile", in: window)
        XCTAssertFalse(create.accessibilityTraits.contains(.notEnabled))
        let name = try await field(in: window) { $0.accessibilityIdentifier == "New profile name" }
        XCTAssertTrue(name.becomeFirstResponder())
        name.insertText("Research")
        try await press("Create profile", in: window)
        try await awaitNoElement("New profile name", in: window)
        try await awaitElement("Edit Default", in: window)
        XCTAssertNil(host.browser.profile.id)
        try await press("Switch to Research", in: window)
        try await awaitElement("Switch to Default", in: window)
        try await awaitNoElement("Switch to Research", in: window)
        XCTAssertEqual(host.profiles.identity(host.browser.profile.id).name, "Research")
        try await back(from: "Profiles", in: window)
        try await closeSettings(in: window, searched: true)
        try await press("Tabs", in: window)
        try await press("Tab options", in: window)
        // Both entries are in the same popover. Wait for its layout choices before checking the profile menu.
        try await awaitElement("Tiles", in: window)
        _ = try XCTUnwrap(accessible("Profiles, Research", in: window), "Tab options must follow the active scene profile")
        let options = try await menu("Profiles, Research", in: window)
        XCTAssertTrue(options.contains { $0.title == "Default" && !$0.attributes.contains(.disabled) })
    }

    func testNewProfileOpensTheThemeGalleryWithOnlyDefaultUnlocked() async throws {
        let host = try await HostedBrowser(in: self)
        let window = try host.mount(.settings(.profiles), variant: portrait)
        try await press("Add profile", in: window)
        try await press(themeRow, in: window)
        try await awaitElement("Browser Theme", in: window)
        try await awaitElement("Aurora", in: window)
        XCTAssertNil(accessible("T3 Code", in: window))
        XCTAssertNil(accessible("Private Theme", in: window))
        try await lockedChoice("Aurora", on: "Browser Theme", selected: "Default", in: window)
    }

    private func selectTheme(_ title: String, in window: UIWindow) async throws {
        try await awaitElement("Browser Theme", in: window)
        let gallery = try frontView(in: window)
        let choice = try await control(title, in: gallery, matching: { $0.accessibilityTraits.contains(.button) })
        XCTAssertTrue(HostedAccessibility.activate(choice), title)
        try await control(title, in: gallery, matching: { $0.accessibilityTraits.contains([.button, .selected]) })
        try await awaitElement("Browser Theme", in: window)
    }

    func testActiveProfilePreviewsTheBrowserThemeUntilCancelled() async throws {
        let host = try await browser()
        // The gallery and the sky behind it must commit on the same clock.
        let window = try await openProfiles(host, variant: portrait)
        try await press("Edit Default", in: window)
        let row = try await awaitElement(themeRow, in: window)
        // Sample the browser sky above the editor, outside the sheet and its swatches.
        let bounds = window.bounds
        let points = (1...5).map { CGPoint(x: bounds.width * CGFloat($0) / 6, y: bounds.height * 0.05) }
        XCTAssertGreaterThan(row.accessibilityFrame.minY, bounds.height * 0.05)
        func sky(_ colors: [(red: Int, green: Int, blue: Int)]) -> Int {
            colors.map(\.blue).sorted()[colors.count / 2]
        }
        let original = sky(try await windowPixels(window, at: points))
        func matchesOriginal(_ colors: [(red: Int, green: Int, blue: Int)]) -> Bool {
            abs(sky(colors) - original) < 15
        }
        try await press(themeRow, in: window)
        for title in ["T3 Code", "Default", "T3 Code"] {
            try await selectTheme(title, in: window)
            _ = try await windowPixels(window, at: points) { colors in
                title == "Default" ? matchesOriginal(colors) : sky(colors) < original - 35
            }
        }
        try await back(from: "Browser Theme", in: window)
        try await value(themeRow, equals: "T3 Code", in: window)
        try await press("Cancel", in: window)
        try await awaitNoElement(themeRow, in: window)
        _ = try await windowPixels(window, at: points, matching: matchesOriginal)
        XCTAssertEqual(host.profiles.theme(for: nil), .standard)
    }

    private func mountScene(_ host: HostedBrowser) throws -> UIWindow {
        // The lock is above ProfileScene, so mount the app's enclosing scene with this fixture's catalog.
        try hostWindow(BrowserSceneRoot(profiles: host.profiles)
            .environmentObject(host.scene)
            .environment(\.scenePhase, .active)
            .environment(\.supportStore, host.support), variant: portrait)
    }

    func testQueuedFavoritesLeavesALockedProfileAndAuthenticatesTheDestination() async throws {
        let work = UUID()
        var prompts = 0
        let host = try await HostedBrowser(in: self, prepare: { fixture in
            var catalog = ProfileCatalog()
            catalog.ids = [work]
            catalog.assignments["single"] = work
            catalog.identities = [.init(id: nil, name: "Default", locked: true),
                                  .init(id: work, name: "Work", locked: true)]
            try fixture.write(catalog, key: "browser.profiles.v1")
        }, authenticateOwner: { _ in prompts += 1; return true })
        let source = host.browser
        XCTAssertEqual(source.profile.id, work)
        source.coverProfile()
        let waiting = BrowserApplication.deferredEntries
        defer { BrowserApplication.deferredEntries = waiting }
        let url = BrowserEntry.link("favorites")
        BrowserApplication.deferredEntries = [(url, nil)]
        host.scene.sceneDidBecomeActive(try XCTUnwrap(HostedScene.foreground))
        guard BrowserApplication.deferredEntries.isEmpty else {
            return XCTFail("Favorites is still queued behind the Work lock")
        }
        try await awaitCondition("Favorites reached the original profile") { host.browser.pendingEntry?.url == url }
        XCTAssertTrue(host.browser.profile === host.profiles.original)
        XCTAssertEqual(prompts, 1)
        XCTAssertTrue(source.covered)
        XCTAssertNil(source.pendingEntry)
    }

    func testPendingLinkBeforeParentAppearanceWhenAnotherWindowRemovesLock() async throws {
        try await receiveAfterLockRemoval(withAlternative: false)
    }

    func testDeferredLinkWhenAnotherWindowRemovesLock() async throws {
        try await receiveAfterLockRemoval(withAlternative: true)
    }

    private func receiveAfterLockRemoval(withAlternative: Bool) async throws {
        let page = try LocalPageFixture.panel(fixed: false)
        addTeardownBlock { withExtendedLifetime(page) {} }
        let url = try page.url("/queued")
        // Enable the lock, refuse its removal once, then approve it.
        var decisions = [true, false, true].makeIterator()
        let host = try await HostedBrowser(in: self, authenticateOwner: { _ in decisions.next() ?? false })
        let profiles = host.profiles
        if withAlternative { profiles.create(name: "Work") }
        let receiver = host.browser
        let editor = BrowserScene(profiles: profiles, sessionID: "editor")
        let other = try XCTUnwrap(editor.browser)
        await other.tabManager.finishRestoration()
        XCTAssertFalse(other === receiver)
        XCTAssertTrue(other.profile === receiver.profile)
        let original = profiles.identity(nil)
        var locked = original
        locked.locked = true
        let session = try XCTUnwrap(editor.sessionID)
        let enabled = await profiles.save(locked, replacing: original, in: session)
        XCTAssertTrue(enabled)
        let window = try mountScene(host)
        try await awaitElement("Profile Is Locked", in: window)
        host.scene.receive(url)
        let refused = await profiles.save(original, replacing: locked, in: session)
        XCTAssertFalse(refused)
        XCTAssertTrue(receiver.covered && receiver.isBackgrounded)
        XCTAssertEqual(receiver.pendingEntry?.url, withAlternative ? nil : url)
        XCTAssertNil(accessible("Xenon menu", in: window))
        XCTAssertTrue(receiver.tabManager.tabs.allSatisfy { $0.url == nil })
        XCTAssertEqual(page.count("/queued"), 0)

        // With a direct pending entry, run the child's initial observers without
        // giving BrowserSceneRoot's onAppear a chance to uncover it first.
        if !withAlternative { hostedScene.dismantleWindows() }
        let disabled = await profiles.save(original, replacing: locked, in: session)
        XCTAssertTrue(disabled)
        let active = withAlternative ? window : try host.mount(.browser, variant: portrait)
        try await awaitElement("Xenon menu", in: active)
        if !withAlternative {
            XCTAssertEqual(receiver.tabManager.selectedTab?.url, url, "Initial delivery must not discard the pending link")
        }
        guard !receiver.covered, !receiver.isBackgrounded else {
            return XCTFail("The active receiving window stayed covered or backgrounded after lock removal")
        }
        try await checkQueuedLink(url, in: receiver)
        XCTAssertTrue(host.scene.browser === receiver)
        XCTAssertTrue(receiver.profile === profiles.original)
        XCTAssertTrue(other.tabManager.tabs.allSatisfy { $0.url == nil })
        XCTAssertEqual(page.count("/queued"), 1)
    }

    private func checkQueuedLink(_ url: URL, in receiver: BrowserStore) async throws {
        // WebKit can report navigation completion before publishing the document title.
        try await awaitCondition("Queued link loaded in the receiving window") {
            guard let tab = receiver.tabManager.selectedTab else { return false }
            return tab.url == url && tab.title == "Inbox" && !tab.isLoading
        }
        XCTAssertNil(receiver.pendingEntry)
        XCTAssertEqual(receiver.tabManager.tabs.compactMap(\.url), [url])
    }

    private func lockDefaultProfile(_ fixture: BrowserFixture) throws {
        var catalog = ProfileCatalog()
        catalog.identities = [ProfileIdentity(id: nil, name: "Default", locked: true)]
        try fixture.write(catalog, key: "browser.profiles.v1")
    }

    func testSwitchingFromLockOpensTheIncomingLinkOnlyInTheChosenProfile() async throws {
        let page = try LocalPageFixture.panel(fixed: false)
        addTeardownBlock { withExtendedLifetime(page) {} }
        let url = try page.url("/switch")
        var decisions = [false, true, true].makeIterator()
        let host = try await HostedBrowser(in: self, prepare: lockDefaultProfile,
                                           authenticateOwner: { _ in decisions.next() ?? false })
        let work = host.profiles.create(name: "Work", locked: true)
        let original = host.browser
        original.coverProfile()
        host.scene.receive(url)
        await host.scene.select(work)
        XCTAssertTrue(host.browser === original)
        XCTAssertTrue(host.profiles.isLocked("single"))
        XCTAssertNil(original.pendingEntry)
        XCTAssertEqual(page.count("/switch"), 0)

        await host.scene.select(work)
        let chosen = host.browser
        XCTAssertEqual(chosen.profile.id, work)
        XCTAssertFalse(host.profiles.isLocked("single"))
        let entry = try XCTUnwrap(chosen.pendingEntry, "The link must survive cancellation and reach Work after unlock")
        XCTAssertEqual(entry.url, url)
        XCTAssertTrue(entry.incoming)
        await chosen.tabManager.finishRestoration()
        let tab = try XCTUnwrap(chosen.tabManager.selectedTab)
        guard try await completedNavigation(of: tab, action: { _ = try self.mountScene(host) }) else { return }
        try await checkQueuedLink(url, in: chosen)
        hostedScene.dismantleWindows()
        await host.scene.select(nil)
        XCTAssertTrue(host.browser === original)
        original.returnToForeground()
        XCTAssertNil(original.pendingEntry)
        XCTAssertNil(original.profilePrompt)
        XCTAssertEqual(page.count("/switch"), 1)
    }

    func testLinkArrivingDuringProfileUnlockFollowsTheSwitchWithoutASignInToken() async throws {
        let url = try XCTUnwrap(URL(string: "https://kagi.com/search?q=hello"))
        let incoming = Kagi.signedIn(url, token: "fixture")
        XCTAssertNotEqual(incoming, url)
        weak var scene: BrowserScene?
        let host = try await HostedBrowser(in: self, prepare: lockDefaultProfile, authenticateOwner: { _ in
            scene?.receive(incoming)
            return true
        })
        scene = host.scene
        let work = host.profiles.create(name: "Work", locked: true)
        host.browser.privacy.setAlwaysOpenPrivateTabs(true)
        host.browser.coverProfile()
        await host.scene.select(work)
        XCTAssertEqual(host.browser.profile.id, work)
        let entry = try XCTUnwrap(host.browser.pendingEntry, "Work must receive the link that arrived during unlock")
        XCTAssertEqual(entry.url, url)
        XCTAssertTrue(entry.incoming)
    }

    private func lockedBrowser() async throws -> (HostedBrowser, UIWindow) {
        let host = try await HostedBrowser(in: self) { fixture in
            try self.lockDefaultProfile(fixture)
            fixture.defaults.set(true, forKey: "xenon.appearance.t3Unlocked")
            fixture.defaults.set("T3 Code", forKey: XenonTheme.Collection.themeKey)
            fixture.defaults.set("Dark", forKey: SettingsView.appearanceKey)
            fixture.defaults.set(false, forKey: XenonTheme.Collection.holidaysKey)
        }
        let work = host.profiles.create(name: "Work")
        let other = try XCTUnwrap(host.profiles.assign(work, to: "work"))
        other.profile.defaults.set("Light", forKey: SettingsView.appearanceKey)
        other.profile.defaults.set("Default", forKey: XenonTheme.Collection.themeKey)
        other.profile.defaults.set(false, forKey: XenonTheme.Collection.holidaysKey)
        await other.tabManager.finishRestoration()
        let window = try mountScene(host)
        try await checkLock(in: window)
        return (host, window)
    }

    private func canvas(in window: UIWindow) async throws -> (red: Int, green: Int, blue: Int) {
        try await windowPixels(window, at: [CGPoint(x: window.bounds.width * 0.09, y: window.bounds.height * 0.375)])[0]
    }

    private func checkLock(in window: UIWindow) async throws {
        try await awaitElement("Profile Is Locked", in: window)
        try await control("Unlock with", in: window, prefix: true)
        let pixel = try await canvas(in: window)
        XCTAssertLessThan(max(pixel.red, pixel.green, pixel.blue), 60)
        XCTAssertLessThan(pixel.blue - pixel.red, 20)
    }

    func testDisconnectRemovesThePrivacyShield() async throws {
        let host = try await browser()
        let window = try hostWindow(Color.clear)
        let scene = try XCTUnwrap(window.windowScene)
        let key = scene.session.persistentIdentifier
        let prior = BrowserScene.disconnected[key]
        defer { BrowserScene.disconnected[key] = prior }
        host.scene.installShield(in: window)
        let cover = try XCTUnwrap(window.subviews.last)
        XCTAssertTrue(cover.accessibilityViewIsModal)
        host.scene.sceneDidDisconnect(scene)
        XCTAssertNil(cover.superview)
    }

    /// Folding the Duo while Xenon presented its first screen left the window sideways.
    func testWindowTakesTheSizeItsSceneReachedDuringAPresentation() async throws {
        guard #available(iOS 26, *) else { throw XCTSkip("The Duo runs iOS 27") }
        let window = try hosting(UIViewController())
        let restoreKey = makingKey(window)
        defer { restoreKey() }
        let scene = try XCTUnwrap(window.windowScene)
        let size = window.bounds.size
        // UIKit keeps a frame set on the window as the app's choice. The layer stands for the size UIKit itself got wrong.
        window.layer.frame.size = CGSize(width: size.height, height: size.width)
        let screen = UIViewController()
        screen.modalPresentationStyle = .fullScreen
        try XCTUnwrap(window.rootViewController).present(screen, animated: true)
        XCTAssertNotNil(screen.transitionCoordinator, "The screen must still be arriving")
        let delegate: any UIWindowSceneDelegate = BrowserScene()
        delegate.windowScene?(scene, didUpdateEffectiveGeometry: scene.effectiveGeometry)
        try await awaitCondition("The screen arrived") {
            screen.viewIfLoaded?.window === window && screen.transitionCoordinator == nil
        }
        XCTAssertEqual(window.bounds.size, size)
        XCTAssertTrue(window.isKeyWindow)
    }

    func testLockedProfileKeepsItsThemeAndAppearance() async throws {
        let (host, window) = try await lockedBrowser()
        let menu = try await settledElement("Profiles, Default", in: window)
        let y = window.convert(menu.accessibilityFrame, from: nil).midY
        let colors = try await windowPixels(window, at: [CGPoint(x: 20, y: y - 100), CGPoint(x: 20, y: y)])
        XCTAssertEqual(colors[0].red, colors[1].red, accuracy: 4)
        XCTAssertEqual(colors[0].blue, colors[1].blue, accuracy: 4)
        let scene = try XCTUnwrap(window.windowScene)
        host.scene.sceneDidEnterBackground(scene)
        host.scene.sceneDidBecomeActive(scene)
        try await checkLock(in: window)
    }

    func testLeavingALockedProfileShowsTheOtherProfilesTheme() async throws {
        let (host, window) = try await lockedBrowser()
        try choose("Work", from: await menu("Profiles, Default", in: window))
        try await awaitNoElement("Profile Is Locked", in: window)
        try await awaitElement("Xenon menu", in: window)
        XCTAssertEqual(host.profiles.identity(host.browser.profile.id).name, "Work")
        let pixel = try await canvas(in: window)
        XCTAssertGreaterThan(min(pixel.red, pixel.green, pixel.blue), 180)
    }

    func testChooseBrowserThemeWhenCreatingAndEditingAProfile() async throws {
        let host = try await browser()
        let window = try host.mount(.settings(.profiles), variant: .fastPadPortrait)
        func chooseTheme(_ title: String) async throws {
            try await press(themeRow, in: window)
            try await selectTheme(title, in: window)
            try await back(from: "Browser Theme", in: window)
            try await value(themeRow, equals: title, in: window)
        }
        try await press("Add profile", in: window)
        try await chooseTheme("T3 Code")
        try await press("Create profile", in: window)
        try await awaitNoElement(themeRow, in: window)
        try await awaitElement("Switch to Profile 2", in: window)
        try await press("Edit Profile 2", in: window)
        try await value(themeRow, equals: "T3 Code", in: window)
        try await chooseTheme("Default")
        try await press("Save profile", in: window)
        try await awaitNoElement(themeRow, in: window)
        try await press("Edit Profile 2", in: window)
        try await value(themeRow, equals: "Default", in: window)
    }

    func testEditProfileSymbolAndShowItInTheAddressBar() async throws {
        let host = try await browser()
        host.profiles.create(name: "Work")
        let window = try await openProfiles(host, variant: .fastPadPortrait)
        try await awaitElement("Switch to Work", in: window)
        try await flip("Show Profile Icon in Address Bar", from: false, in: window)
        try await press("Edit Default", in: window)
        try await press("Choose symbol", in: window)
        let search = try await field(in: window) { $0 is UISearchTextField }
        XCTAssertTrue(search.becomeFirstResponder())
        search.insertText("airplane")
        try await press("airplane", in: window)
        try await awaitCondition("Symbol search dismissed") { search.window == nil }
        try await press("Save profile", in: window)
        try await awaitNoElement("Save profile", in: window)
        try await awaitElement("Edit Default", in: window)
        try await back(from: "Profiles", in: window)
        try await awaitElement("Search Settings", in: window)
        try await closeSettings(in: window)
        try await value("Address bar profile", equals: "Default, airplane", in: window)
        try await press("Address bar profile", in: window)
        try await awaitElement("Profile settings", in: window)
    }
}
