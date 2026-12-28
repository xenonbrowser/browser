#if !SWIFT_PACKAGE && os(iOS)
import Combine
import Foundation
import os
import PassKit
import UIKit
import WebKit
import XCTest
@testable import Xenon

@MainActor
final class DownloadStoreTests: XCTestCase {
    private func heldDownload(started: XCTestExpectation, release: DispatchSemaphore) throws -> LocalPageFixture {
        try LocalPageFixture { _ in
            started.fulfill()
            if release.wait(timeout: .now() + 15) != .success { XCTFail("Transfer was never released") }
            return ("application/octet-stream", Data("file".utf8))
        }
    }

    func testDisposingADownloadWithoutReconnectReleasesItsDelegate() async throws {
        let started = expectation(description: "Transfer reached the local origin")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let local = try heldDownload(started: started, release: release)
        weak var delegate: DownloadStore?
        do {
            let (store, view) = anonymousDownloads(reconnect: false)
            delegate = store
            let accepted = await store.begin(URLRequest(url: try local.url("/file")), in: view)
            XCTAssertTrue(accepted)
            await fulfillment(of: [started], timeout: 10)
            let task = try XCTUnwrap(store.transfers.first?.background)
            await store.dispose()
            release.signal()
            try await rendered("Transfer finished") { task.state == .completed }
            XCTAssertEqual((task.error as? URLError)?.code, .cancelled)
        }
        try await rendered("URLSession released its download delegate") { delegate == nil }
    }

    func testRemovingAnInactiveProfileCancelsItsRunningDownload() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let started = expectation(description: "Transfer reached the local origin")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let local = try heldDownload(started: started, release: release)
        let original = await fixture.browser()
        let profiles = BrowserProfiles(original: original.profile, support: fixture.directory)
        let id = profiles.create(name: "Download")
        let other = try XCTUnwrap(profiles.assign(id, to: "single"))
        await other.tabManager.finishRestoration()
        let request = URLRequest(url: try local.url("/held"))
        let view = try XCTUnwrap(other.tabManager.selectedTab?.displayWebView())
        let accepted = await other.profile.downloads.begin(request, in: view)
        XCTAssertTrue(accepted)
        await fulfillment(of: [started], timeout: 10)
        let session = other.profile.downloads.sessionID
        XCTAssertFalse(other.profile.downloads.transfers.isEmpty)
        XCTAssertTrue(profiles.assign(nil, to: "single") === original)
        let removed = await profiles.delete(id, from: "single")
        XCTAssertNotEqual(removed, .refused)
        // This test still holds the profile's web view, so cleanup keeps owning the cancelled session.
        XCTAssertTrue(profiles.downloads(for: session) === other.profile.downloads)
        XCTAssertTrue(other.profile.downloads.transfers.isEmpty)
        XCTAssertTrue(original.profile.downloads.files.isEmpty)
    }

    /// A process can stop after saving the removal marker and before disposing the profile's background session.
    func testInterruptedProfileRemovalOwnsItsSessionUntilRestartErasesIt() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let original = await fixture.browser()
        let profiles = BrowserProfiles(original: original.profile, support: fixture.directory)
        let removed = profiles.create(name: "Removed")
        let sibling = profiles.create(name: "Kept")
        let files = try [removed, sibling].map(fixture.profileFile)
        // Save the catalog exactly as removal does, then stop before the session is disposed.
        let key = "browser.profiles.v1"
        var catalog = try XCTUnwrap(JSONSerialization.jsonObject(
            with: XCTUnwrap(fixture.defaults.data(forKey: key))) as? [String: Any])
        catalog["ids"] = [sibling.uuidString]
        catalog["identities"] = (catalog["identities"] as? [[String: Any]])?.filter { $0["id"] as? String != removed.uuidString }
        catalog["removing"] = [removed.uuidString]
        fixture.defaults.set(try JSONSerialization.data(withJSONObject: catalog), forKey: key)

        let restarted = BrowserProfiles(original: original.profile, support: fixture.directory) { _ in
            KagiSession(read: { nil }, write: { _ in })
        }
        let session = DownloadStore.identifier(for: removed)
        // The system can relaunch Xenon for the removed session's events before cleanup runs.
        let owner = try XCTUnwrap(restarted.downloads(for: session), "Cleanup must keep owning the removed profile's session")
        var completed = false
        owner.backgroundCompletion = { completed = true }
        let erased = await restarted.retryRemovals().value
        XCTAssertTrue(erased)
        XCTAssertTrue(completed, "Disposing the removed session must complete its background events")
        XCTAssertNil(restarted.cleanup)
        XCTAssertNil(restarted.downloads(for: session))
        XCTAssertNil(restarted.resolve(removed.uuidString))
        XCTAssertNil(restarted.assign(removed, to: "single"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: files[0].path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[1].path))
        XCTAssertEqual(try fixture.removalMarkers(), [])
    }

    func testDownloadInANewWindowReturnsToTheOpener() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let bytes = Data("invoice".utf8)
        let local = try LocalPageFixture { path in
            if path == "/invoice.bin" { return ("application/octet-stream", bytes) }
            return ("text/html", Data("<a target='_blank' href='/invoice.bin'>Invoice</a>".utf8))
        }
        let downloads = DownloadStore(directory: fixture.directory.appending(path: "Downloads"))
        let browser = fixture.launch(downloads: downloads)
        let tabs = browser.tabManager
        await tabs.finishRestoration()
        await browser.privacy.prepareContentRules()
        let source = try XCTUnwrap(tabs.selectedTab)
        let view = source.displayWebView()
        let page = try local.url()
        await completedNavigation(of: source) { source.load(page) }
        view.configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        let neighbor = tabs.newTab(select: false, url: try local.url("/other"))
        try await observeDownload(downloads, in: source, returningTo: page, from: local, path: "/invoice.bin") {
            _ = try await view.evaluateJavaScript("document.querySelector('a').click()")
        }
        let file = try XCTUnwrap(downloads.completed)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        XCTAssertEqual(tabs.tabs.map(\.id), [source.id, neighbor.id])
        XCTAssertTrue(tabs.selectedTab === source)
        XCTAssertTrue(tabs.undoTabs.isEmpty)
    }

    func testAnonymousDownloadPublishesOnceWithoutForwardingTheReferringPage() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let bytes = Data("complete file".utf8)
        let local = try LocalPageFixture { path in
            if path == "/notes.txt" { return ("application/octet-stream", bytes) }
            if path == "/search" { return ("text/html", Data("<form action='/article'><input name='q' value='cats'></form>".utf8)) }
            return ("text/html", Data("<a download href='/notes.txt'>Download</a>".utf8))
        }
        let downloads = DownloadStore(directory: fixture.directory.appending(path: "Downloads"))
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        let search = try local.url("/search"), page = try local.url("/article?q=cats")
        await completedNavigation(of: tab) { tab.load(search) }
        guard await completedNavigation(of: tab, action: {
            view.evaluateJavaScript("document.forms[0].submit()", completionHandler: nil)
        }) else { return }
        try await observeDownload(downloads, in: tab, returningTo: page, from: local, path: "/notes.txt") {
            _ = try await view.evaluateJavaScript("document.querySelector('a').click()")
        }
        let file = try XCTUnwrap(downloads.completed)
        XCTAssertEqual(file.lastPathComponent, "notes.txt")
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        await downloads.refresh()
        XCTAssertEqual(downloads.files, [file])
        XCTAssertEqual(local.count("/notes.txt"), 1)
        XCTAssertFalse(local.sentCookieOrReferrer("/notes.txt"), "An anonymous background request must omit page identity")
    }

    /// A pass's type has no file extension of its own in iOS, so a server that names it only by type must still
    /// leave a pass in Downloads, whether WebKit keeps a one-shot link or the system session takes a plain one.
    func testPassNamedOnlyByItsTypeIsSavedAsAPassOnBothDownloadPaths() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        // Over WebKit's 512-byte sniffing window, as a signed pass always is, so the type decides at once.
        let pass = Data(repeating: 0x50, count: 1024)
        let local = try LocalPageFixture { path in
            if path.hasPrefix("/boarding") { return ("application/vnd.apple.pkpass", pass) }
            return ("text/html", Data("<a download href='/boarding'>Pass</a>".utf8))
        }
        let downloads = DownloadStore(directory: fixture.directory.appending(path: "Downloads"))
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let view = tab.displayWebView()
        let page = try local.url("/trip")
        await completedNavigation(of: tab) { tab.load(page) }
        let oneShot = "/boarding?ticket=one-shot"
        try await observeDownload(downloads, in: tab, returningTo: page, from: local, path: oneShot) {
            tab.load(try local.url(oneShot))
        }
        XCTAssertEqual(downloads.completed?.lastPathComponent, "boarding.pkpass")
        downloads.completed = nil
        try await observeDownload(downloads, in: tab, returningTo: page, from: local, path: "/boarding") {
            _ = try await view.evaluateJavaScript("document.querySelector('a').click()")
        }
        XCTAssertEqual(downloads.completed?.lastPathComponent, "boarding 2.pkpass")
        XCTAssertEqual(local.count(oneShot), 1, "WebKit must not replay a one-shot address")
        XCTAssertFalse(local.sentCookieOrReferrer("/boarding"))
    }

    /// Only a pass Wallet accepts reaches Wallet's sheet, and only through it: a device without Wallet, an event, a
    /// contact and any other file open the system preview, and a broken or removed pass says why instead.
    func testOpeningADownloadHandsOnlyAValidPassToWalletsSheet() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        func saved(_ name: String, _ text: String) throws -> URL {
            let file = fixture.directory.appending(path: name)
            try Data(text.utf8).write(to: file)
            return file
        }
        let signed = Data("signed pass".utf8)
        let pass = try saved("boarding.pkpass", "signed pass")
        let broken = try saved("broken.pkpass", "unsigned pass")
        let removed = fixture.directory.appending(path: "removed.pkpass")
        let event = try saved("invite.ics", "BEGIN:VCALENDAR\r\nBEGIN:VEVENT\r\nSUMMARY:Fixture\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n")
        let contact = try saved("card.vcf", "BEGIN:VCARD\r\nVERSION:3.0\r\nFN:Fixture Person\r\nEND:VCARD\r\n")
        let notes = try saved("notes.txt", "notes")
        let checked = OSAllocatedUnfairLock(initialState: [Data]())
        // Stands in for PassKit's signature check, which runs off the main actor: it accepts only the signed bytes.
        let validate: @Sendable (Data) throws -> sending String = { data in
            XCTAssertFalse(Thread.isMainThread, "A pass's signature is checked off the main thread")
            checked.withLock { $0.append(data) }
            guard data == signed else { throw PKPassKitError(.invalidDataError) }
            return "Wallet sheet"
        }
        func opening(_ file: URL, canAddPasses: Bool = true) async -> String {
            switch await DownloadOpening.of(file, canAddPasses: canAddPasses, validate: validate) {
            case .preview(let shown): "preview " + shown.lastPathComponent
            case .wallet(let sheet): sheet
            case .failed(let reason): reason
            }
        }

        let walletOpened = await opening(pass)
        XCTAssertEqual(walletOpened, "Wallet sheet")
        let withoutWallet = await opening(pass, canAddPasses: false)
        XCTAssertEqual(withoutWallet, "preview boarding.pkpass")
        let rejected = await opening(broken)
        XCTAssertEqual(rejected, "This file isn’t a valid Wallet pass.")
        let gone = await opening(removed)
        XCTAssertEqual(gone, "The pass is no longer in Downloads.")
        for file in [event, contact, notes] {
            let shown = await opening(file)
            XCTAssertEqual(shown, "preview " + file.lastPathComponent)
        }
        XCTAssertEqual(checked.withLock { $0 }, [signed, Data("unsigned pass".utf8)],
                       "Only a pass on a device with Wallet is checked")
        XCTAssertEqual(AddableFile(file: event)?.action?.title, "Add to Calendar")
        XCTAssertEqual(AddableFile(file: contact)?.action?.title, "Add to Contacts")
        XCTAssertNil(AddableFile(file: notes))
        XCTAssertNil(AddableFile(file: URL(filePath: "trip.pkpasses"))?.action, "No public API opens a pass bundle")
    }

    /// A calendar or contact served under another name keeps its type, so it still offers to be added.
    func testEventAndContactServedUnderAnotherNameKeepTheirType() {
        XCTAssertEqual(AddableFile.name("invite", mimeType: "text/calendar"), "invite.ics")
        XCTAssertEqual(AddableFile.name("invite.txt", mimeType: "TEXT/CALENDAR"), "invite.txt.ics")
        XCTAssertEqual(AddableFile.name("card.vcard", mimeType: "text/x-vcard"), "card.vcard")
        XCTAssertEqual(AddableFile.name("trip", mimeType: "application/vnd.apple.pkpasses"), "trip.pkpasses")
        XCTAssertEqual(AddableFile.name("invite.ics", mimeType: "application/octet-stream"), "invite.ics")
    }

    private func anonymousDownloads(reconnect: Bool = true) -> (DownloadStore, WKWebView) {
        let store = DownloadStore(directory: makeTemporaryDirectory(), journal: makeIsolatedDefaults())
        if reconnect {
            addTeardownBlock { await store.dispose() }
            store.reconnect()
        } else {
            addTeardownBlock { [weak store] in await store?.dispose() }
        }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        return (store, WKWebView(frame: .zero, configuration: configuration))
    }

    private func download(_ name: String, from local: LocalPageFixture, into store: DownloadStore,
                          in view: WKWebView, referringTo page: URL? = nil) async throws {
        var request = URLRequest(url: try local.url("/" + name))
        request.setValue(page?.absoluteString, forHTTPHeaderField: "Referer")
        store.completed = nil
        let finished = expectation(description: "Download saved or refused")
        let observer = store.$completed.combineLatest(store.$transfers)
            .first { file, transfers in
                // A refusal handed to WebKit is published before its replacement transfer starts.
                file != nil || transfers.contains { $0.failure != nil && ($0.background == nil || !$0.needsWebKit) }
            }
            .sink { _ in finished.fulfill() }
        defer { observer.cancel() }
        let accepted = await store.begin(request, in: view)
        guard accepted else { return XCTFail("The request should start anonymously") }
        await fulfillment(of: [finished], timeout: 15)
    }

    private func checkSavedNames(_ cases: [(String, String)]) async throws {
        let bytes = Data("file".utf8)
        let local = try LocalPageFixture { _ in ("application/octet-stream", bytes) }
        let (store, view) = anonymousDownloads()
        for (suggested, expected) in cases {
            try await download(suggested, from: local, into: store, in: view)
            XCTAssertEqual(store.completed?.lastPathComponent, expected, store.transfers.first?.failure ?? "")
            if let file = store.completed { XCTAssertEqual(try Data(contentsOf: file), bytes) }
            for transfer in store.transfers { store.cancel(transfer) }
        }
    }

    func testSavedNamesFitIncludingTheCopyNumber() async throws {
        let limit = String(repeating: "a", count: 251) + ".txt"
        let emoji = "👩🏽‍💻"
        try await checkSavedNames([
            ("long" + limit, "long" + String(repeating: "a", count: 247) + ".txt"),
            (limit, limit), (limit, String(repeating: "a", count: 249) + " 2.txt"),
            (String(repeating: "界", count: 90) + ".txt", String(repeating: "界", count: 83) + ".txt"),
            (String(repeating: emoji, count: 18) + ".txt", String(repeating: emoji, count: 16) + ".txt"),
            ("a." + String(repeating: "x", count: 260), "a." + String(repeating: "x", count: 253))
        ])
    }

    func testDotfilesRemainVisibleInDownloads() async throws {
        // URLSession can strip initial dots itself. Exercise WebKit's suggested names verbatim too.
        XCTAssertEqual(AddableFile.name(".payload"), "payload")
        XCTAssertEqual(AddableFile.name("..."), "Download")
        let local = try LocalPageFixture { _ in ("application/octet-stream", Data("file".utf8)) }
        let (store, view) = anonymousDownloads()
        try await download("\u{200F}..payload", from: local, into: store, in: view)
        let file = try XCTUnwrap(store.completed)
        XCTAssertEqual(file.lastPathComponent, "payload")
        await store.refresh()
        XCTAssertEqual(store.files, [file])
        if TestStorage.recordsProtection {
            XCTAssertEqual(try TestStorage.recordedProtection(file), .completeUnlessOpen)
        }
    }

    func testLoopbackHTTPStaysWithWebKitOutsideTheFixtureServer() async throws {
        let (store, view) = anonymousDownloads()
        let request = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1/file")))
        let accepted = await store.begin(request, in: view)
        XCTAssertFalse(accepted)
        XCTAssertTrue(store.transfers.isEmpty)
    }

    func testSavedNamesExposeTheRealExtension() async throws {
        try await checkSavedNames([
            ("invoice\u{202E}fdp.exe", "invoicefdp.exe"),
            ("عربي\u{200E}עברית\u{2067}👩🏽‍💻\u{2069}\u{7}.txt", "عربيעברית👩🏽‍💻.txt"),
            ("\u{200F}\u{202A}\u{202C}", "Download")
        ])
    }

    func testForbiddenDownloadUsesThePageRequestOnlyForThatFile() async throws {
        let bytes = Data("file".utf8)
        let local = try LocalPageFixture(requiresReferrer: "/notes.txt") { _ in ("application/octet-stream", bytes) }
        let (store, view) = anonymousDownloads()
        let page = try local.url("/article")
        try await download("notes.txt", from: local, into: store, in: view, referringTo: page)
        XCTAssertEqual(local.count("/notes.txt"), 2)
        XCTAssertTrue(local.sentReferrer("/notes.txt"))
        let saved = try XCTUnwrap(store.completed)
        XCTAssertEqual(try Data(contentsOf: saved), bytes)
        try await download("other.txt", from: local, into: store, in: view, referringTo: page)
        XCTAssertFalse(local.sentReferrer("/other.txt"))
        XCTAssertEqual(store.completed?.lastPathComponent, "other.txt")
    }

    func testRepeatedForbiddenStopsWithoutSavingTheErrorPage() async throws {
        let local = try LocalPageFixture(forbids: "/denied.txt") { _ in ("text/html", Data("Denied".utf8)) }
        let (store, view) = anonymousDownloads()
        try await download("denied.txt", from: local, into: store, in: view)
        XCTAssertEqual(local.count("/denied.txt"), 2)
        XCTAssertEqual(store.transfers.first?.failure, "The site refused this download.")
        await store.refresh()
        XCTAssertTrue(store.files.isEmpty)
    }

    func testFormsAndAuthenticatedDownloadsStayWithWebKit() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let downloads = DownloadStore(directory: fixture.directory.appending(path: "Downloads"))
        let view = WKWebView()
        var request = URLRequest(url: URL(string: "https://files.example/receipt.pdf")!)
        request.httpMethod = "POST"
        let form = await downloads.begin(request, in: view)
        XCTAssertFalse(form)
        request.httpMethod = "GET"
        request.setValue("session=fixture", forHTTPHeaderField: "Cookie")
        let session = await downloads.begin(request, in: view)
        XCTAssertFalse(session)
        XCTAssertTrue(downloads.transfers.isEmpty)
    }

    func testReconnectedFailuresHaveNamesEvenAtTheSiteRoot() async {
        let journal = makeIsolatedDefaults()
        let downloads = DownloadStore(directory: makeTemporaryDirectory(), journal: journal)
        journal.set(["https://a.test": "Offline", "https://b.test/": "Offline"], forKey: downloads.sessionID)
        downloads.reconnect()
        XCTAssertEqual(downloads.transfers.map(\.name), ["Download", "Download"])
        await downloads.dispose()
    }

    func testFinishingWithoutADestinationLeavesADismissibleFailure() async throws {
        let local = try LocalPageFixture { _ in ("application/octet-stream", Data([1])) }
        let downloads = DownloadStore(directory: makeTemporaryDirectory())
        let view = WKWebView()
        let download = await view.startDownload(using: URLRequest(url: try local.url("/file")))
        downloads.track(download)
        // Deliver completion before WebKit can request a destination.
        downloads.downloadDidFinish(download)
        let item = try XCTUnwrap(downloads.transfers.first)
        XCTAssertNotNil(item.failure)
        _ = await download.cancel()
        downloads.cancel(item)
        XCTAssertTrue(downloads.transfers.isEmpty)
    }

    func testPublicationFailureSurvivesRelaunch() async throws {
        let site = try await SignedInSite(self)
        // Files can take the reserved name before WebKit hands over the temporary file.
        let observer = site.downloads.$transfers.compactMap { $0.first?.destination }.first().sink { file in
            XCTAssertTrue(FileManager.default.createFile(atPath: file.path, contents: Data([1])))
        }
        defer { observer.cancel() }
        let item = try await site.refusal { try await site.tapLink() }
        let file = try XCTUnwrap(item.destination)
        XCTAssertEqual(try Data(contentsOf: file), Data([1]))
        let failure = try XCTUnwrap(item.failure)
        await site.downloads.dispose()
        site.relaunchDownloads()
        XCTAssertEqual(site.downloads.transfers.first?.failure, failure)
        await site.downloads.dispose()
    }

    /// WebKit answers a site's challenge from its own memory after the policy decision, so nothing in the request shows
    /// that the file needs a sign-in. WebKit takes over once the site refuses the anonymous transfer.
    func testSignInChallengeFinishesWithWebKitsCredentials() async throws {
        let site = try await SignedInSite(self)
        var challenged: DownloadStore.Transfer?
        let observer = site.downloads.$transfers.sink { transfers in
            if let item = transfers.first, item.background != nil, item.needsWebKit { challenged = item }
        }
        defer { observer.cancel() }
        try await site.save(self) { try await site.tapLink() }
        let failed = try XCTUnwrap(challenged, "The background transfer must leave finishing before WebKit retries")
        XCTAssertFalse(failed.finishing)
        XCTAssertNotNil(failed.failure)
        XCTAssertEqual(site.local.signedInRequests(site.file).first, false, "The background transfer must stay anonymous")
        XCTAssertEqual(site.local.signedInRequests(site.file).last, true)
    }

    func testLaterDownloadFromAChallengingSiteStaysWithWebKit() async throws {
        let site = try await SignedInSite(self)
        try await site.save(self) { try await site.tapLink() }
        let earlier = site.local.signedInRequests(site.file).count
        try await site.save(self) { try await site.tapLink() }
        XCTAssertEqual(site.local.signedInRequests(site.file).dropFirst(earlier), [true])
    }

    func testChallengedDownloadStillRetriesInWebKitAfterRelaunch() async throws {
        let site = try await SignedInSite(self, signsIn: false)
        _ = try await site.refusal { try await site.tapLink() }
        await site.downloads.dispose()
        try await site.visit(self, signingIn: true)
        site.relaunchDownloads()
        let item = try XCTUnwrap(site.downloads.transfers.first)
        try await site.save(self) { site.downloads.retry(item) }
        XCTAssertEqual(site.local.signedInRequests(site.file).last, true)
    }

    /// Without a sign-in WebKit receives the site's refusal page, which must never be saved under the file's name.
    func testRetryWithoutASignInReportsTheRefusalAndSavesNothing() async throws {
        let site = try await SignedInSite(self, signsIn: false)
        let item = try await site.refusal { try await site.tapLink() }
        let refused = try await site.refusal { site.downloads.retry(item) }
        XCTAssertNotNil(refused.retryRequest)
        await site.downloads.refresh()
        XCTAssertEqual(site.downloads.files, [])
    }

    /// The body of a failed response is an error page, not the file.
    func testSiteThatForbidsTheSignedInRequestSavesNothing() async throws {
        let site = try await SignedInSite(self, forbidsFile: true)
        let item = try await site.refusal { try await site.tapLink() }
        XCTAssertEqual(site.local.signedInRequests(site.file).last, true)
        XCTAssertNotNil(item.retryRequest)
        await site.downloads.refresh()
        XCTAssertEqual(site.downloads.files, [])
    }

    /// WebKit's downloads end with Xenon, so one that was running has to come back as a failure.
    func testRetryInterruptedByQuittingIsOfferedUntilItFinishes() async throws {
        let site = try await SignedInSite(self, signsIn: false)
        site.downloads.retry(try await site.refusal { try await site.tapLink() })
        await site.downloads.dispose()
        try await site.visit(self, signingIn: true)
        site.relaunchDownloads()
        let item = try XCTUnwrap(site.downloads.transfers.first)
        try await site.save(self) { site.downloads.retry(item) }
        XCTAssertEqual(site.local.signedInRequests(site.file).last, true)
        await site.downloads.dispose()
        site.relaunchDownloads()
        XCTAssertTrue(site.downloads.transfers.isEmpty)
    }

    /// An older Xenon rewrites the failure without knowing that the earlier one needed WebKit.
    func testFailureRecordedByAnOlderVersionRetriesWithoutTheSignIn() async throws {
        let site = try await SignedInSite(self, signsIn: false)
        let item = try await site.refusal { try await site.tapLink() }
        await site.downloads.dispose()
        site.fixture.defaults.set([try XCTUnwrap(item.original).absoluteString: "Offline"], forKey: site.downloads.sessionID)
        site.relaunchDownloads()
        XCTAssertEqual(site.downloads.transfers.map(\.needsWebKit), [false])
    }

    /// A download WebKit started has only its page to say which session it belongs to, however often it is retried.
    func testSignInAfterARefusedRetryFinishesTheNextRetry() async throws {
        let site = try await SignedInSite(self, signsIn: false)
        site.downloads.cancel(try await site.refusal { try await site.tapLink() })
        let item = try await site.refusal { try await site.tapLink() }
        XCTAssertNil(item.original, "WebKit owns a later download from this site")
        let refused = try await site.refusal { site.downloads.retry(item) }
        try await site.visit(self, signingIn: true)
        try await site.save(self) { site.downloads.retry(refused) }
        XCTAssertEqual(site.local.signedInRequests(site.file).last, true)
    }

    /// A retry can fail before WebKit has a download to hold its request, as it does with no connection.
    func testRetryThatNeverReachesTheSiteCanBeRetriedAgain() async throws {
        let site = try await SignedInSite(self)
        try await site.save(self) { try await site.tapLink() }
        site.offline.withLock { $0 = true }
        let item = try await site.refusal { try await site.tapLink() }
        let unreached = try await site.refusal { site.downloads.retry(item) }
        site.offline.withLock { $0 = false }
        try await site.save(self) { site.downloads.retry(unreached) }
    }

    /// A page behind synthetic HTTP authentication, open in a tab whose WebKit store holds the sign-in.
    @MainActor
    private final class SignedInSite {
        let file = "/notes.txt"
        let offline = OSAllocatedUnfairLock(initialState: false)
        let fixture: BrowserFixture
        let local: LocalPageFixture
        private(set) var downloads: DownloadStore
        private var browser: BrowserStore
        private let tab: BrowserTab
        private let page: URL
        private let profile = UUID()
        /// WebKit never uses a sign-in for downloads from a store that only lives in memory.
        private let data: WKWebsiteDataStore
        private let window: UIWindow
        private let bytes = Data("signed in file".utf8)

        init(_ test: XCTestCase, signsIn: Bool = true, forbidsFile: Bool = false) async throws {
            let id = profile
            let fixture = try BrowserFixture()
            self.fixture = fixture
            data = WKWebsiteDataStore(forIdentifier: id)
            local = try LocalPageFixture(credentials: "reader:synthetic", forbids: forbidsFile ? file : nil) { [bytes, offline] path in
                offline.withLock { $0 } ? nil : path == "/notes.txt" ? ("application/octet-stream", bytes)
                    : ("text/html", Data("<p>Files</p>".utf8))
            }
            downloads = DownloadStore(directory: fixture.directory.appending(path: "Downloads"),
                                      profileID: profile, journal: fixture.defaults)
            browser = fixture.launch(downloads: downloads, data: data)
            await browser.tabManager.finishRestoration()
            await browser.privacy.prepareContentRules()
            tab = try XCTUnwrap(browser.tabManager.selectedTab)
            page = try local.url("/files")
            let window = try test.showing(tab.displayWebView())
            self.window = window
            test.addTeardownBlock { @MainActor in
                window.isHidden = true
                window.rootViewController = nil
                fixture.remove()
                try? await WKWebsiteDataStore.remove(forIdentifier: id)
            }
            try await visit(test, signingIn: signsIn)
        }

        func visit(_ test: XCTestCase, signingIn: Bool) async throws {
            var addresses = [page]
            if signingIn {
                // Return to the plain address: a link on a page whose own address has the credentials inherits them.
                var address = try XCTUnwrap(URLComponents(url: page, resolvingAgainstBaseURL: false))
                (address.user, address.password) = ("reader", "synthetic")
                addresses.insert(try XCTUnwrap(address.url), at: 0)
            }
            for address in addresses {
                try await test.completedNavigation(of: tab, action: { [tab] in tab.load(address) }, during: {
                    if !signingIn { try await test.cancelServerSignIn(of: tab, in: window) }
                })
            }
            XCTAssertEqual(local.signedInRequests("/files").last, signingIn)
        }

        /// The refusal page has no link of its own, so the script adds the same one either way.
        func tapLink() async throws {
            let view = try XCTUnwrap(tab.loadedWebView)
            tab.downloads = downloads
            _ = try await view.evaluateJavaScript(
                "var link = document.createElement('a'); link.download = ''; link.href = '\(file)';"
                    + "document.body.append(link); link.click()")
        }

        func relaunchDownloads() {
            downloads = DownloadStore(directory: fixture.directory.appending(path: "Downloads"),
                                      profileID: profile, journal: fixture.defaults)
            browser = fixture.launch(downloads: downloads, data: data)
            downloads.reconnect()
        }

        /// The transfer that fails after `action`.
        func refusal(_ action: () async throws -> Void) async throws -> DownloadStore.Transfer {
            let known = Set(downloads.transfers.map(\.id))
            let failed = XCTestExpectation(description: "The refused transfer reported its failure")
            let observer = downloads.$transfers
                .first { $0.contains { $0.background == nil && $0.failure != nil && !known.contains($0.id) } }
                .sink { _ in failed.fulfill() }
            defer { observer.cancel() }
            try await action()
            guard await XCTWaiter().fulfillment(of: [failed], timeout: 15) == .completed else {
                XCTFail("The refusal never surfaced. " + local.trace())
                throw URLError(.timedOut)
            }
            return try XCTUnwrap(downloads.transfers.last)
        }

        func save(_ test: XCTestCase, action: @MainActor () async throws -> Void) async throws {
            downloads.completed = nil // An earlier file would count as this one.
            try await test.observeDownload(downloads, in: tab, returningTo: page, from: local, path: file, action: action)
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(downloads.completed)), bytes)
        }
    }

    func testDownloadInventoryWaitsForTheLibraryAndDeletionKeepsTheSibling() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let directory = fixture.directory.appending(path: "Downloads")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let older = directory.appending(path: "old.txt")
        let newer = directory.appending(path: "new.txt")
        for (file, instant) in [(older, 1_700_000_000.0), (newer, 1_700_000_001.0)] {
            try Data("download".utf8).write(to: file)
            try FileManager.default.setAttributes([.creationDate: Date(timeIntervalSince1970: instant)], ofItemAtPath: file.path)
        }

        let downloads = DownloadStore(directory: directory)
        XCTAssertTrue(downloads.files.isEmpty)

        await downloads.refresh()
        XCTAssertEqual(downloads.files, [newer, older])
        XCTAssertEqual(downloads.entries.map(\.size), [8, 8])
        await downloads.delete(newer)
        XCTAssertEqual(downloads.files, [older])
        XCTAssertFalse(FileManager.default.fileExists(atPath: newer.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: older.path))
    }

}
#endif
