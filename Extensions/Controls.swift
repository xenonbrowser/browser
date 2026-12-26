import AppIntents
import Foundation

/// The intent also belongs to the app target so Control Center can run it in the foreground.
struct BrowserControlIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Xenon"
    static let openAppWhenRun = true
    static let isDiscoverable = false
    @Parameter(title: "Destination") var destination: String

    init() {}
    init(_ destination: String) { self.destination = destination }

    @MainActor func perform() async throws -> some IntentResult {
        #if !XENON_WIDGET
        if ["search", "private", "favorites"].contains(destination) {
            BrowserApplication.route(BrowserEntry.link(destination))
        }
        #endif
        return .result()
    }
}
