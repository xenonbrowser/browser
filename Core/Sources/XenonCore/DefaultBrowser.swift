import Foundation
import Observation

/// One owner for every scene. Only the first offer and a return from Default Apps may spend an answer.
@MainActor
@Observable
public final class DefaultBrowser {
    public struct RateLimit: Error {
        public let retry: Date?
        public init(retry: Date?) { self.retry = retry }
    }

    public let eligible: Bool
    public private(set) var status: Bool?
    public var showsOffer: Bool {
        eligible && attempted && !checking && !done && status == false
    }

    private let defaults: UserDefaults
    private let now: () -> Date
    private let check: @MainActor () async throws -> Bool
    private var attempted: Bool
    private var done: Bool
    private var opening = false
    private var checking = false
    private var returnedDuringCheck = false

    private enum Key {
        static let attempted = "xenon.defaultBrowser.attempted"
        static let done = "xenon.defaultBrowser.offerDone"
        static let pending = "xenon.defaultBrowser.pendingReturn"
        static let dates = "xenon.defaultBrowser.answers"
        static let retry = "xenon.defaultBrowser.retry"
        static let last = "xenon.defaultBrowser.lastAnswer"
        static let current = "xenon.defaultBrowser.current"
    }

    public init(eligible: Bool, defaults: UserDefaults, now: @escaping () -> Date = Date.init,
                check: @escaping @MainActor () async throws -> Bool) {
        self.eligible = eligible
        self.defaults = defaults
        self.now = now
        self.check = check
        attempted = defaults.bool(forKey: Key.attempted)
        done = defaults.bool(forKey: Key.done)
        if eligible && defaults.bool(forKey: Key.current) {
            status = defaults.object(forKey: Key.last) as? Bool
        }
    }

    public func prepareOffer(isPrivate: Bool, owesNotes: Bool, isVisible: Bool = true) async {
        // Older builds recorded an attempt even when the check gave no answer.
        guard eligible, isVisible, !isPrivate, !owesNotes, !done, !checking,
              !attempted || status == nil, await refresh() else { return }
        defaults.set(true, forKey: Key.attempted)
        attempted = true
    }

    public func dismissOffer() {
        done = true
        defaults.set(true, forKey: Key.done)
    }

    public func openSettings(_ open: @MainActor () async -> Bool) async {
        guard eligible, !opening else { return }
        opening = true
        defer { opening = false }
        guard await open() else { return }
        dismissOffer()
        // A successful handoff invalidates the checkmark, but tells us nothing about the user's choice.
        status = nil
        defaults.set(false, forKey: Key.current)
        defaults.set(true, forKey: Key.pending)
    }

    public func returnedToApp() async {
        guard eligible, defaults.bool(forKey: Key.pending) else { return }
        defaults.set(false, forKey: Key.pending)
        if checking {
            returnedDuringCheck = true
        } else {
            _ = await refresh()
        }
    }

    /// True only when the check confirmed the current setting.
    private func refresh() async -> Bool {
        checking = true
        defer { checking = false }
        repeat {
            returnedDuringCheck = false
            let date = now()
            if let retry = defaults.object(forKey: Key.retry) as? Date, retry > date { return false }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = .gmt
            var answers = defaults.array(forKey: Key.dates) as? [Date] ?? []
            answers.removeAll { calendar.date(byAdding: .year, value: 1, to: $0)! <= date }
            guard answers.count < 4 else { return false }
            do {
                let answer = try await check()
                answers.append(now())
                defaults.set(answers, forKey: Key.dates)
                // A reply from before a visit counts against the budget but cannot confirm the new choice.
                if !returnedDuringCheck && !defaults.bool(forKey: Key.pending) {
                    defaults.set(answer, forKey: Key.last)
                    defaults.set(true, forKey: Key.current)
                    status = answer
                    return true
                }
            } catch let limit as RateLimit {
                defaults.set(limit.retry, forKey: Key.retry)
            } catch {
                // Leave the next eligible check available.
            }
        } while returnedDuringCheck
        return false
    }
}
