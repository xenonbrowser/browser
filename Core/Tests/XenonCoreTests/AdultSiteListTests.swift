import Testing
@testable import XenonCore

@Suite("Adult site list")
struct AdultSiteListTests {
    @Test func mergesUpstreamAndManualAdditionsWithoutFalsePositives() {
        let upstream = """
        # Title: oisd nsfw_small
        # Entries: 2
        xxx
        com
        pornhub.com
        WWW.XVideos.COM.
        """
        let additions = """
        # Local manual additions
        custom-adult.example
        """
        let list = AdultSiteList(upstream: upstream, additions: additions)
        #expect(list.count == 3)

        // Upstream domains and their subdomains match.
        #expect(list.contains("pornhub.com"))
        #expect(list.contains("www.pornhub.com"))
        #expect(list.contains("m.es.pornhub.com"))
        #expect(list.contains("xvideos.com"))
        #expect(list.contains("cdn.xvideos.com."))

        // Manual additions and their subdomains match.
        #expect(list.contains("custom-adult.example"))
        #expect(list.contains("videos.custom-adult.example"))

        // Adult TLDs match directly.
        #expect(list.contains("brandnew.xxx"))
        #expect(list.contains("site.porn"))
        #expect(list.contains("portal.sex"))
        #expect(list.contains("media.adult"))

        // Unrelated hosts, substring collisions, and ignored single-label entries never match.
        #expect(!list.contains("notpornhub.com"))
        #expect(!list.contains("sussex.ac.uk"))
        #expect(!list.contains("essex.gov.uk"))
        #expect(!list.contains("apple.com"))
        #expect(!list.contains("example.org"))
        #expect(!list.contains(nil))
        #expect(!list.contains(""))
    }

    @Test func fallbackMatchesAdultTLDsBeforeBundleLoads() {
        #expect(AdultSiteList.hasAdultTLD("sub.example.xxx"))
        #expect(AdultSiteList.hasAdultTLD("SITE.ADULT."))
        #expect(!AdultSiteList.hasAdultTLD("sussex.ac.uk"))
        #expect(!AdultSiteList.hasAdultTLD("example.com"))
    }
}
