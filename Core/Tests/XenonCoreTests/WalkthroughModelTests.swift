import Foundation
import Testing
import XenonCore

struct WalkthroughModelTests {
    private let storage = TestStorage()

    @Test func anInterruptedTourDoesNotRepeatTheTestFlightLesson() {
        var seen = false
        let first = WalkthroughFlow(testFlight: true, teachesFeedback: !seen)
        #expect(first.destination(from: .welcome, by: 1) == .feedback)
        let changed = WalkthroughFlow.acknowledgeFeedbackTip(testFlight: true, seen: &seen)
        #expect(changed && seen)
        let repeated = WalkthroughFlow.acknowledgeFeedbackTip(testFlight: true, seen: &seen)
        #expect(!repeated)
        #expect(first.destination(from: .feedback, by: 1) == .toolbars)
        let resumed = WalkthroughFlow(testFlight: true, teachesFeedback: !seen)
        #expect(resumed.destination(from: .welcome, by: 1) == .toolbars)
        #expect(!WalkthroughFlow(testFlight: false, teachesFeedback: true).essentials.contains(.feedback))
    }

    @Test func optionalPagesReturnToFinishAndPreserveTheTabLayoutChoice() {
        let flow = WalkthroughFlow(testFlight: false, teachesFeedback: true)
        #expect(flow.destination(from: .finish, by: 1) == nil)
        #expect(flow.destination(from: .moveButtons, by: -1) == .finish)
        #expect(flow.destination(from: .tabLayout, by: -1) == .groups)
        storage.defaults.set("Tiles", forKey: ToolbarOptions.tabLayoutKey)
        #expect(flow.destination(from: .groups, by: 1) == .tabLayout)
        #expect(!ToolbarOptions.stacksTabs(storage.defaults.string(forKey: "xenon.tabs.layout") ?? "Stack"))
        #expect(ToolbarOptions.stacksTabs(ToolbarOptions.tabLayouts[0]))
    }

    @Test func launchPreservesTheToursDarkPageAndCookieChoices() {
        let defaults = storage.defaults
        PrivacySettings.registerDefaults(in: defaults)
        DarkPageMode.prepare(defaults, existing: false)
        #expect(defaults.bool(forKey: "xenon.privacy.cookiePopups"))
        #expect(defaults.string(forKey: "xenon.site.darkPages") == "Off")
        defaults.set(false, forKey: PrivacySettings.cookiePopupsKey)
        defaults.set(DarkPageMode.on.rawValue, forKey: DarkPageMode.key)
        let reopened = storage.defaults
        PrivacySettings.registerDefaults(in: reopened)
        DarkPageMode.prepare(reopened, existing: true)
        #expect(!reopened.bool(forKey: "xenon.privacy.cookiePopups"))
        #expect(reopened.string(forKey: "xenon.site.darkPages") == "On")
    }
}
