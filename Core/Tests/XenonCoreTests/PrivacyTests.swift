import Foundation
import Testing
@testable import XenonCore
#if canImport(WebKit)
@preconcurrency import WebKit
#endif

@Suite("Privacy settings and content blocker rules")
struct PrivacyTests {
    @Test func unrecordedSitesStripOnlyOneWWWAndRejectCoveredHosts() throws {
        let address = "https://www.www.example.org/news"
        let host = try #require(PrivacySettings.unrecordedCandidate(address, existing: []))
        let saved = try #require(PrivacySettings.newUnrecordedHost(host, existing: []))
        #expect(saved == "www.example.org")
        #expect(PrivacySettings.unrecordedCandidate(address, existing: [saved]) == nil)
        #expect(PrivacySettings.unrecordedCandidate("a.example.org", existing: ["example.org"]) == nil)
        #expect(PrivacySettings.unrecordedCandidate("two words", existing: []) == nil)
    }

    @Test(arguments: [
        ("https://example.test/?fbclid=123", "https://example.test/"),
        ("http://example.test:8000/a%2fb?UtM_medium=one&gclid&%75tm_source=x#here", "http://example.test:8000/a%2fb#here"),
        ("https://example.test/?q=a+b%26c&igsh=x&q=%2f&flag&empty=#utm_source=y",
         "https://example.test/?q=a+b%26c&q=%2f&flag&empty=#utm_source=y"),
        ("https://youtu.be/abc?si=abc&t=42", "https://youtu.be/abc?t=42"),
        ("https://open.spotify.com/track/id?si=1", "https://open.spotify.com/track/id"),
        ("https://x.com/name/status/1?s=20&t=123&ref_src=x", "https://x.com/name/status/1"),
        ("https://reddit.com/r/a/comments/1/b/c/?context=3&share_id=x", "https://reddit.com/r/a/comments/1/b/c/?context=3"),
        ("https://old.reddit.com/r/a/comments/1/?share_id=x", "https://old.reddit.com/r/a/comments/1/"),
        ("https://WWW.Reddit.com./r/a?share_id=1&%73hare_id=2&sort=new", "https://WWW.Reddit.com./r/a?sort=new"),
        ("https://notreddit.com/?share_id=x&utm_id=3", "https://notreddit.com/?share_id=x"),
        ("https://notyoutube.com/?si=1&s=a&t=2&utm_id=3", "https://notyoutube.com/?si=1&s=a&t=2"),
        ("https://example.test/?code=abc&state=ok&utm_campaign=x", "https://example.test/?code=abc&state=ok&utm_campaign=x"),
        ("https://example.test/?fbclid=x#access_token=a", "https://example.test/?fbclid=x#access_token=a"),
        ("https://example.test/?ID_Token=a&gclid=b", "https://example.test/?ID_Token=a&gclid=b"),
        ("https://example.test/?error=denied&state=ok&gclid=b", "https://example.test/?error=denied&state=ok&gclid=b"),
        ("https://example.test/?gclid=b#error=denied&state=ok", "https://example.test/?gclid=b#error=denied&state=ok"),
        ("https://example.test/?oauth_token=a&oauth_verifier=b&gclid=c",
         "https://example.test/?oauth_token=a&oauth_verifier=b&gclid=c"),
        // One field of a sign-in callback on its own is no reason to keep the tracking.
        ("https://example.test/?state=x&gclid=b&q=1", "https://example.test/?state=x&q=1"),
        ("https://example.test/?token=a&gclid=b", "https://example.test/?token=a"),
        ("https://example.test/?oauth_token=a&gclid=b", "https://example.test/?oauth_token=a"),
        ("https://example.test/?error=a&gclid=b", "https://example.test/?error=a"),
        ("https://example.test/?code=a&gclid=b", "https://example.test/?code=a"),
        ("https://example.test/?gclid=b#state=x", "https://example.test/#state=x"),
        ("sample://example.test/?utm_medium=x", "sample://example.test/?utm_medium=x")
    ])
    func cleanTrackingLinks(input: String, expected: String) throws {
        let url = try #require(URL(string: input))
        #expect(PrivacySettings().cleanedLink(url).absoluteString == expected)
    }

    @Test(arguments: [
        ("https://example.test/?q=a+b%26c&clid=1&q=%2f&flag#clid=2", "https://example.test/?q=a+b%26c&q=%2f&flag#clid=2"),
        ("https://www.shop.test/item?ref=mail&id=2", "https://www.shop.test/item?id=2"),
        ("https://shop.test/?ref&ref=mail&q=a+b&ref=&ref=two#top", "https://shop.test/?ref&q=a+b&ref=#top"),
        ("https://example.test/removeparam.js?clid=1&id=2", "https://example.test/removeparam.js?id=2"),
        ("https://bad.test/?clid=1&utm_source=x&id=2", "https://bad.test/?id=2"),
        ("https://example.test/?ref=mail", "https://example.test/?ref=mail"),
        ("https://example.test/?clid=1&gclid=2", "https://example.test/"),
        ("https://example.test/?widget=1&asset=2", "https://example.test/?widget=1&asset=2"),
        ("https://kept.test/?clid=1&other=2&utm_source=x", "https://kept.test/?clid=1"),
        ("https://scoped.test/?clid=1&other=2", "https://scoped.test/?clid=1"),
        ("https://archive.test/?clid=1&utm_source=x", "https://archive.test/?clid=1&utm_source=x"),
        ("https://named.test/?utm_source=x&utm_medium=y", "https://named.test/?utm_source=x"),
        ("https://example.test/?code=abc&state=ok&clid=1", "https://example.test/?code=abc&state=ok&clid=1")
    ])
    func aMaintainedListAddsParametersSitesAndExceptions(input: String, expected: String) throws {
        let rules = try #require(LinkCleaningRules("""
        ! Title: Links
        ||example.test/removeparam.js$document
        @@||bad.test^$removeparam,removeparam
        $removeparam=clid
        $removeparam=other
        $script,removeparam=widget
        $removeparam=/^asset$/
        ||shop.test^$removeparam=ref
        @@||kept.test^$removeparam=clid
        @@$removeparam=clid,domain=scoped.test
        @@||archive.test^$removeparam
        @@||named.test^$removeparam=utm_source
        """))
        let url = try #require(URL(string: input))
        #expect(PrivacySettings().cleanedLink(url, rules: rules).absoluteString == expected)
        #expect(PrivacySettings(stripTrackingParameters: false).cleanedLink(url, rules: rules) == url)
        #expect(PrivacySettings(shieldLevel: .off).cleanedLink(url, rules: rules) == url)
    }

    @Test func aListWithoutParameterRulesIsRefused() {
        #expect(LinkCleaningRules("||example.com/removeparam.js") == nil)
        #expect(LinkCleaningRules("[Adblock Plus 2.0]\n||ads.example^\n@@||kept.test^$removeparam\n$removeparam=/x/") == nil)
    }

    @Test func disabledLinkCleaningKeepsTheOriginalAddress() throws {
        let url = try #require(URL(string: "https://example.test/?utm_source=app"))
        #expect(PrivacySettings(stripTrackingParameters: false).cleanedLink(url) == url)
        #expect(PrivacySettings(shieldLevel: .off).cleanedLink(url) == url)
    }

    @Test func privacySettingsRoundTrip() throws {
        let original = PrivacySettings(
            shieldLevel: .aggressive,
            blockAds: false,
            blockTrackers: true,
            stripTrackingParameters: false,
            blockThirdPartyCookies: false,
            blockFingerprinting: true,
            blockScripts: true,
            upgradeConnections: false,
            sendGlobalPrivacyControl: false,
            sendDoNotTrack: true
        )
        let data = try JSONEncoder().encode(original)
        let stored = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(stored["httpsFirst"] as? Bool == false)
        let decoded = try JSONDecoder().decode(PrivacySettings.self, from: data)
        #expect(decoded == original)
    }

    @Test func missingSettingsUsePrivacyPreservingDefaults() throws {
        let settings = try JSONDecoder().decode(PrivacySettings.self, from: Data("{}".utf8))
        #expect(settings == PrivacySettings())
        #expect(settings.stripTrackingParameters)
        let legacy = Data(#"{"upgradeConnections":false}"#.utf8)
        #expect(try JSONDecoder().decode(PrivacySettings.self, from: legacy).upgradeConnections)
    }

    @Test func missingBrowserPreferencesUseDefaults() throws {
        let preferences = try JSONDecoder().decode(BrowserPreferences.self, from: Data("{}".utf8))
        #expect(preferences == BrowserPreferences())
    }

    @Test func offLevelNeedsNoRuleListEvenWithExceptions() throws {
        #expect(try ContentBlockerRuleGenerator.makeJSON(
            settings: PrivacySettings(shieldLevel: .off),
            exceptions: ["example.com"]
        ) == nil)
    }

    @Test func standardRulesContainExpectedActions() throws {
        let rules = try decodedRules(settings: PrivacySettings(upgradeConnections: true))
        let actions = rules.compactMap { ($0["action"] as? [String: Any])?["type"] as? String }

        // A forced rewrite would prevent WebKit from falling back to HTTP.
        #expect(!actions.contains("make-https"))
        #expect(actions.contains("block"))
        #expect(actions.contains("block-cookies"))
        #expect(!actions.contains("ignore-previous-rules"))
    }

    @Test func individualTogglesRemoveTheirRules() throws {
        let settings = PrivacySettings(
            blockAds: false,
            blockTrackers: false,
            blockThirdPartyCookies: false,
            blockFingerprinting: false,
            blockScripts: false,
            upgradeConnections: false
        )
        #expect(try ContentBlockerRuleGenerator.makeJSON(settings: settings) == nil)
    }

    @Test func scriptBlockingAddsGlobalScriptRule() throws {
        let settings = PrivacySettings(
            blockAds: false,
            blockTrackers: false,
            blockThirdPartyCookies: false,
            blockFingerprinting: false,
            blockScripts: true,
            upgradeConnections: false
        )
        let rules = try decodedRules(settings: settings)
        #expect(rules.count == 1)
        let trigger = rules[0]["trigger"] as? [String: Any]
        #expect(trigger?["resource-type"] as? [String] == ["script"])
    }

    @Test func aggressiveModeAddsSocialWidgetRule() throws {
        var settings = PrivacySettings(
            blockAds: false,
            blockTrackers: false,
            blockThirdPartyCookies: false,
            blockFingerprinting: false,
            upgradeConnections: false
        )
        #expect(try ContentBlockerRuleGenerator.makeJSON(settings: settings) == nil)
        settings.shieldLevel = .aggressive
        #expect(try !decodedRules(settings: settings).isEmpty)
    }

    @Test func exceptionsAreNormalizedDeduplicatedAndPlacedLast() throws {
        let rules = try decodedRules(
            settings: PrivacySettings(),
            exceptions: ["münchen.de", "Example.com", "https://www.example.com/a", "xn--mnchen-3ya.de", "localhost",
                         " bad value ", "", "WWW.Example.com.."]
        )
        let last = try #require(rules.last)
        let action = try #require(last["action"] as? [String: Any])
        let trigger = try #require(last["trigger"] as? [String: Any])

        #expect(action["type"] as? String == "ignore-previous-rules")
        #expect(trigger["if-domain"] as? [String] == [
            "example.com", "*.example.com", "localhost", "*.localhost", "xn--mnchen-3ya.de", "*.xn--mnchen-3ya.de"
        ])
    }

#if canImport(WebKit)
    @Test @MainActor func generatedRulesCompileInWebKit() async throws {
        let settings = [
            PrivacySettings(shieldLevel: .aggressive, blockScripts: true),
            PrivacySettings(shieldLevel: .off),
            PrivacySettings(blockThirdPartyCookies: false, blockFingerprinting: false)
        ]
        // WebKit rejects a list without rules, so settings that need none must not produce one.
        let lists = try settings.compactMap {
            try ContentBlockerRuleGenerator.makeJSON(
                settings: $0, exceptions: $0.shieldLevel == .aggressive ? ["example.com", "münchen.de"] : [])
        }
        #expect(!lists.isEmpty)
        let store = try #require(WKContentRuleListStore.default())
        for (index, json) in lists.enumerated() {
            let identifier = "xenon-core-tests-\(UUID().uuidString)"
            do {
                _ = try await store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: json)
            } catch {
                Issue.record("Rule list \(index) does not compile: \(error)")
            }
            try? await store.removeContentRuleList(forIdentifier: identifier)
        }
    }
#endif

    private func decodedRules(
        settings: PrivacySettings,
        exceptions: [String] = []
    ) throws -> [[String: Any]] {
        let json = try #require(try ContentBlockerRuleGenerator.makeJSON(
            settings: settings,
            exceptions: exceptions
        ))
        return try #require(
            JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]]
        )
    }
}
