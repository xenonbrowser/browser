import Foundation
import Testing
@testable import XenonCore

@MainActor
@Suite("Default browser")
final class DefaultBrowserTests {
    private let storage = TestStorage()
    private var now = Date(timeIntervalSince1970: 1_672_574_400) // 1 January 2023, UTC
    private var calls = 0

    private func launch(eligible: Bool = true, check: @escaping @MainActor () async throws -> Bool = { false }) -> DefaultBrowser {
        DefaultBrowser(eligible: eligible, defaults: storage.defaults, now: { self.now }) {
            self.calls += 1
            return try await check()
        }
    }

    @Test func onlyTheFirstRegularOpportunityChecksEvenAcrossLaunches() async {
        let browser = launch()
        await browser.prepareOffer(isPrivate: true, owesNotes: false)
        await browser.prepareOffer(isPrivate: false, owesNotes: true)
        await browser.prepareOffer(isPrivate: false, owesNotes: false, isVisible: false)
        #expect(!browser.showsOffer)
        #expect(calls == 0)
        await browser.prepareOffer(isPrivate: false, owesNotes: false)
        #expect(browser.showsOffer)
        let again = launch()
        await again.prepareOffer(isPrivate: false, owesNotes: false)
        #expect(again.showsOffer)
        #expect(calls == 1)
        again.dismissOffer()
        let dismissed = launch()
        await dismissed.prepareOffer(isPrivate: false, owesNotes: false)
        #expect(!dismissed.showsOffer)
        #expect(dismissed.eligible)
        #expect(calls == 1)
    }

    @Test func unentitledBuildCannotSpendAnAnswerOrOpenSettings() async {
        let browser = launch(eligible: false)
        await browser.prepareOffer(isPrivate: false, owesNotes: false)
        await browser.openSettings { Issue.record("Unentitled open"); return true }
        await browser.returnedToApp()
        #expect(!browser.eligible && !browser.showsOffer)
        #expect(calls == 0)
    }

    @Test func onlyASuccessfulVisitArmsOneReturnAcrossScenesAndRelaunch() async {
        let browser = launch()
        await browser.prepareOffer(isPrivate: false, owesNotes: false)
        await browser.openSettings { false }
        await browser.returnedToApp()
        #expect(calls == 1)
        #expect(browser.showsOffer)
        await browser.openSettings { true }
        #expect(!browser.showsOffer)
        let again = launch { true }
        #expect(again.status == nil)
        await again.returnedToApp()
        await again.returnedToApp()
        #expect(again.status == true)
        #expect(calls == 2)
        #expect(!launch().showsOffer)
    }

    @Test func overlappingScenesCannotPresentBeforeTheAnswerOrDoubleCheck() async {
        var browser: DefaultBrowser!
        browser = launch {
            #expect(!browser.showsOffer)
            await browser.prepareOffer(isPrivate: false, owesNotes: false)
            return true
        }
        await browser.prepareOffer(isPrivate: false, owesNotes: false)
        #expect(calls == 1)
        #expect(browser.status == true)
        #expect(!browser.showsOffer)
        browser = nil
    }

    @Test func aRateLimitInvalidatesConfirmationUntilAnotherVisitAfterTheRetryDate() async {
        let retry = now.addingTimeInterval(100)
        let browser = launch { true }
        await browser.prepareOffer(isPrivate: false, owesNotes: false)
        let limited = launch { throw DefaultBrowser.RateLimit(retry: retry) }
        #expect(limited.status == true)
        await limited.openSettings { true }
        await limited.returnedToApp()
        #expect(limited.status == nil)
        let again = launch()
        await again.openSettings { true }
        await again.returnedToApp()
        #expect(again.status == nil)
        #expect(!again.showsOffer)
        now = retry
        await again.returnedToApp()
        #expect(calls == 2)
        await again.openSettings { true }
        await again.returnedToApp()
        #expect(again.status == false)
        #expect(calls == 3)
    }

    @Test(arguments: [true, false])
    func anUnknownAnswerLeavesTheFirstOfferAndBudgetAvailable(rateLimited: Bool) async {
        let retry = now.addingTimeInterval(100)
        let browser = launch {
            if rateLimited { throw DefaultBrowser.RateLimit(retry: retry) }
            throw CocoaError(.featureUnsupported)
        }
        await browser.prepareOffer(isPrivate: false, owesNotes: false)
        #expect(!browser.showsOffer)
        #expect(!storage.defaults.bool(forKey: "xenon.defaultBrowser.attempted"))
        let again = launch()
        #expect(!again.showsOffer)
        if rateLimited {
            await again.prepareOffer(isPrivate: false, owesNotes: false)
            #expect(!again.showsOffer)
            #expect(calls == 1)
            now = retry
        }
        await again.prepareOffer(isPrivate: false, owesNotes: false)
        #expect(again.status == false)
        #expect(again.showsOffer)
        #expect(calls == 2)
        for _ in 0..<4 {
            await again.openSettings { true }
            await again.returnedToApp()
        }
        #expect(calls == 5)
    }

    @Test func aPreviousAttemptWithoutAnAnswerWaitsForConfirmation() async {
        storage.defaults.set(true, forKey: "xenon.defaultBrowser.attempted")
        let browser = launch()
        #expect(!browser.showsOffer)
        await browser.prepareOffer(isPrivate: false, owesNotes: false)
        #expect(browser.status == false)
        #expect(browser.showsOffer)
    }

    @Test func theRollingBudgetRestoresOnlyTheExpiredAnswer() async {
        let browser = launch { true }
        for _ in 0..<4 {
            await browser.openSettings { true }
            await browser.returnedToApp()
            now.addTimeInterval(60)
        }
        #expect(browser.status == true)
        let again = launch()
        now = Date(timeIntervalSince1970: 1_704_110_399) // Just before the first anniversary
        await again.openSettings { true }
        await again.returnedToApp()
        #expect(again.status == nil)
        #expect(calls == 4)
        now.addTimeInterval(1)
        for _ in 0..<2 {
            await again.openSettings { true }
            await again.returnedToApp()
        }
        #expect(calls == 5)
    }
}
