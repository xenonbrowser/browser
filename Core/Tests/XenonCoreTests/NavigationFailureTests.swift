import Foundation
import Testing
@testable import XenonCore

@Suite("Navigation failures")
struct NavigationFailureTests {
    @Test func offlinePageNamesTheSiteAndOffersRecovery() {
        let offline = PageError.classify(
            domain: NSURLErrorDomain,
            code: NSURLErrorNotConnectedToInternet,
            localizedDescription: "The Internet connection appears to be offline.",
            destination: URL(string: "https://news.ycombinator.com/")
        )
        #expect(offline.kind == .offline)
        #expect(offline.title == "You’re Offline")
        #expect(offline.badge == "Xe-54 · OFFLINE")
        #expect(offline.host == "news.ycombinator.com")
        #expect(offline.allowsRetry)
        #expect(offline.allowsMiniGame)
        #expect(offline.searchQuery == nil)
        #expect(offline.details.first?.value == "NSURLErrorNotConnectedToInternet")
    }

    @Test func unresolvedHostOffersASearch() {
        let dns = PageError.classify(
            domain: NSURLErrorDomain,
            code: NSURLErrorCannotFindHost,
            localizedDescription: "A server with the specified hostname could not be found.",
            destination: URL(string: "https://xenonbrowzer.com/"),
            addressInput: "xenonbrowzer.com"
        )
        #expect(dns.kind == .notFound)
        #expect(dns.title == "Server Not Found")
        #expect(dns.searchQuery == "xenonbrowzer.com")
        #expect(dns.allowsRetry)
        #expect(!dns.allowsMiniGame)
    }

    @Test func unsupportedSchemeOffersTheHostWithoutRetry() {
        let badURL = PageError.classify(
            domain: NSURLErrorDomain,
            code: NSURLErrorUnsupportedURL,
            localizedDescription: "unsupported URL",
            destination: URL(string: "ftp://files.example/pub"),
            addressInput: "ftp://files.example/pub"
        )
        #expect(badURL.kind == .notFound)
        #expect(!badURL.allowsRetry)
        #expect(badURL.searchQuery == "files.example")
    }

    @Test func expiredCertificateExplainsTheFailure() {
        let cert = PageError.classify(
            domain: NSURLErrorDomain,
            code: NSURLErrorServerCertificateHasBadDate,
            localizedDescription: "The certificate for this server has expired.",
            destination: URL(string: "https://expired.badssl.com/")
        )
        #expect(cert.kind == .certificate)
        #expect(cert.title == "Connection Not Private")
        #expect(cert.reason == "This site’s certificate has expired")
        #expect(cert.allowsRetry)
        #expect(!cert.allowsMiniGame)
    }

    @Test(arguments: [
        (NSURLErrorDomain, NSURLErrorTimedOut, PageErrorKind.timedOut, "Connection Timed Out", true),
        ("WKErrorDomain", 2, .crashed, "Page Stopped Responding", false)
    ])
    func retryableFailureActions(domain: String, code: Int, kind: PageErrorKind, title: String, allowsGame: Bool) {
        let failure = PageError.classify(domain: domain, code: code, localizedDescription: "Load failed",
                                         destination: URL(string: "https://page.example/"))
        #expect(failure.kind == kind)
        #expect(failure.title == title)
        #expect(failure.allowsRetry)
        #expect(failure.allowsMiniGame == allowsGame)
    }

    @Test func restrictedPortDisablesRetry() {
        let blocked = PageError.classify(
            domain: "WebKitErrorDomain",
            code: 103,
            localizedDescription: "Restricted port",
            destination: URL(string: "http://example.com:25/")
        )
        #expect(blocked.kind == .general)
        #expect(!blocked.allowsRetry)
        #expect(!blocked.allowsMiniGame)
        #expect(blocked.details.first?.value == "WebKitErrorCannotUseRestrictedPort")
    }

    @Test func classifyRedactsCredentialsAndKagiTokensFromDisplayAndDetails() {
        let secret = "kagi-secret-token-999"
        let destination = URL(string: "https://alice:hunter2@kagi.com/search?q=test&token=\(secret)")!
        let error = PageError.classify(
            domain: NSURLErrorDomain,
            code: NSURLErrorCannotFindHost,
            localizedDescription: "Could not load https://alice:hunter2@kagi.com/search?token=\(secret)",
            destination: destination,
            addressInput: "https://alice:hunter2@kagi.com/search?token=\(secret)"
        )
        #expect(error.destination?.absoluteString.contains(secret) != true)
        #expect(error.destination?.absoluteString.contains("hunter2") != true)
        #expect(!error.rawMessage.contains(secret))
        #expect(!error.rawMessage.contains("hunter2"))
        #expect(error.searchQuery == "kagi.com")
        #expect(!error.details.contains { $0.value.contains(secret) || $0.value.contains("hunter2") })
        #expect(error.formattedDetails == "Error: NSURLErrorCannotFindHost\nCode: -1003\nHost: kagi.com")
        #expect(!error.formattedDetails.contains(secret))
        #expect(!error.formattedDetails.contains("hunter2"))

        // Host:port and schemeless path/query inputs stay searchable via the sanitized host without leaking paths.
        let hostPort = PageError.classify(
            domain: NSURLErrorDomain,
            code: NSURLErrorCannotFindHost,
            localizedDescription: "Host not found",
            destination: URL(string: "https://example.test:8080/private?secret=1"),
            addressInput: "example.test:8080/private?secret=1"
        )
        #expect(hostPort.searchQuery == "example.test")

        // Failed search-provider lookups preserve the resolved search query (including punctuation like emails).
        let failedSearch = PageError.classify(
            domain: NSURLErrorDomain,
            code: NSURLErrorCannotFindHost,
            localizedDescription: "Host not found",
            destination: URL(string: "https://duckduckgo.com/?q=user%40example.com"),
            addressInput: "user@example.com",
            explicitSearchQuery: "user@example.com"
        )
        #expect(failedSearch.searchQuery == "user@example.com")
    }

    @Test func ionDriftGameStartsScoresCollidesAndResetsDeterministically() {
        var game = IonDriftGame(bestScore: 3, seed: 42)
        #expect(game.phase == .idle)

        game.tap(width: 320, height: 232)
        #expect(game.phase == .playing)
        #expect(!game.gates.isEmpty)

        // Position a gate and photon directly ahead of the player to verify deterministic scoring.
        game.gates = [IonDriftGame.Gate(x: IonDriftGame.playerX - 18, top: 20, gap: 190, width: 16, passed: false)]
        game.photons = [IonDriftGame.Photon(x: IonDriftGame.playerX + 4, y: game.playerY, collected: false)]
        game.velocityY = 0
        let before = game.score
        let hitBestMidRun = game.step(dt: 1.0 / 60.0, width: 320, height: 232)
        #expect(!hitBestMidRun)
        #expect(game.phase == .playing)
        #expect(game.score >= before + 15)

        // Force a boundary crash and confirm bestScore updates.
        game.playerY = 5
        let recordedNewBest = game.step(dt: 1.0 / 60.0, width: 320, height: 232)
        #expect(game.phase == .gameOver)
        #expect(recordedNewBest)
        #expect(game.bestScore == game.displayScore)
        #expect(game.bestScore > 3)

        // Resetting clears active gameplay while preserving the recorded best score.
        game.resetToIdle(height: 232)
        #expect(game.phase == .idle)
        #expect(game.gates.isEmpty)
        #expect(game.displayScore == 0)
        #expect(game.bestScore > 3)
    }
}
