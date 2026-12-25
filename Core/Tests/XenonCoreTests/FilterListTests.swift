import Foundation
import Testing
@testable import XenonCore

@Suite("Filter lists")
struct FilterListTests {
    private func rules(_ json: String) throws -> [[String: [String: AnyHashable]]] {
        try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: [String: AnyHashable]]])
    }

    @Test func aFilterListBecomesTheRulesWebKitHasAndCountsTheFiltersItHasNot() throws {
        let made = FilterListConverter.ruleLists(from: #"""
        [Adblock Plus 2.0]
        ! Version: 202612100130
        ||ads.example^
        ||track.example/pixel^$third-party,image,domain=news.example|shop.example
        /banner/*/img.$~script,domain=~own.example
        |https://exact.example/ad.js|
        ||frames.example^$subdocument
        /banner^slot$script
        ||cdn.example/a$domain=b$script
        ||cdn.example/q$x^$~script
        @@||ads.example/allowed^$script
        @@/banner^slot^ok^$script
        ##.ad-slot
        news.example,~sub.news.example##.mixed
        news.example###sponsor
        ~quiet.example##.promo
        ###warning ~ *
        ##.row .warning ~ *
        news.example#@#.ad-slot
        news.example##+js(abort-on-property-read, ads)
        news.example#?#div:-abp-has(.ad)
        ||redirect.example^$redirect=noop.js
        /^https?:\/\/regex\.example\/[a-z]+/
        ||ünicode.example^
        ad
        """#)

        #expect(made.skipped == 8)
        #expect(made.lists.count == 2)
        let blocks = try rules(made.lists[0]), hides = try rules(made.lists[1])
        let everything: [String] = ["image", "style-sheet", "script", "font", "media", "svg-document", "ping", "fetch",
                                    "websocket", "other"]
        #expect(blocks == [
            ["trigger": ["url-filter": #"^[a-z-]+://([^/]+\.)?ads\.example[^a-zA-Z0-9_.%-]"#, "resource-type": everything],
             "action": ["type": "block"]],
            ["trigger": ["url-filter": #"^[a-z-]+://([^/]+\.)?track\.example/pixel([^a-zA-Z0-9_.%-].*)?$"#,
                         "resource-type": ["image"], "load-type": ["third-party"],
                         "if-domain": ["*news.example", "*shop.example"]],
             "action": ["type": "block"]],
            ["trigger": ["url-filter": #"/banner/.*/img\."#, "resource-type": everything.filter { $0 != "script" },
                         "unless-domain": ["*own.example"]],
             "action": ["type": "block"]],
            ["trigger": ["url-filter": #"^https://exact\.example/ad\.js$"#, "resource-type": everything],
             "action": ["type": "block"]],
            ["trigger": ["url-filter": #"^[a-z-]+://([^/]+\.)?frames\.example[^a-zA-Z0-9_.%-]"#,
                         "resource-type": ["document"], "load-context": ["child-frame"]],
             "action": ["type": "block"]],
            ["trigger": ["url-filter": "/banner[^a-zA-Z0-9_.%-]slot", "resource-type": ["script"]],
             "action": ["type": "block"]],
            ["trigger": ["url-filter": #"^[a-z-]+://([^/]+\.)?cdn\.example/a\$domain=b"#, "resource-type": ["script"]],
             "action": ["type": "block"]],
            // Only the last $ starts the options.
            ["trigger": ["url-filter": #"^[a-z-]+://([^/]+\.)?cdn\.example/q\$x([^a-zA-Z0-9_.%-].*)?$"#,
                         "resource-type": everything.filter { $0 != "script" }],
             "action": ["type": "block"]],
            // Each exception comes after every block it undoes.
            ["trigger": ["url-filter": #"^[a-z-]+://([^/]+\.)?ads\.example/allowed([^a-zA-Z0-9_.%-].*)?$"#,
                         "resource-type": ["script"]],
             "action": ["type": "ignore-previous-rules"]],
            ["trigger": ["url-filter": "/banner[^a-zA-Z0-9_.%-]slot[^a-zA-Z0-9_.%-]ok([^a-zA-Z0-9_.%-].*)?$",
                         "resource-type": ["script"]],
             "action": ["type": "ignore-previous-rules"]],
        ])
        #expect(hides == [
            ["trigger": ["url-filter": ".*"], "action": ["type": "css-display-none", "selector": ".ad-slot"]],
            // Frames are documents too, so this rule keeps no load context.
            ["trigger": ["url-filter": ".*", "if-domain": ["*news.example"], "resource-type": ["document"]],
             "action": ["type": "css-display-none", "selector": "#sponsor"]],
            ["trigger": ["url-filter": ".*", "unless-domain": ["*quiet.example"]],
             "action": ["type": "css-display-none", "selector": ".promo"]],
            ["trigger": ["url-filter": ".*"],
             "action": ["type": "css-display-none", "selector": ":is(:has(> #warning) > *):is(#warning ~ *)"]],
            ["trigger": ["url-filter": ".*"], "action": ["type": "css-display-none", "selector": ".row .warning ~ *"]],
        ])
        #expect(FilterListConverter.version(of: "[Adblock Plus 2.0]\n! Version: 202612100130\n! Title: EasyList") == "202612100130")
    }

    @Test func uBlockFrameAndNegatedPartyOptionsKeepTheirRestrictions() throws {
        let made = FilterListConverter.ruleLists(from: """
        ||ads.example^$frame,3p
        ||metrics.example^$script,~1p
        """)
        #expect(made.skipped == 0)
        let blocks = try made.lists.flatMap { try rules($0) }.filter { $0["action"]?["type"] as? String == "block" }
        #expect(blocks.compactMap { $0["trigger"]?["resource-type"] as? [String] } == [["document"], ["script"]])
        #expect(blocks.compactMap { $0["trigger"]?["load-type"] as? [String] } == [["third-party"], ["third-party"]])
    }

    /// WebKit cannot express `shop.*` or a regex as a site. Losing only that part would leave a rule for every other site.
    @Test func aFilterForSitesWebKitCannotNameNeverReachesOtherSites() throws {
        let made = FilterListConverter.ruleLists(from: #"""
        ~shop.example,shop.*##.position-absolute
        shop.*,~shop.example###panel
        ~shop.*,~quiet.example##.menu
        ||cdn.example^$script,domain=/shop\.[a-z]+/|~shop.example
        shop.example,shop.*##.promo
        """#)

        #expect(try made.lists.flatMap(rules) == [
            ["trigger": ["url-filter": ".*", "if-domain": ["*shop.example"], "resource-type": ["document"]],
             "action": ["type": "css-display-none", "selector": ".promo"]]
        ])
        #expect(made.skipped == 4)
    }

    @Test func overlappingListsSpendOneRulePerSharedFilter() throws {
        let ads = "||ads.example^\n##.sponsor\n||only-ads.example^"
        let mobile = "  ||ads.example^  \n##.sponsor\n||only-mobile.example^"
        let made = FilterListConverter.ruleLists(from: [ads, mobile])
        let rules = try made.flatMap(\.lists).flatMap { try self.rules($0) }
        let patterns = rules.compactMap { $0["trigger"]?["url-filter"] as? String }
        #expect(patterns.filter { $0.contains("ads\\.example") && !$0.contains("only-") }.count == 1)
        #expect(rules.filter { $0["action"]?["selector"] as? String == ".sponsor" }.count == 1)
        #expect(patterns.filter { $0.contains("only-") }.count == 2)
    }

    @Test func eachSourceKeepsItsOwnExceptionForSharedFilters() throws {
        let allowed = "@@||cdn.example/allowed.js$script"
        let first = "||cdn.example/first.js$script\n\(allowed)"
        let second = "||cdn.example^\n\(allowed)\n\(allowed)"
        let converted = FilterListConverter.ruleLists(from: [first, second])
        let actions = try converted.map { source in
            try source.lists.flatMap { try rules($0) }.compactMap { $0["action"]?["type"] as? String }
        }
        #expect(actions == [["block", "ignore-previous-rules"], ["block", "ignore-previous-rules"]])
    }

    @Test func aLongListIsSplitUnderWebKitsLimitWithTheExceptionsInEveryPart() throws {
        let filters = (1...5).map { "||ads\($0).example^" } + ["@@||ads1.example/ok^", "##.one", "##.two", "##.three"]
        let made = FilterListConverter.ruleLists(from: filters.joined(separator: "\n"), limit: 3)

        let actions = try made.lists.map { try rules($0).map { $0["action"]?["type"] } }
        #expect(actions == [
            ["block", "block", "ignore-previous-rules"], ["block", "block", "ignore-previous-rules"],
            ["block", "ignore-previous-rules"], Array(repeating: "css-display-none", count: 3),
        ])
    }
}
