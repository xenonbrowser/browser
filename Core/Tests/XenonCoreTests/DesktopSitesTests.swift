import Foundation
import Testing
@testable import XenonCore

@Suite("Desktop websites when unfolded")
struct DesktopSitesTests {
    private static let choices: [Bool?] = [nil, true, false]
    private let page = URL(string: "https://www.example.com/article")

    @Test func theMostSpecificChoiceDecidesTheLayout() {
        for request in Self.choices {
            for always in Self.choices {
                for unfolded in Self.choices {
                    for allSites in [false, true] {
                        let site = SiteSettings(desktop: always, desktopUnfolded: unfolded)
                        func layout(_ layout: ToolbarLayout) -> Bool? {
                            DesktopSites.usesDesktop(tabRequest: request, site: site, allSites: allSites, layout: layout)
                        }
                        let comment: Comment = "request \(request as Any) always \(always as Any) unfolded \(unfolded as Any) all \(allSites)"
                        #expect(layout(.compact) == [request, always].compactMap(\.self).first, comment)
                        #expect(layout(.wide) == [request, unfolded, always, allSites ? true : nil].compactMap(\.self).first, comment)
                    }
                }
            }
        }
    }

    private func offers(_ sites: DesktopSites = .init(), for page: URL?, choice: Bool? = nil, folds: Bool = true,
                        layout: ToolbarLayout = .wide, isPrivate: Bool = false, retired: Bool = false) -> Bool {
        sites.offers(for: page, choice: choice, folds: folds, layout: layout, isPrivate: isPrivate, retired: retired)
    }

    @Test func onlyAnUnfoldedDuoAsksAboutARegularMobilePage() {
        #expect(offers(for: page))
        #expect(offers(for: URL(string: "http://example.com/")))
        #expect(!offers(for: page, folds: false))
        #expect(!offers(for: page, layout: .compact))
        #expect(!offers(for: page, isPrivate: true))
        #expect(!offers(for: page, retired: true))
        for other in ["about:blank", "blob:https://example.com/1", "file:///tmp/page.html"] {
            #expect(!offers(for: URL(string: other)), "\(other)")
        }
        #expect(!offers(for: nil))
    }

    @Test func aPageWithALayoutChoiceIsNotAskedAbout() {
        func choice(request: Bool? = nil, site: SiteSettings = .init(), allSites: Bool = false) -> Bool? {
            DesktopSites.usesDesktop(tabRequest: request, site: site, allSites: allSites, layout: .wide)
        }
        #expect(offers(for: page, choice: choice()))
        for chosen in [choice(request: true), choice(site: .init(desktop: true)), choice(site: .init(desktopUnfolded: true)),
                       choice(site: .init(desktopUnfolded: false)), choice(allSites: true)] {
            #expect(!offers(for: page, choice: chosen))
        }
    }

    @Test func notNowOnThreeSitesEndsTheQuestion() throws {
        let suite = "DesktopSitesTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var sites = DesktopSites()
        sites.decline(page, in: defaults)
        sites.decline(URL(string: "https://www.example.com/another"), in: defaults)
        #expect(!offers(sites, for: page))
        #expect(offers(sites, for: URL(string: "https://second.example/")))

        // A new launch asks again about the same site, and the answers so far still count.
        sites = DesktopSites()
        #expect(offers(sites, for: page))
        sites.decline(URL(string: "https://second.example/"), in: defaults)
        #expect(!defaults.bool(forKey: DesktopSites.retiredKey))
        sites.decline(URL(string: "https://third.example/"), in: defaults)
        #expect(defaults.bool(forKey: DesktopSites.retiredKey))
        #expect(defaults.dictionaryRepresentation().values.allSatisfy { !"\($0)".contains("second.example") })
    }
}
