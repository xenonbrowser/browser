import Foundation

/// Daily browsing totals stay on this device and in its backups, outside Sync, feedback and diagnostics.
/// Only Troubleshooting sees affected hosts. About can share selected counts without site names.
///
/// Each month is one file under the ID of the device that wrote it. A restored backup keeps the earlier device's
/// files and starts new ones beside them, so no two devices ever write the same file.
public final class BrowsingTotals: @unchecked Sendable {
    public enum Event: Sendable {
        /// A page visited, or with -1 a visit taken back.
        case page(host: String, Int = 1)
        case time(seconds: Int)
        case search(engine: String)
        /// A new tab, with how many are now open.
        case tab(open: Int)
        case action(String)
        /// The name of a search shortcut, such as `wikipedia` for `!w`, never the words after it.
        case bang(String)
        /// The version of Xenon in use that day.
        case version(String)
        case pageFailed(PageErrorKind, host: String? = nil)
        case tally(Tally, Int = 1)
    }

    /// Plain counts. A raw value is the name in the file, so it never changes. Nothing is written for a count of zero.
    public enum Tally: String, Sendable {
        case downloads, popUpsBlocked, linksCleaned, bannersAnswered, articles, tabsClosed, tabsReopened, linksReceived,
             pagesDarkened
        /// How often an iPhone Duo was opened.
        case unfolds
        case secondsListened
        /// In points, the unit the screen scrolls in.
        case pointsScrolled
    }

    /// Counts keep their names in the file, so a version that does not know one still carries it along.
    struct Day: Codable, Equatable {
        var counts: [String: Int] = [:]
        var sites: [String: Int] = [:]
        /// Absent on older days. A failed page may never have made it into sites.
        var failuresBySite: [String: [String: Int]]?
        /// The first and last moments counted, which say whether a cleared range touches the day in any time zone.
        var first: Date
        var last: Date

        mutating func add(_ event: Event, at date: Date, hour: Int) {
            func added(_ amount: Int, to total: Int?) -> Int? {
                let sum = (total ?? 0) + amount
                return sum > 0 ? sum : nil
            }
            func count(_ key: String, _ amount: Int = 1) { counts[key] = added(amount, to: counts[key]) }
            switch event {
            case .page(let host, let amount):
                count("pages", amount)
                sites[host] = added(amount, to: sites[host])
            case .time(let seconds): count("seconds.\(hour)", seconds)
            case .search(let engine): count("search.\(engine)")
            case .tab(let open):
                count("tabs")
                counts["mostTabs"] = max(open, counts["mostTabs"] ?? 0)
            case .action(let name): count("action.\(name)")
            case .bang(let key): count("bang.\(key)")
            case .version(let name): counts["version.\(name)"] = 1
            case .pageFailed(let kind, let host):
                count("failed.\(kind.rawValue)")
                if let host {
                    if failuresBySite == nil { failuresBySite = [:] }
                    failuresBySite?[host, default: [:]][kind.rawValue, default: 0] += 1
                }
            case .tally(let tally, let amount): count(tally.rawValue, amount)
            }
            first = min(first, date)
            last = max(last, date)
        }
    }

    private typealias Month = [String: Day]

    private let directory: URL
    // Storage can stall, so it waits on this queue and never on the main actor or Swift's own threads.
    // Everything below belongs to the queue, which also keeps an erasure in order with the counts around it.
    private let queue = DispatchQueue(label: "xenon.browsingTotals", qos: .utility)
    private var current: (file: URL, days: Month, saved: Bool)?

    public init(directory: URL) { self.directory = directory }

    private static func dayKey(_ date: DateComponents) -> String {
        String(format: "%04d-%02d-%02d", date.year ?? 0, date.month ?? 0, date.day ?? 0)
    }

    public func add(_ event: Event, at date: Date = Date(), in zone: TimeZone = .current) {
        queue.async { [self] in
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            let now = calendar.dateComponents([.year, .month, .day, .hour], from: date)
            let day = Self.dayKey(now)
            guard open(String(day.prefix(7))) else { return }
            current?.days[day, default: Day(first: date, last: date)].add(event, at: date, hour: now.hour ?? 0)
            current?.saved = false
            // Time and scrolling arrive every few seconds. They wait for the next other count, or for `finish()`.
            switch event {
            case .time, .tally(.pointsScrolled, _): break
            default: save()
            }
        }
    }

    /// Erases the names of matching sites on every day the range touches, or on all days. The counts stay.
    public func eraseSites(in range: Range<Date>? = nil, where matches: @escaping @Sendable (String) -> Bool = { _ in true }) {
        queue.async { [self] in
            save()
            current = nil
            for file in months() {
                // A month that cannot be read or saved again could still name a site. One that is only locked stays:
                // nobody can ask for this before the first unlock, but a launch in the background repeats it.
                var days: Month
                do { days = try read(file) } catch CocoaError.fileReadNoPermission { continue } catch {
                    try? FileManager.default.removeItem(at: file)
                    continue
                }
                var changed = false
                for (key, day) in days where range.map({ $0.lowerBound <= day.last && day.first < $0.upperBound }) ?? true {
                    var hosts = Set(day.sites.keys)
                    if let failures = day.failuresBySite { hosts.formUnion(failures.keys) }
                    for host in hosts where matches(host) {
                        days[key]?.sites[host] = nil
                        days[key]?.failuresBySite?[host] = nil
                        changed = true
                    }
                }
                if changed, !write(days, to: file) { try? FileManager.default.removeItem(at: file) }
            }
        }
    }

    public func eraseAll() {
        queue.async { [self] in
            current = nil
            try? FileManager.default.removeItem(at: directory)
        }
    }

    /// A deliberately narrow projection. No site names, version history, engine names or recorder IDs.
    public struct Summary: Sendable {
        public fileprivate(set) var first: Date?
        public fileprivate(set) var days = 0
        public fileprivate(set) var pages = 0
        public fileprivate(set) var tabs = 0
        public fileprivate(set) var popUpsBlocked = 0
    }

    // On the totals queue, include pending changes once, even if enumeration uses relative URLs.
    private func forEachDay(since start: String? = nil, _ visit: (String, Day) -> Void) {
        func include(_ month: Month) {
            for (key, day) in month where start.map({ key >= $0 }) ?? true { visit(key, day) }
        }
        if let current { include(current.days) }
        let currentPath = current?.file.standardizedFileURL.path
        for file in months() where file.standardizedFileURL.path != currentPath {
            if let start, file.lastPathComponent.prefix(7) < start.prefix(7) { continue }
            if let days = try? read(file) { include(days) }
        }
    }

    public func summary() async -> Summary {
        await withCheckedContinuation { done in
            queue.async { [self] in
                var summary = Summary()
                var dates = Set<String>()
                forEachDay { date, day in
                    dates.insert(date)
                    summary.first = min(summary.first ?? day.first, day.first)
                    summary.pages += day.counts["pages", default: 0]
                    summary.tabs += day.counts["tabs", default: 0]
                    summary.popUpsBlocked += day.counts[Tally.popUpsBlocked.rawValue, default: 0]
                }
                summary.days = dates.count
                done.resume(returning: summary)
            }
        }
    }

    /// Troubleshooting gets only observations about failures, never the underlying record.
    public enum Finding: Identifiable, Equatable, Sendable {
        case moreFailuresSinceUpdate
        case failures(PageErrorKind, Int, sites: [SiteCount])

        public var id: PageErrorKind? {
            if case let .failures(kind, _, _) = self { return kind }
            return nil
        }
    }

    public struct SiteCount: Equatable, Sendable {
        /// Counts from before site attribution or after a history clear have no host.
        public let host: String?
        public let count: Int
    }

    private static let minimumPagesPerVersion = 20

    private struct Failures {
        var pages = 0
        var reasons: [PageErrorKind: Int] = [:]
        var count: Int { reasons.values.reduce(0, +) }
        // A failed navigation does not retain its visit.
        var share: Double { Double(count) / max(1, Double(pages) + Double(count)) }
        var noteworthy: Bool { count >= 3 && share >= 0.05 }

        mutating func include(_ day: Day) {
            pages += day.counts["pages", default: 0]
            for kind in PageErrorKind.allCases {
                reasons[kind, default: 0] += day.counts["failed.\(kind.rawValue)", default: 0]
            }
        }
    }

    public func findings(version: String, at date: Date = Date(), in zone: TimeZone = .current) async -> [Finding] {
        await withCheckedContinuation { done in
            queue.async { [self] in
                var calendar = Calendar(identifier: .gregorian)
                calendar.timeZone = zone
                func key(daysAgo: Int) -> String {
                    let day = calendar.date(byAdding: .day, value: -daysAgo, to: date) ?? date
                    return Self.dayKey(calendar.dateComponents([.year, .month, .day], from: day))
                }
                let today = key(daysAgo: 0), week = key(daysAgo: 6)
                var days: [String: [Day]] = [:]
                forEachDay(since: key(daysAgo: 13)) { key, day in
                    guard key <= today else { return }
                    days[key, default: []].append(day)
                }
                done.resume(returning: Self.findings(days: days, since: week, version: version))
            }
        }
    }

    private static func findings(days: [String: [Day]], since week: String, version: String) -> [Finding] {
        var recent = Failures()
        var byReason: [PageErrorKind: [String: Int]] = [:]
        for (key, records) in days where key >= week {
            for day in records {
                recent.include(day)
                for (host, counts) in day.failuresBySite ?? [:] {
                    for (key, count) in counts {
                        guard let kind = PageErrorKind(rawValue: key) else { continue }
                        byReason[kind, default: [:]][host, default: 0] += count
                    }
                }
            }
        }

        // A site can be worth inspecting even when the overall failure rate is low.
        guard !byReason.isEmpty || recent.noteworthy else { return [] }
        var result: [Finding] = []
        if recent.noteworthy, !version.isEmpty, roseAfterUpdate(days, version: version) {
            result.append(.moreFailuresSinceUpdate)
        }
        let categories = PageErrorKind.allCases.sorted {
            recent.reasons[$0, default: 0] > recent.reasons[$1, default: 0]
        }
        for kind in categories {
            guard let count = recent.reasons[kind], count > 0 else { continue }
            let named = byReason[kind, default: [:]]
            var sites = named.sorted {
                $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value
            }.map { SiteCount(host: $0.key, count: $0.value) }
            let unavailable = count - named.values.reduce(0, +)
            if unavailable > 0 { sites.append(SiteCount(host: nil, count: unavailable)) }
            result.append(.failures(kind, count, sites: sites))
        }
        return result
    }

    /// Compare only the two latest runs of a single known version. An update day can belong to both.
    private static func roseAfterUpdate(_ days: [String: [Day]], version: String) -> Bool {
        var before = Failures(), after = Failures()
        var previous: String?
        let current = "version." + version
        for key in days.keys.sorted(by: >) {
            let records = days[key, default: []]
            let versions = records.map { $0.counts.keys.filter { $0.hasPrefix("version.") } }
            guard let name = versions.first?.first, name != "version.",
                  versions.allSatisfy({ $0 == [name] }) else { continue }
            if name == current && previous == nil {
                for day in records { after.include(day) }
            } else {
                guard name.compare(current, options: .numeric) == .orderedAscending,
                      previous == nil || previous == name else { break }
                previous = name
                for day in records { before.include(day) }
            }
        }
        return before.pages >= minimumPagesPerVersion && after.pages >= minimumPagesPerVersion
            && after.count >= 3 && after.share >= before.share + 0.05 && after.share >= before.share * 2
    }

    /// Saves what has been counted and waits for everything asked for before.
    public func finish() async {
        await withCheckedContinuation { done in
            queue.async { [self] in
                save()
                done.resume()
            }
        }
    }

    /// Makes `month` the one being counted. False while its file or this device's ID cannot be read, as before the
    /// first unlock, so that nothing replaces a file that is only locked.
    private func open(_ month: String) -> Bool {
        guard let recorder = recorder() else { return false }
        let file = directory.appending(path: "\(recorder)/\(month).json")
        if current?.file == file { return true }
        save()
        guard FileManager.default.fileExists(atPath: file.path) else {
            current = (file, [:], false)
            return true
        }
        do { current = (file, try read(file), true) } catch is DecodingError {
            // Damaged beyond use, so the month starts over.
            current = (file, [:], false)
        } catch { return false }
        return true
    }

    /// The ID this device writes under. Backups leave it out, so a restored device gets its own.
    private func recorder() -> String? {
        var file = directory.appending(path: "recorder")
        if FileManager.default.fileExists(atPath: file.path) { return try? String(contentsOf: file, encoding: .utf8) }
        let id = UUID().uuidString
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(id.utf8).write(to: file, options: Self.protection)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try file.setResourceValues(values)
            return id
        } catch {
            try? FileManager.default.removeItem(at: file)
            return nil
        }
    }

    private func months() -> [URL] {
        let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)?.allObjects as? [URL]
        return (files ?? []).filter { $0.pathExtension == "json" }
    }

    private func read(_ file: URL) throws -> Month {
        try JSONDecoder().decode(Month.self, from: Data(contentsOf: file))
    }

    // ponytail: rewrites the month each time, tens of kilobytes at most. Split it by day if that ever shows up.
    private func save() {
        guard let month = current, !month.saved else { return }
        current?.saved = write(month.days, to: month.file)
    }

    private func write(_ days: Month, to file: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(days).write(to: file, options: Self.protection)
            return true
        } catch { return false }
    }

    private static let protection: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
}
