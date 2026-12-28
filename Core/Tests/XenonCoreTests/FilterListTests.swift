import Foundation
import Testing
@testable import XenonCore

@Suite("Filter lists")
struct FilterListTests {
    private func rules(_ json: String) throws -> [[String: [String: AnyHashable]]] {
        try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: [String: AnyHashable]]])
    }

    @Test func aFailedConversionReportsAllSourcesAndKeepsNoPartialRules() {
        let comment = "!" + String(repeating: "x", count: 8 * 1024 * 1024 - 1)
        let sources = Array(repeating: comment, count: 8) + ["||ads.example^\n##.ad"]
        let made = FilterListConverter.ruleLists(from: sources)
        #expect(made == [.init(owners: Array(sources.indices), lists: [], skipped: 10)])
    }

    @Test func aLateFailureReplacesPreviouslyReceivedGroups() throws {
        var groups = FilterListConverter.ruleLists(from: ["||ads.example^"])
        try #require(groups.first?.lists.isEmpty == false)
        let owners = [0, 1]
        owners.withUnsafeBufferPointer { buffer in
            FilterListConverter.receive(.init(owners: buffer.baseAddress, owner_count: buffer.count,
                                              lists: nil, list_count: 0, exception_sources: nil, exception_source_count: 0,
                                              skipped: 3, failed: true, exceptions_truncated: false), into: &groups)
        }
        #expect(groups == [.init(owners: owners, lists: [], skipped: 3)])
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

        #expect(made.skipped == 7)
        #expect(made.lists.count == 2)
        let blocks = try rules(made.lists[0]), hides = try rules(made.lists[1])
        let everything: [String] = ["image", "style-sheet", "script", "font", "media", "svg-document", "ping", "fetch",
                                    "websocket", "other"]
        #expect(blocks == [
            // Blocks that name no host come first.
            ["trigger": ["url-filter": #"/banner/.*/img\."#, "resource-type": everything.filter { $0 != "script" },
                         "unless-domain": ["*own.example"]],
             "action": ["type": "block"]],
            ["trigger": ["url-filter": #"^https://exact\.example/ad\.js$"#, "resource-type": everything],
             "action": ["type": "block"]],
            ["trigger": ["url-filter": "/banner[^a-zA-Z0-9_.%-]slot", "resource-type": ["script"]],
             "action": ["type": "block"]],
            ["trigger": ["url-filter": #"^[a-z-]+://([^/]+\.)?ads\.example[^a-zA-Z0-9_.%-]"#, "resource-type": everything],
             "action": ["type": "block"]],
            ["trigger": ["url-filter": #"^[a-z-]+://([^/]+\.)?track\.example/pixel([^a-zA-Z0-9_.%-].*)?$"#,
                         "resource-type": ["image"], "load-type": ["third-party"],
                         "if-domain": ["*news.example", "*shop.example"]],
             "action": ["type": "block"]],
            ["trigger": ["url-filter": #"^[a-z-]+://([^/]+\.)?frames\.example[^a-zA-Z0-9_.%-]"#,
                         "resource-type": ["document"], "load-context": ["child-frame"]],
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
            ["trigger": ["url-filter": ".*", "unless-domain": ["*news.example"]],
             "action": ["type": "css-display-none", "selector": ".ad-slot"]],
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

    /// What the part of the first source does once every source is enabled, one line per rule.
    private func firstPart(_ sources: String...) throws -> [String] {
        let made = FilterListConverter.ruleLists(from: sources)
        return try made.filter { $0.owners == [0] }.flatMap(\.lists).flatMap(rules).map { rule in
            let trigger = try #require(rule["trigger"]), action = try #require(rule["action"])
            let sites = ["if-domain", "unless-domain"].compactMap { key in
                (trigger[key] as? [String]).map { "\(key) \($0.joined(separator: ","))" }
            }
            return ([action["selector"] ?? action["type"]!] + sites).map { "\($0)" }.joined(separator: " ")
        }
    }

    @Test func anExceptionUndoesTheBlocksOfEveryEnabledList() throws {
        let blocks = "||cdn.example^$script\n##.sponsor"
        let shared = "||shared.example^"
        let exceptions = "@@||cdn.example/player.js$script\nnews.example#@#.sponsor\n@@||shared.example/ok^"

        #expect(try firstPart(blocks, exceptions) == ["block", "ignore-previous-rules", ".sponsor unless-domain *news.example"])
        #expect(try firstPart(blocks) == ["block", ".sponsor"])
        // An important block outranks exceptions, so it follows them.
        #expect(try firstPart("||cdn.example/ad.js$script,important\n" + blocks, exceptions).prefix(3)
            == ["block", "ignore-previous-rules", "block"])

        // One source's exception is enough for a block that others share.
        let made = FilterListConverter.ruleLists(from: [shared, shared + "\n" + exceptions, shared])
        #expect(made.map(\.owners) == [[0, 1, 2]])
        #expect(try made.flatMap(\.lists).flatMap(rules).compactMap { $0["action"]?["type"] } == ["block", "ignore-previous-rules"])
    }

    /// An exception costs a rule in every part that holds it. Leaving out one that could apply breaks a site.
    @Test(arguments: [
        ("||cdn.example^", "@@||cdn.example/ok.js", true),
        ("||cdn.example/ads/", "@@||a.cdn.example/ads/ok.js", true),
        ("||a.cdn.example^", "@@||cdn.example^$script", true),
        ("||cdn.example/a*z", "@@||cdn.example/abc", true),
        ("||cdn.example/Ads/", "@@||cdn.example/ads/ok.js", true),
        ("||ads.", "@@||cdn.example/ok.js", true),
        ("/banner/ad.", "@@||cdn.example/ok.js", true),
        ("||cdn.example^", "@@/banner/ad.", true),
        ("||cdn.example^$domain=a.news.example", "@@||cdn.example^$domain=news.example|b.example", true),
        ("||cdn.example^$subdocument", "@@||cdn.example^", true),
        ("||cdn.example^", "@@||notcdn.example^", false),
        ("||cdn.example^$important", "@@||cdn.example/ok.js", false),
        ("||cdn.example/ads/", "@@||cdn.example/player/", false),
        ("||cdn.example^$image", "@@||cdn.example^$script", false),
        ("||cdn.example^$third-party", "@@||cdn.example^$~third-party", false),
        ("/banner/ad.$domain=news.example", "@@/banner/ad.$domain=shop.example", false),
    ])
    func aPartHoldsOnlyExceptionsThatCanMatchItsBlocks(block: String, exception: String, applies: Bool) throws {
        let actions = try firstPart(block, exception).map { String($0.prefix { $0 != " " }) }
        #expect(actions == (applies ? ["block", "ignore-previous-rules"] : ["block"]))
    }

    @Test(arguments: [
        ("news.example,shop.example##.ad", "shop.example#@#.ad", [".ad if-domain *news.example"]),
        ("a.news.example##.ad", "news.example#@#.ad", []),
        ("~quiet.example##.ad", "news.example,sub.quiet.example#@#.ad", [".ad unless-domain *quiet.example,*news.example"]),
        ("##.ad", "#@#.ad", []),
        ("##.ad", "news.example#@#.other", [".ad"]),
        // WebKit can neither hide on a site without its subdomain, nor name shop.* at all.
        ("news.example,b.example##.ad", "sub.news.example#@#.ad", [".ad if-domain *b.example"]),
        ("##.ad", "shop.*#@#.ad", []),
        ("shop.example,news.example##.ad", "shop.*#@#.ad", [".ad if-domain *news.example"]),
    ])
    func aHidingExceptionLeavesItsSitesAlone(hide: String, exception: String, expected: [String]) throws {
        #expect(try firstPart(hide, exception) == expected)
    }

    @Test func aLongListIsSplitUnderWebKitsLimitWithEachPartsExceptions() throws {
        let filters = (1...5).map { "||ads\($0).example^" }
            + ["@@||ads1.example/ok^", "@@||ads5.example/ok^", "@@||ads5.example/fine^", "##.one", "##.two", "##.three"]
        func actions(limit: Int) throws -> [[AnyHashable?]] {
            let made = FilterListConverter.ruleLists(from: filters.joined(separator: "\n"), limit: limit)
            return try made.lists.map { try rules($0).map { $0["action"]?["type"] } }
        }

        let hides = Array(repeating: "css-display-none", count: 3)
        #expect(try actions(limit: 3) == [
            ["block", "block", "ignore-previous-rules"], ["block", "block"],
            ["block", "ignore-previous-rules", "ignore-previous-rules"], hides,
        ])
        // A block that does not fit with its exceptions is left out.
        #expect(try actions(limit: 2) == [
            ["block", "ignore-previous-rules"], ["block", "block"], ["block"], Array(hides.prefix(2)), ["css-display-none"],
        ])
    }
}
