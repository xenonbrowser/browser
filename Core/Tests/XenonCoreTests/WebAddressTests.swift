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
}
