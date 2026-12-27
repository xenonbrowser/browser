import Foundation
import Testing
import XenonCore

struct ProfileCatalogTests {
    @Test func theClosestValidWebsiteWinsBeforeFocusAndThePreviousScene() throws {
        let work = UUID(), personal = UUID()
        var catalog = ProfileCatalog()
        catalog.ids = [work, personal]
        catalog.beforeFocus = ["scene": personal.uuidString]
        catalog = try JSONDecoder().decode(ProfileCatalog.self, from: JSONEncoder().encode(catalog))
        let rules: [String: WebsiteProfileRule] = [
            "example.org": .init(profile: work.uuidString, subdomains: true),
            "www.example.org": .init(profile: "original", subdomains: false),
            "old.example.org": .init(profile: UUID().uuidString, subdomains: true)
        ]
        func route(_ host: String?, excludingExact: Bool = false) -> UUID? {
            catalog.preferred(for: host, in: "scene", websites: rules, focus: personal.uuidString,
                              excludingExact: excludingExact).id
        }
        #expect(route("www.example.org") == nil)
        #expect(route("www.example.org", excludingExact: true) == work)
        #expect(route("a.www.example.org") == work)
        #expect(route("a.old.example.org") == work)
        #expect(route("notexample.org") == personal)
        #expect(catalog.preferred(for: nil, in: "scene", websites: rules, focus: work.uuidString).id == work)
        #expect(catalog.preferred(for: nil, in: "scene", websites: rules, focus: nil).id == personal)
    }

    @Test func suggestingANameSkipsCaseInsensitiveCollisionsIncludingTheOriginal() {
        let id = UUID()
        var catalog = ProfileCatalog()
        catalog.ids = [id]
        let identity = ProfileIdentity(id: id, name: "profile 3")
        catalog.identities = [identity]
        #expect(!catalog.available("default"))
        #expect(!catalog.available(""))
        #expect(catalog.available("Profile 3", excluding: identity))
        #expect(catalog.suggestedName == "Profile 4")
    }
}
