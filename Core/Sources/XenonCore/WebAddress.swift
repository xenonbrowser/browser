import Foundation

public extension URL {
    /// Exactly `http` or `https`, in any case. A scheme that only starts like one, such as `httpd`, is another app's.
    var isHTTPOrHTTPS: Bool { ["http", "https"].contains(scheme?.lowercased() ?? "") }

    /// A web page's address: `http` or `https`, with a host.
    var isWebAddress: Bool { isHTTPOrHTTPS && host?.isEmpty == false }
}
