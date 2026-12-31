import Foundation

/// Daily browsing totals are independent of Xenon Sync, feedback and diagnostics.
/// About can offer a user-initiated share of selected counts. It never includes site names.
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
        case pageFailed(PageErrorKind)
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
        /// The first and last moments counted, which say whether a cleared range touches the day in any time zone.
        var first: Date
        var last: Date
        #if XENON_FEATURE_REPORT_SYNC
        // A new visit after a clear is distinct from a stale copy of the day.
        var cleared: [UUID]?
        #endif

        mutating func combine(_ other: Day) {
            first = min(first, other.first)
            last = max(last, other.last)
            for (key, count) in other.counts {
                if key == "mostTabs" { counts[key] = max(counts[key] ?? 0, count) }
                else if key.hasPrefix("version.") { counts[key] = 1 }
                else { counts[key, default: 0] += count }
            }
            sites.merge(other.sites, uniquingKeysWith: +)
        }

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
            case .pageFailed(let kind): count("failed.\(kind.rawValue)")
            case .tally(let tally, let amount): count(tally.rawValue, amount)
            }
            first = min(first, date)
            last = max(last, date)
        }
    }

    typealias Month = [String: Day]

    let directory: URL
    // Storage can stall, so it waits on this queue and never on the main actor or Swift's own threads.
    // Everything below belongs to the queue, which also keeps an erasure in order with the counts around it.
    let queue = DispatchQueue(label: "xenon.browsingTotals", qos: .utility)
    private var current: (file: URL, days: Month, saved: Bool)?

    #if XENON_FEATURE_REPORT_SYNC
    var transfer = Transfer()
    #endif

    public init(directory: URL) { self.directory = directory }

    public func add(_ event: Event, at date: Date = Date(), in zone: TimeZone = .current) {
        queue.async { [self] in
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            let now = calendar.dateComponents([.year, .month, .day, .hour], from: date)
            let month = String(format: "%04d-%02d", now.year ?? 0, now.month ?? 0)
            guard open(month) else { return }
            let day = month + String(format: "-%02d", now.day ?? 0)
            current?.days[day, default: Day(first: date, last: date)].add(event, at: date, hour: now.hour ?? 0)
            current?.saved = false
            // Time and scrolling arrive every few seconds. They wait for the next other count, or for `finish()`.
            switch event {
            case .time, .tally(.pointsScrolled, _): break
            default: save()
            }
        }
    }

    /// A rule can apply to days that have not reached this device yet.
    public enum Sites: Sendable {
        case all, host(String), domains(Set<String>), adult

        func matches(_ host: String, adult: AdultSiteList?) -> Bool {
            switch self {
            case .all: true
            case .host(let name): name == host
            case .domains(let sites): DomainName.matches(host, in: sites)
            case .adult: adult?.contains(host) ?? AdultSiteList.hasAdultTLD(host)
            }
        }
    }

    /// Erases the names of matching sites on every day the range touches, or on all days. The counts stay.
    public func eraseSites(in range: Range<Date>? = nil, matching sites: Sites = .all, replay: Bool = false) {
        let adult = AdultSiteList.bundled.current
        queue.async { [self] in
            #if XENON_FEATURE_REPORT_SYNC
            // Reapplying saved exclusions during launch must not create a fresh marker each time.
            let marker = replay ? nil : rememberRemoval(sites, range: range, adult: adult)
            #endif
            editMonths { days in
                var changed = false
                for (key, day) in days where range.map({ $0.lowerBound <= day.last && day.first < $0.upperBound }) ?? true {
                    let kept = day.sites.filter { !sites.matches($0.key, adult: adult) }
                    #if XENON_FEATURE_REPORT_SYNC
                    if let marker, marker.canAcknowledge(using: adult) {
                        days[key]?.cleared = (day.cleared ?? []) + [marker.id]
                        changed = true
                    }
                    #endif
                    if kept.count != day.sites.count {
                        days[key]?.sites = kept
                        changed = true
                    }
                }
                return changed
            }
        }
    }

    func editMonths(_ edit: (inout Month) -> Bool) {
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
            if edit(&days), !write(days, to: file) { try? FileManager.default.removeItem(at: file) }
        }
    }

    public func eraseAll() {
        queue.async { [self] in
            #if XENON_FEATURE_REPORT_SYNC
            stopTransfer(remove: true)
            #endif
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

    public func summary() async -> Summary {
        let days = await combinedDays()
        var summary = Summary()
        summary.days = days.count
        for day in days.values {
            summary.first = min(summary.first ?? day.first, day.first)
            summary.pages += day.counts["pages", default: 0]
            summary.tabs += day.counts["tabs", default: 0]
            summary.popUpsBlocked += day.counts[Tally.popUpsBlocked.rawValue, default: 0]
        }
        return summary
    }

    func combinedDays() async -> Month {
        await withCheckedContinuation { done in
            queue.async { [self] in
                var days = Month()
                func include(_ month: Month) {
                    days.merge(month) { left, right in
                        var result = left
                        result.combine(right)
                        return result
                    }
                }
                #if XENON_FEATURE_REPORT_SYNC
                for month in transfer.others.values { include(month) }
                #endif
                if let current { include(current.days) }
                let currentPath = current?.file.standardizedFileURL.path
                for file in months() where file.standardizedFileURL.path != currentPath {
                    #if XENON_FEATURE_REPORT_SYNC
                    if transfer.others[Self.identity(file)] != nil { continue }
                    #endif
                    if let days = try? read(file) { include(days) }
                }
                done.resume(returning: days)
            }
        }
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

    func months() -> [URL] {
        let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)?.allObjects as? [URL]
        return (files ?? []).filter { $0.pathExtension == "json" }
    }

    func read(_ file: URL) throws -> Month {
        try JSONDecoder().decode(Month.self, from: Data(contentsOf: file))
    }

    // ponytail: rewrites the month each time, tens of kilobytes at most. Split it by day if that ever shows up.
    func save() {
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
