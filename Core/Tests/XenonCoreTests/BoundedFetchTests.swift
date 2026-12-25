import Foundation
import os
import Testing
@testable import XenonCore

@Suite("Bounded fetch")
struct BoundedFetchTests {
    /// Answers from the request's own query: `status`, `length` to declare one, and `parts`, the size of each part.
    final class Site: URLProtocol, @unchecked Sendable {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}

        override func startLoading() {
            guard let url = request.url, let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return }
            func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
            var headers = value("length").map { ["Content-Length": $0] } ?? [:]
            headers["Location"] = value("target")
            guard let status = Int(value("status") ?? "200"),
                  let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers) else { return }
            if let target = value("target").flatMap(URL.init) {
                client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            for part in (value("parts") ?? "").split(separator: ",").compactMap({ Int($0) }) {
                client?.urlProtocol(self, didLoad: Data(repeating: 32, count: part))
            }
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    private func session() -> URLSession {
        let configuration = URLSessionConfiguration.xenonEphemeral()
        configuration.protocolClasses = [Site.self]
        return URLSession(configuration: configuration)
    }

    /// The size of the body, and what the caller was told of as it arrived.
    private func fetch(_ query: String, requireSuccess: Bool = true, followRedirects: Bool = true,
                       told: OSAllocatedUnfairLock<Int> = .init(initialState: 0)) async throws -> Int {
        let session = session()
        defer { session.invalidateAndCancel() }
        let url = try #require(URL(string: "https://site.example/?" + query))
        return try await session.boundedData(
            for: URLRequest(url: url), maxBytes: 100, requireSuccess: requireSuccess, followRedirects: followRedirects,
            receiving: { count in told.withLock { $0 += count } }
        ).0.count
    }

    @Test func aBodyMayFillTheLimitAndNoMore() async throws {
        let whole = try await fetch("parts=60,40")
        #expect(whole == 100)
        // Without a declared length, everything up to the limit arrived and is accounted for.
        let told = OSAllocatedUnfairLock(initialState: 0)
        await #expect(throws: URLError(.dataLengthExceedsMaximum)) { try await fetch("parts=60,41", told: told) }
        #expect(told.withLock { $0 } == 100)
    }

    @Test func aBodyDeclaredTooLongIsRefusedUnread() async {
        let told = OSAllocatedUnfairLock(initialState: 0)
        await #expect(throws: URLError(.dataLengthExceedsMaximum)) { try await fetch("length=101&parts=50,51", told: told) }
        #expect(told.withLock { $0 } == 0)
    }

    @Test func anErrorPageIsReadOnlyWhenSuccessIsNotRequired() async throws {
        await #expect(throws: URLError(.badServerResponse)) { try await fetch("status=404&parts=10") }
        let page = try await fetch("status=404&parts=10", requireSuccess: false)
        #expect(page == 10)
    }

    @Test func aRedirectIsFollowedOnlyWhenAllowed() async throws {
        let redirect = "status=302&target=https://other.example/?parts=7"
        let followed = try await fetch(redirect)
        #expect(followed == 7)
        await #expect(throws: URLError(.badServerResponse)) { try await fetch(redirect, followRedirects: false) }
    }
    @Test(arguments: [
        ("status=301&target=https://other.example/a", "https://other.example/a"),
        ("status=307&target=/a", "https://site.example/a"),
        ("status=200&target=https://other.example/a", nil),
        ("status=404&parts=10", nil),
    ] as [(String, String?)])
    func aRedirectTellsWhereItLeads(query: String, target: String?) async throws {
        let session = session()
        defer { session.invalidateAndCancel() }
        let url = try #require(URL(string: "https://site.example/?" + query))
        let found = await session.redirect(from: url)
        #expect(found?.absoluteString == target)
    }
}
