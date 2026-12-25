import Foundation
import Testing
@testable import XenonCore

@Suite("Web addresses and domain names")
struct WebAddressTests {
    @Test(arguments: [
        ("http://example.com", true), ("https://example.com/a", true), ("HTTPS://Example.com", true), ("hTTp://a.b", true),
        ("httpd://example.com", false), ("http2://example.com", false), ("xhttp://example.com", false),
        ("about:blank", false), ("example.com", false),
    ])
    func onlyHTTPAndHTTPSAreWebAddresses(_ address: String, _ web: Bool) throws {
        let url = try #require(URL(string: address))
        #expect(url.isHTTPOrHTTPS == web)
        #expect(url.isWebAddress == web)
    }

    @Test func aWebAddressNamesAHost() throws {
        for address in ["https:", "https:///page"] {
            let url = try #require(URL(string: address))
            #expect(url.isHTTPOrHTTPS)
            #expect(!url.isWebAddress, "\(address)")
        }
    }

    @Test(arguments: [
        ("Example.COM", "example.com", "example.com"), ("example.com..", "example.com", "example.com"),
        ("WWW.Example.com.", "example.com", "www.example.com"), ("www.www.com", "www.com", "www.www.com"),
        ("www2.example.com", "www2.example.com", "www2.example.com"), ("..", nil, nil), ("", nil, nil), (nil, nil, nil),
    ] as [(String?, String?, String?)])
    func aHostHasOneSpelling(_ host: String?, _ bare: String?, _ full: String?) {
        #expect(DomainName.normalize(host) == bare)
        #expect(DomainName.normalize(host, stripWWW: false) == full)
    }

    @Test func aNameLongerThanItsLimitIsRefused() {
        let longest = String(repeating: "a", count: 249) + ".com"
        #expect(DomainName.normalize(longest + ".", maxLength: DomainName.maxLength) == longest)
        #expect(DomainName.normalize("a" + longest, maxLength: DomainName.maxLength) == nil)
        #expect(DomainName.normalize("a" + longest) == "a" + longest)
    }

    @Test func aDomainMatchesItselfAndItsSubdomainsOnly() {
        #expect(DomainName.suffixes(of: "a.b.example") == ["a.b.example", "b.example", "example"])
        #expect(DomainName.suffixes(of: "").isEmpty)
        let sites: Set = ["example.com", "news.test"]
        for (host, listed) in [("example.com", true), ("a.b.example.com", true), ("news.test", true),
                               ("notexample.com", false), ("com", false), ("test", false)] {
            #expect(DomainName.matches(host, in: sites) == listed, "\(host)")
        }
        #expect(!DomainName.matches("example.com", in: []))
    }
}
