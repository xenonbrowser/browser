#if XENON_FEATURE_SYNC
import UIKit
import XCTest
@testable import Xenon
@testable import XenonCore

final class SyncHostedTests: HostedView {
    private func settings(keyboard: Bool = false) async throws -> (HostedBrowser, UIWindow) {
        let host = try await HostedBrowser(in: self)
        let work = host.profiles.create(name: "Work")
        await host.scene.select(work)
        XCTAssertEqual(host.browser.profile.id, work)
        let window = try host.mount(.settings(.sync), variant: .init(size: HostedSize.padPortrait, usesLocalKeyboard: !keyboard))
        try await awaitElement("Set Up Xenon Sync", in: window)
        return (host, window)
    }

    // The app's shared preview has a persistent companion. Give this scene its
    // own account and approve only the request made through the mounted guide.
    private func companion(on service: SyncPreview) async throws -> SyncAccount {
        let account = SyncAccount(hosted: .simulated, store: SyncMemoryStore().store, transport: service.transport)
        try await account.signIn(with: .passkey, to: .create, using: service.signIn(as: SyncPreview.owner))
        let kit = try await account.setUp(name: "MacBook")
        try await account.confirmKit(kit.text)
        let id = try await account.device().accountId
        await service.edit(id) {
            $0.name = "Alex Rivera"
            $0.email = "alex@example.test"
        }
        return account
    }

    private func signIn(_ method: String, as name: String, in window: UIWindow) async throws {
        try await press(method, in: window)
        try await answer(name, in: window)
    }

    private func createAccount(in window: UIWindow) async throws {
        try await press("I Already Have an Account", in: window)
        try await press("I’m New Here", in: window)
        try await signIn("Create with Passkey", as: "New Person", in: window)
        try await awaitElement("Save your recovery kit", in: window)
    }

    func testPastedKitFinishesWithoutLoweringTheKeyboard() async throws {
        let (host, window) = try await settings(keyboard: true)
        try await createAccount(in: window)
        try await press("Show the Kit", in: window)
        let shown = try await control("Recovery kit text", in: window, matching: { $0.accessibilityLabel?.isEmpty == false })
        let kit = try XCTUnwrap(shown.accessibilityLabel).trimmingCharacters(in: .newlines)
        let pasteboard = UIPasteboard.general
        let before = pasteboard.changeCount
        try await press("Copy for a Password Manager", in: window)
        let copied = pasteboard.changeCount
        defer {
            if copied != before && pasteboard.changeCount == copied { pasteboard.items = [] }
        }
        try await awaitElement("Recovery kit", in: window)
        let guide = try frontView(in: window)
        let input = try XCTUnwrap(elements(in: guide) { $0 is UITextView }.first as? UITextView)
        XCTAssertTrue(input.becomeFirstResponder())
        try await awaitElement("Hide keyboard", in: window)
        XCTAssertTrue(input.isFirstResponder)
        input.insertText(kit)
        try await awaitElement("You’re all set", in: window)
        XCTAssertNil(host.browser.profile.sync.kit)
    }

    func testSavedKitCountsAsCheckedUntilTheAccountIsDisconnected() async throws {
        let (host, window) = try await settings()
        try await createAccount(in: window)
        let kit = try XCTUnwrap(host.browser.profile.sync.kit)
        try await press("Save to Files", in: window)
        let picker = try await presentedController(UIDocumentPickerViewController.self, in: window)
        // Files itself runs in another process. Answer for it with the file Xenon handed over.
        let file = try XCTUnwrap((picker.value(forKey: "uploadURLs") as? [URL])?.first)
        XCTAssertEqual(file.lastPathComponent, "Xenon Recovery Kit.txt")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), kit.text)
        picker.dismiss(animated: false)
        picker.delegate?.documentPicker?(picker, didPickDocumentsAt: [file])
        try await awaitElement("You’re all set", in: window)
        try await press("Done", in: window)
        try await awaitCondition("Guide closed") { window.rootViewController?.presentedViewController == nil }
        try await awaitElement("Xenon Account", in: window)
        try await awaitElement("Recovery Kit, Checked", in: window)
        try await press("Disconnect account", in: window)
        try await answer("Disconnect, Keep Bookmarks Here", in: window)
        try await awaitElement("Set Up Xenon Sync", in: window)
    }

    /// Someone new needs no email address, and the button they tapped says what it does in its own place.
    func testTourLeadsToAnAccountWithoutMovingItsButtons() async throws {
        let (_, window) = try await settings()
        try await press("Set Up Xenon Sync", in: window)
        try await awaitElement("Save a practice bookmark", in: window)
        let guide = try frontView(in: window)
        let middle = window.convert(window.bounds, to: window.screen.coordinateSpace).midX
        for title in ["Only you can read them", "Three quick steps", "Create your account"] {
            try await activate("Next", in: guide)
            try await settledElement(title, in: guide) { abs($0.accessibilityFrame.midX - middle) <= 1 }
        }
        let started = try await settledElement("Create with Passkey", in: guide).accessibilityFrame
        let next = try await settledElement("Continue with Apple", in: guide).accessibilityFrame
        let other = try await settledElement("Continue with GitHub", in: guide).accessibilityFrame
        XCTAssertEqual(other.midY, next.midY, accuracy: 0.5, "The other ways to sign in share one row")
        try await activate("Create with Passkey", in: guide)
        _ = try await presentedController(UIAlertController.self, in: window)
        let busy = try await settledElement("Signing In", in: guide).accessibilityFrame
        let still = try await settledElement("Continue with Apple", in: guide).accessibilityFrame
        XCTAssertEqual([busy, still], [started, next], "Signing in adds nothing to the page")
        try await answer("New Person", in: window)
        try await awaitElement("Save your recovery kit", in: window)
    }

    func testSkippingAheadInTheTourKeepsThePracticeBookmark() async throws {
        let (_, window) = try await settings()
        try await press("Set Up Xenon Sync", in: window)
        try await press("Save a practice bookmark", in: window)
        let guide = try frontView(in: window)
        let saved = { (star: NSObject) in star.accessibilityValue == "On both devices" }
        try await control("Save a practice bookmark", in: guide, matching: saved)
        // Settings has a button of the same name under the guide.
        try await activate("I Already Have an Account", in: guide)
        for title in ["Welcome back", "Three quick steps", "Only you can read them"] {
            try await settledElement(title, in: guide)
            try await activate("Back", in: guide)
        }
        try await settledElement("Your bookmarks on every device", in: guide)
        try await control("Save a practice bookmark", in: guide, matching: saved)
    }

    func testClosingTheGuideCanDeleteTheNewAccount() async throws {
        let (host, window) = try await settings()
        try await press("Set Up Xenon Sync", in: window)
        try await press("Close", in: window)
        try await awaitCondition("Tour dismissed") { window.rootViewController?.presentedViewController == nil }
        try await createAccount(in: window)
        try await press("Close", in: window)
        try await answer("Delete Account", in: window)
        try await awaitCondition("New account deleted and guide closed") {
            host.browser.profile.sync.stage == .signedOut && window.rootViewController?.presentedViewController == nil
        }
        try await awaitElement("Set Up Xenon Sync", in: window)
    }

    func testStartingOverAfterAnEmailCodeAsksForAPasskey() async throws {
        let (host, window) = try await settings()
        _ = try await companion(on: host.syncPreview)
        try await press("I Already Have an Account", in: window)
        for (name, text) in [("Email address", "alex@example.test"), ("Email code", SyncPreview.code)] {
            let input = try await field(in: window) { $0.accessibilityIdentifier == name || $0.placeholder == name }
            XCTAssertTrue(input.becomeFirstResponder())
            input.insertText(text)
            input.insertText("\n")
        }
        try await press("I Have Neither", in: window)
        try await answer("Erase Account Data, Keep Bookmarks Here", in: window)
        try await answer("Continue with Passkey", in: window)
        try await answer("Decline", in: window)
        let sync = host.browser.profile.sync
        try await awaitCondition("Passkey declined") { sync.work == nil && !sync.needsConfirmation }
        try await awaitElement("Unlock your bookmarks", in: window)
    }

    func testJoinedAccountIsRefusedToAnotherProfile() async throws {
        let (host, window) = try await settings()
        let approver = try await companion(on: host.syncPreview)
        let work = try XCTUnwrap(host.browser.profile.id)
        try await press("I Already Have an Account", in: window)
        try await signIn("Continue with Passkey", as: "Alex Rivera", in: window)
        try await press("Use Another Device", in: window)
        try await awaitElement("Approve this device", in: window)
        let requests = try await approver.pairingRequests()
        let request = try XCTUnwrap(requests.first)
        let accepted = try await approver.answer(request, approving: true)
        XCTAssertTrue(accepted)
        try await press("They Match", in: window)
        try await awaitElement("You’re all set", in: window)
        try await press("Done", in: window)
        try await control("Xenon Account", in: window, matching: { $0.accessibilityLabel == "Alex Rivera" })
        await host.scene.select(nil)
        XCTAssertNil(host.browser.profile.id)
        let other = host.browser.profile.sync
        try await awaitNoElement("Xenon Account", in: window)
        try await press("I Already Have an Account", in: window)
        try await signIn("Continue with Passkey", as: "Alex Rivera", in: window)
        try await awaitElement("Switch to Work", in: window)
        XCTAssertEqual(other.takenBy, work.uuidString)
        try await press("Switch to Work", in: window)
        try await control("Xenon Account", in: window, matching: { $0.accessibilityLabel == "Alex Rivera" })
        XCTAssertEqual(host.browser.profile.id, work)
        XCTAssertEqual(host.browser.profile.sync.stage, .connected)
    }
}
#endif
