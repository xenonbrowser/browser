#if !SWIFT_PACKAGE && os(iOS)
import Foundation
import Network
import XCTest

/// An HTTP origin owned by the test. Records the method and body once a request is complete.
final class LocalPageFixture: @unchecked Sendable {
    typealias Response = (mime: String, body: Data)
    static let pixel = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aG1sAAAAASUVORK5CYII=")!

    /// A script on the page that waits for `/hold` stands still until `hold` is signalled.
    static func panel(fixed: Bool, hold: DispatchSemaphore? = nil) throws -> LocalPageFixture {
        try LocalPageFixture { path in
            if path == "/hold" { _ = hold?.wait(timeout: .now() + 60) }
            return ("text/html", Data("""
                <!doctype html><meta name="viewport" content="width=device-width"><title>Inbox</title>
                <body style="margin:0;height:100vh;display:flex;flex-direction:column;font:20px -apple-system">
                <header style="padding:20px;background:#dde">Inbox</header><main style="flex:1;overflow-y:auto">
                \((1...60).map { "<p style='margin:0;padding:18px;border-bottom:1px solid #ccc'>Message \($0)</p>" }.joined())
                \(fixed ? "<script>document.querySelector('main').style.flex = `0 0 ${innerHeight * .8}px`</script>" : "")
                """.utf8))
        }
    }

    static let fixtureBarHeight = 56
    static let siteBars = """
        if(location.pathname=='/pinned'||location.pathname=='/tabbar'){
          document.body.insertAdjacentHTML('afterbegin','<header style="position:fixed;top:0;left:0;right:0;height:44px;background:#ddd">Site bar</header>');
          document.body.insertAdjacentHTML('beforeend','<nav style="position:fixed;bottom:0;left:0;right:0;height:\(fixtureBarHeight)px;display:flex;background:#ddd"><button style="flex:1">Shop</button><button style="flex:1">Deals</button><button style="flex:1">Account</button></nav><p id="chose" style="position:fixed;top:120px;left:20px"></p>');
          if(location.pathname=='/tabbar')document.querySelector('header').insertAdjacentHTML('beforeend','<button style="position:absolute;top:0;left:50%;height:44px;transform:translateX(-50%)">Menu</button>');
          for(const tab of document.querySelectorAll('header button,nav button'))tab.onclick=()=>document.getElementById('chose').textContent='Chose '+tab.textContent;
        }
        if(location.pathname=='/tabbar')document.documentElement.style.overflow=document.body.style.overflow='hidden';
        """

    static func blockedPopUps(timeout: TimeInterval) throws -> LocalPageFixture {
        try LocalPageFixture(timeout: timeout) { path in
            let html = switch path {
            case "/": """
                <!doctype html><meta name="viewport" content="width=device-width">
                <title>Orders</title><main style="padding:120px 24px;height:400vh">Orders</main>
                <script>window.open('/invoice'); window.open('/receipt')</script>
                """
            case "/invoice": "<p>Selected invoice</p>"
            default: "<p>Order receipt</p>"
            }
            return ("text/html", Data(html.utf8))
        }
    }

    static let readerArticle: String = {
        let paragraph = String(repeating: "The path follows the river from the bridge, past the old mill, and into the hills. ", count: 3)
        return "<article>" + String(repeating: "<p>\(paragraph)</p>", count: 12) + "</article>"
    }()

    func assertUsernameSubmission() {
        XCTAssertEqual(submissions("/login/password"), [
            "POST username=reader%40example.test&emailAtEntry=email-username&email=email-username"
        ])
    }

    func assertSignInSubmission(reveal: Bool) {
        let entry = reveal ? "&emailAtEntry=email-username" : ""
        XCTAssertEqual(submissions("/session"), [
            "POST username=reader%40example.test&password=sample123" + entry + "&email=email-username" +
            "&secretAtEntry=password-current-password&secret=password-current-password"
        ])
    }

    /// Both flows submit real forms. Include the credential hints WebKit sees at entry and submission.
    static func signIn(timeout: TimeInterval) throws -> LocalPageFixture {
        try LocalPageFixture(timeout: timeout) { path in
            if path == "/session" { return ("text/html", Data("<p>Signed in</p>".utf8)) }
            guard ["/reveal", "/login", "/login/password"].contains(path) else { return nil }
            let firstPage = path == "/login"
            let secondPage = path == "/login/password"
            let password = firstPage ? "" : """
                <input id="secret" aria-label="Password" type="password" name="password"
                       autocomplete="current-password" \(secondPage ? "required" : "hidden disabled")>
                """
            let html = """
                <!doctype html><meta name="viewport" content="width=device-width">
                <style>form { margin: 120px auto; width: 260px } input,button { font: 18px system-ui; min-height: 44px }</style>
                <form method="post" action="\(firstPage ? "/login/password" : "/session")">
                  <input id="email" aria-label="Email" type="email" name="username"
                         autocomplete="username" \(secondPage ? "readonly" : "required")>
                  \(password)
                  <button>\(secondPage ? "Sign in" : "Next")</button>
                </form>
                <script>
                const form = document.querySelector('form'), email = document.querySelector('#email');
                const password = document.querySelector('#secret');
                if (email.readOnly) email.value = sessionStorage.getItem('email');
                const hints = field => [field.type, field.autocomplete].join('-');
                form.oninput = ({target}) => { target.dataset.hints = hints(document.activeElement); };
                form.onsubmit = event => {
                  if (!password) sessionStorage.setItem('email', email.value);
                  else if (password.hidden) {
                    event.preventDefault();
                    email.readOnly = true;
                    password.hidden = password.disabled = false;
                    password.required = true;
                    form.querySelector('button').textContent = 'Sign in';
                    password.focus();
                  }
                };
                form.onformdata = ({formData}) => {
                  for (const field of form.querySelectorAll('input')) {
                    const entered = field.dataset.hints;
                    if (entered) formData.append(field.id + 'AtEntry', entered);
                    formData.append(field.id, hints(field));
                  }
                };
                </script>
                """
            return ("text/html", Data(html.utf8))
        }
    }

    private let contentSecurityPolicies: [String: String]
    private let redirects: [String: URL]
    private let noContent: String?
    private let setsCookies: [String: String]
    private let resumeHTML: (@Sendable () -> Void)?
    private let truncateFirst: String?
    private let allowsCrossOrigin: Bool
    private let credentials: String?
    private let refusal: Response
    private let forbids: String?
    private let requiresReferrer: String?
    private var signedIn: [String: [Bool]] = [:]
    private var agents: [String: [String]] = [:]
    private var cookies: [String: [String]] = [:]
    private var referrers = Set<String>()
    private let listener: NWListener
    private let queue = DispatchQueue(label: "XenonTests.LocalPage")
    private let lock = NSLock()
    private var requests: [String: [String]] = [:]
    /// Connections accepted that have not yet delivered a complete request.
    private var unfinished = 0
    private var activeConnections: [ObjectIdentifier: NWConnection] = [:]
    private var responses: [String: Int] = [:]
    private var awaitingResponse: [String: XCTestExpectation] = [:]
    private let started = ProcessInfo.processInfo.systemUptime
    private var connections = 0
    private var events: [(at: TimeInterval, event: String)] = []

    /// `credentials` is a synthetic `name:password`. Every path then answers 401 to a request without it, as a site
    /// behind HTTP Basic authentication does, with `refusal` as the body. `forbids` is a path that answers 403 even with them.
    /// `silent` accepts every connection and never reads or answers, so a load of any scheme waits until it is stopped.
    init(timeout: TimeInterval = 15, truncateFirst: String? = nil, allowsCrossOrigin: Bool = false,
         silent: Bool = false, credentials: String? = nil, refusal: Response = ("text/html", Data("<p>Sign in</p>".utf8)), forbids: String? = nil,
         requiresReferrer: String? = nil, contentSecurityPolicies: [String: String] = [:],
         redirects: [String: URL] = [:], noContent: String? = nil, setsCookies: [String: String] = [:],
         resumeHTML: (@Sendable () -> Void)? = nil,
         respond: @escaping @Sendable (String) -> Response?) throws {
        self.resumeHTML = resumeHTML
        self.truncateFirst = truncateFirst
        self.allowsCrossOrigin = allowsCrossOrigin
        self.credentials = credentials
        self.refusal = refusal
        self.forbids = forbids
        self.requiresReferrer = requiresReferrer
        self.contentSecurityPolicies = contentSecurityPolicies
        self.redirects = redirects
        self.noContent = noContent
        self.setsCookies = setsCookies
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        let ready = XCTestExpectation(description: "The loopback fixture is listening")
        listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return connection.cancel() }
            let id = lock.withLock {
                unfinished += 1
                activeConnections[ObjectIdentifier(connection)] = connection
                connections += 1
                return connections
            }
            note("#\(id) opened")
            connection.start(queue: queue)
            guard !silent else { return }
            receive(connection, id: id, header: Data(), respond: respond)
        }
        listener.start(queue: queue)
        guard XCTWaiter.wait(for: [ready], timeout: timeout) == .completed else {
            listener.cancel()
            throw URLError(.cannotConnectToHost)
        }
    }

    deinit {
        let connections = lock.withLock {
            let current = Array(activeConnections.values)
            activeConnections.removeAll()
            return current
        }
        for connection in connections { connection.cancel() }
        listener.cancel()
    }

    func url(_ path: String = "/") throws -> URL {
        let port = try XCTUnwrap(listener.port)
        return try XCTUnwrap(URL(string: "http://127.0.0.1:\(port.rawValue)\(path)"))
    }

    func sentCookieOrReferrer(_ path: String) -> Bool {
        lock.withLock { cookies[path, default: []].contains { !$0.isEmpty } || referrers.contains(path) }
    }

    /// The `Cookie` header of each request for `path`, in order. A request without one is an empty string.
    func sentCookies(_ path: String) -> [String] { lock.withLock { cookies[path, default: []] } }

    func sentReferrer(_ path: String) -> Bool { lock.withLock { referrers.contains(path) } }

    /// Whether each request for `path`, in order, carried the fixture's credentials.
    func signedInRequests(_ path: String) -> [Bool] { lock.withLock { signedIn[path, default: []] } }

    /// The browser name each request for `path` carried, in order.
    func userAgents(_ path: String) -> [String] { lock.withLock { agents[path, default: []] } }

    func count(_ path: String) -> Int { submissions(path).count }

    func submissions(_ path: String) -> [String] { lock.withLock { requests[path, default: []] } }

    /// Connections still without a complete request, complete requests for `path` and responses finished for it,
    /// so a stalled navigation can say whether nothing arrived, the request was incomplete or the response never finished.
    func traffic(_ path: String) -> (unfinished: Int, requests: Int, responses: Int) {
        lock.withLock { (unfinished, requests[path, default: []].count, responses[path, default: 0]) }
    }

    /// Records a step of the test in the fixture's own timeline, so a stalled navigation shows how long after the
    /// action each connection opened, what it sent and when its response finished. Returns the event's index.
    @discardableResult
    func mark(_ step: String) -> Int { note(step) }

    /// Adds what the app reports it did at `uptime`, on the host clock the fixture keeps, to the timeline.
    func note(_ event: String, atUptime uptime: TimeInterval) {
        lock.withLock { events.append((uptime - started, event)) }
    }

    /// The timeline from `index` on, in time order: seconds since the fixture started listening, then the event.
    /// Routes and connection numbers only, never bodies or headers.
    func trace(from index: Int = 0) -> String {
        lock.withLock {
            guard events.indices.contains(index) else { return "" }
            let from = events[index].at
            return events.filter { $0.at >= from }.sorted { $0.at < $1.at }
                .map { String(format: "%.2fs ", $0.at) + $0.event }.joined(separator: "; ")
        }
    }

    @discardableResult
    private func note(_ event: String) -> Int {
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        return lock.withLock {
            events.append((elapsed, event))
            return events.count - 1
        }
    }

    /// Register before navigation so even a fast loopback response is observed.
    func nextResponse(for path: String) -> XCTestExpectation {
        let sent = XCTestExpectation(description: "Local server finished responding to GET " + path)
        lock.withLock { awaitingResponse[path] = sent }
        return sent
    }

    private func close(_ connection: NWConnection, id: Int, _ reason: String, releaseUnfinished: Bool) {
        note("#\(id) \(reason)")
        let removed = lock.withLock {
            let removed = activeConnections.removeValue(forKey: ObjectIdentifier(connection)) != nil
            if removed, releaseUnfinished { unfinished = max(0, unfinished - 1) }
            return removed
        }
        if removed { connection.cancel() }
    }

    private func receive(_ connection: NWConnection, id: Int, header: Data,
                         respond: @escaping @Sendable (String) -> Response?) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] chunk, _, complete, _ in
            guard let self else { return connection.cancel() }
            guard let chunk else {
                return self.close(connection, id: id, "closed by the client", releaseUnfinished: true)
            }
            let received = header + chunk
            // A TLS ClientHello (from HTTPS-First fallback) or other non-HTTP bytes will never end in \r\n\r\n.
            // Close immediately so WebKit falls back to HTTP without waiting seconds for a TLS handshake timeout.
            if let first = received.first, !(UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(first) {
                return self.close(connection, id: id, String(format: "sent non-HTTP 0x%02x, closed", first),
                                  releaseUnfinished: true)
            }
            let parts = String(decoding: received, as: UTF8.self).components(separatedBy: "\r\n\r\n")
            let length = parts[0].components(separatedBy: "\r\n").first {
                $0.lowercased().hasPrefix("content-length:")
            }.flatMap { Int($0.dropFirst("Content-Length:".count).trimmingCharacters(in: .whitespaces)) } ?? 0
            guard parts.count > 1, parts[1].utf8.count >= length else {
                if complete || received.count > 16_384 {
                    self.close(connection, id: id, "closed with an incomplete request", releaseUnfinished: true)
                } else { self.receive(connection, id: id, header: received, respond: respond) }
                return
            }
            let fields = parts[0].split(separator: " ", maxSplits: 2)
            guard fields.count == 3 else {
                return self.close(connection, id: id, "sent a malformed request", releaseUnfinished: true)
            }
            let path = String(fields[1])
            note("#\(id) \(fields[0]) \(path)")
            let admitted = credentials.map { credentials in
                let expected = "basic " + Data(credentials.utf8).base64EncodedString()
                return parts[0].components(separatedBy: "\r\n").contains {
                    $0.lowercased() == "authorization: " + expected.lowercased()
                }
            }
            let sent = lock.withLock {
                if let admitted { signedIn[path, default: []].append(admitted) }
                for header in parts[0].components(separatedBy: "\r\n") where header.lowercased().hasPrefix("user-agent:") {
                    agents[path, default: []].append(header.dropFirst("user-agent:".count).trimmingCharacters(in: .whitespaces))
                }
                for header in parts[0].lowercased().components(separatedBy: "\r\n") {
                    if header.hasPrefix("referer:") { referrers.insert(path) }
                }
                let cookie = parts[0].components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("cookie:") }
                cookies[path, default: []].append(cookie?.dropFirst("cookie:".count).trimmingCharacters(in: .whitespaces) ?? "")
                requests[path, default: []].append("\(fields[0]) \(parts[1])")
                unfinished = max(0, unfinished - 1)
                return awaitingResponse.removeValue(forKey: path)
            }
            let finish = {
                self.note("#\(id) answered \(path)")
                self.lock.withLock { self.responses[path, default: 0] += 1 }
                sent?.fulfill()
            }
            let refused = admitted == false
            guard let reply = refused ? refusal : respond(path) else {
                self.close(connection, id: id, "refused \(path)", releaseUnfinished: false)
                return finish()
            }
            let cors = allowsCrossOrigin ? "Access-Control-Allow-Origin: *\r\n" : ""
            let policy = contentSecurityPolicies[path].map { "Content-Security-Policy: \($0)\r\n" } ?? ""
            let cookie = setsCookies[path].map { "Set-Cookie: \($0)\r\n" } ?? ""
            let forbidden = path == forbids || (path == requiresReferrer && !parts[0].lowercased().contains("\r\nreferer:"))
            let status: String
            if refused { status = "401 Unauthorized\r\nWWW-Authenticate: Basic realm=\"Fixture\"" }
            else if forbidden { status = "403 Forbidden" }
            else if let target = redirects[path] { status = "302 Found\r\nLocation: \(target.absoluteString)" }
            else if path == noContent { status = "204 No Content" }
            else { status = "200 OK" }
            let empty = status == "204 No Content"
            // Always name the type. WebKit guesses a missing one, which holds the response for seconds on a busy Mac.
            let content = "Content-Type: \(reply.mime)\r\n" + (empty ? "" : "Content-Length: \(reply.body.count)\r\n")
            let head = "HTTP/1.1 \(status)\r\n\(cors)\(policy)\(cookie)\(content)Cache-Control: no-store\r\nConnection: close\r\n\r\n"
            let truncated = path == truncateFirst && count(path) == 1
            let body = empty ? Data() : truncated ? reply.body.prefix(reply.body.count / 2) : reply.body
            // Send a clean TCP FIN with the response instead of aborting the socket while WebKit still drains it.
            var response = Data(head.utf8) + body
            if let resumeHTML, reply.mime == "text/html", !body.isEmpty {
                // Stream all but the final byte so WebKit can commit while the parser is still active.
                connection.send(content: response.dropLast(), completion: .idempotent)
                response = response.suffix(1)
                resumeHTML()
            }
            connection.send(content: response, contentContext: .finalMessage, isComplete: true,
                            completion: .contentProcessed { [weak self] error in
                if error == nil { finish() }
                if error != nil || truncated {
                    self?.close(connection, id: id, error == nil ? "truncated, closed" : "send failed, closed",
                                releaseUnfinished: false)
                } else {
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] _, _, _, _ in
                        self?.close(connection, id: id, "closed after its response", releaseUnfinished: false)
                    }
                }
            })
        }
    }
}
#endif
