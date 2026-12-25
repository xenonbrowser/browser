import AppIntents
import SwiftUI
import WidgetKit

@main
struct XenonWidgets: WidgetBundle {
    var body: some Widget {
        SearchWidget()
        BrowserControl(path: "search", title: "Search Xenon", icon: "magnifyingglass")
        BrowserControl(path: "private", title: "New Private Tab", icon: "hand.raised")
        BrowserControl(path: "favorites", title: "Favorites", icon: "star")
    }
}

private struct BrowserControl: ControlWidget {
    let path: String
    let title: LocalizedStringResource
    let icon: String
    init() { self.init(path: "search", title: "Search Xenon", icon: "magnifyingglass") }
    init(path: String, title: LocalizedStringResource, icon: String) {
        self.path = path
        self.title = title
        self.icon = icon
    }
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "Xenon." + path) {
            ControlWidgetButton(action: BrowserControlIntent(path)) {
                Label(String(localized: title), systemImage: icon)
            }
        }.displayName(title)
    }
}

/// Unlike the foreground controls, these actions run inside the widget extension.
struct LibraryIntent: AppIntent {
    static let title: LocalizedStringResource = "Browse Saved Pages"
    static let isDiscoverable = false

    @Parameter(title: "Collection") var collection: String
    @Parameter(title: "Page") var offset: Int
    @Parameter(title: "Size") var size: Int
    @Parameter(title: "Article") var article: String?
    @Parameter(title: "Read") var read: Bool?

    init() {}

    init(_ section: BrowserEntry.Collection, offset: Int, family: WidgetFamily, marking page: BrowserEntry.Page? = nil) {
        collection = section.rawValue
        self.offset = offset
        size = family.rawValue
        article = page?.id.uuidString
        read = page?.read.map { !$0 }
    }

    static func key(_ size: Int, _ section: BrowserEntry.Collection? = nil) -> String {
        "library.\(size).\(section?.rawValue ?? "selected")"
    }

    func perform() async throws -> some IntentResult {
        guard let section = BrowserEntry.Collection(rawValue: collection), offset >= 0 else { return .result() }
        if let article, let id = UUID(uuidString: article), let read, section == .reading {
            let directory = try BrowserEntry.directory()
            let saved = try BrowserEntry.widgetPages(in: directory)["reading"] ?? []
            if saved.contains(where: { $0.id == id }) {
                try BrowserEntry.ReadingChange(id: id, read: read).save(in: directory)
            }
        } else {
            UserDefaults.standard.set(collection, forKey: Self.key(size))
            UserDefaults.standard.set(offset, forKey: Self.key(size, section))
        }
        WidgetCenter.shared.reloadTimelines(ofKind: "Xenon.Search")
        return .result()
    }
}

private extension WidgetFamily {
    var showsAllCollections: Bool { self != .systemSmall && self != .systemMedium }

    var pageSize: Int {
        if #available(iOS 27.0, *), self == .systemExtraLargePortrait { return 3 }
        return 2
    }
}

private struct SearchWidget: Widget, TimelineProvider {
    struct Entry: TimelineEntry {
        var date = Date.now
        let collection: BrowserEntry.Collection
        let library: [String: [BrowserEntry.Page]]
        var offsets: [String: Int] = [:]
        var unavailable = false
        var appearance: BrowserEntry.WidgetSnapshot.Appearance?
        var theme: XenonTheme { XenonTheme.Collection.shown(appearance, at: date).palette }

        func offset(_ section: BrowserEntry.Collection) -> Int {
            let value = offsets[section.rawValue] ?? 0
            return library[section.rawValue]?.indices.contains(value) == true ? value : 0
        }

        func pages(_ section: BrowserEntry.Collection, family: WidgetFamily) -> [BrowserEntry.Page] {
            Array((library[section.rawValue] ?? []).dropFirst(offset(section)).prefix(family.pageSize))
        }
    }

    nonisolated func placeholder(in context: Context) -> Entry {
        Entry(collection: .reading, library: [
            "favorite": [.init(id: UUID(), title: "Xenon"), .init(id: UUID(), title: "Observatory")],
            "bookmark": [.init(id: UUID(), title: "Moon phases"), .init(id: UUID(), title: "Star charts")],
            "reading": [.init(id: UUID(), title: "The night sky this month", read: false),
                        .init(id: UUID(), title: "A guide to the planets", read: true)]
        ])
    }

    nonisolated func getSnapshot(in context: Context, completion: @escaping (Entry) -> Void) {
        completion(context.isPreview ? placeholder(in: context) : load(context.family))
    }

    nonisolated func getTimeline(in context: Context, completion: @escaping (Timeline<Entry>) -> Void) {
        let entry = load(context.family)
        let policy: TimelineReloadPolicy = entry.unavailable ? .after(Date.now.addingTimeInterval(900)) : .never
        // Christmas week starts and ends on time, even if Xenon stays closed.
        var entries = [entry]
        while entry.appearance?.christmas == true, entries.count < 3,
              let change = XenonTheme.Collection.christmasWeekChange(after: entries[entries.count - 1].date) {
            var next = entry
            next.date = change
            entries.append(next)
        }
        completion(Timeline(entries: entries, policy: policy))
    }

    nonisolated private func load(_ family: WidgetFamily) -> Entry {
        let state = UserDefaults.standard
        let directory = try? BrowserEntry.directory()
        let saved = directory.flatMap { try? BrowserEntry.widgetSnapshot(in: $0) }
        // The snapshot is unreadable while the device is locked. The last theme stands in for it.
        if let saved { state.set(try? JSONEncoder().encode(saved.appearance), forKey: "appearance") }
        let appearance = saved?.appearance ?? state.data(forKey: "appearance").flatMap {
            try? JSONDecoder().decode(BrowserEntry.WidgetSnapshot.Appearance.self, from: $0)
        }
        // A launcher never shows titles, even on a locked device.
        if family == .systemSmall {
            return Entry(collection: .favorite, library: [:], unavailable: saved == nil, appearance: appearance)
        }
        let size = family.rawValue
        let selected = state.string(forKey: LibraryIntent.key(size)).flatMap(BrowserEntry.Collection.init(rawValue:))
        do {
            let library = try BrowserEntry.widgetPages(in: BrowserEntry.directory())
            let offsets = Dictionary(uniqueKeysWithValues: BrowserEntry.Collection.allCases.map {
                ($0.rawValue, state.integer(forKey: LibraryIntent.key(size, $0)))
            })
            let initial: BrowserEntry.Collection = library["reading"]?.isEmpty == false ? .reading : .favorite
            return Entry(collection: selected ?? initial, library: library, offsets: offsets, appearance: appearance)
        } catch {
            return Entry(collection: selected ?? .favorite, library: [:], unavailable: true, appearance: appearance)
        }
    }

    private var families: [WidgetFamily] {
        var sizes: [WidgetFamily] = [.systemSmall, .systemMedium, .systemLarge, .systemExtraLarge]
        if #available(iOS 27.0, *) { sizes.append(.systemExtraLargePortrait) }
        return sizes
    }

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "Xenon.Search", provider: self) { entry in
            LibraryWidgetView(entry: entry)
        }
        .configurationDisplayName("Xenon Library")
        .description("Browse favorites and bookmarks, or mark articles read without opening Xenon.")
        .supportedFamilies(families)
    }
}

private extension BrowserEntry.Collection {
    var title: String {
        switch self {
        case .favorite: "Favorites"
        case .bookmark: "Bookmarks"
        case .reading: "Reading List"
        }
    }

    var symbol: String {
        switch self {
        case .favorite: "star.fill"
        case .bookmark: "bookmark.fill"
        case .reading: "eyeglasses"
        }
    }
}

private struct LibraryWidgetView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.widgetRenderingMode) private var mode
    @Environment(\.colorScheme) private var scheme
    @Environment(\.displayScale) private var scale
    let entry: SearchWidget.Entry
    private var compact: Bool { family == .systemSmall }
    private var wide: Bool { family == .systemExtraLarge }
    private var portrait: Bool {
        if #available(iOS 27.0, *) { return family == .systemExtraLargePortrait }
        return false
    }
    private var expandedHeader: Bool {
        portrait && entry.library.values.reduce(0) { $0 + min($1.count, family.pageSize) } <= 5
    }

    private var theme: XenonTheme { entry.theme }
    private var dark: Bool { scheme == .dark }
    private var ink: Color { mode == .fullColor ? theme.ink : .primary }
    private var accent: Color { mode == .fullColor ? theme.tint : .primary }

    var body: some View {
        Group {
            if compact {
                VStack(spacing: 6) {
                    wordmark
                    Spacer(minLength: 0)
                    HStack(spacing: 7) { shortcuts }
                    HStack(spacing: 6) {
                        ForEach(BrowserEntry.Collection.allCases, id: \.self) { section in
                            shortcut(section.library, title: section.title, symbol: section.symbol)
                        }
                    }
                }
            } else if wide {
                HStack(spacing: 28) {
                    VStack(spacing: 16) {
                        brand
                        HStack(spacing: 14) { shortcuts }
                    }.frame(width: 175)
                    dashboard
                }
            } else if family.showsAllCollections {
                dashboard
            } else {
                HStack(spacing: 18) {
                    VStack(spacing: 8) {
                        brand
                        HStack(spacing: 8) { shortcuts }
                    }
                    .frame(width: 86)
                    VStack(alignment: .leading, spacing: 0) {
                        navigation
                        pages(entry.collection)
                    }
                }
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(ink)
        .containerBackground(for: .widget) {
            ZStack {
                theme.canvas
                GeometryReader { bounds in
                    let diameter = wide ? bounds.size.height * 1.45 : expandedHeader ? 380 : min(bounds.size.height, 165) * 1.45
                    ZStack {
                        RadialGradient(colors: [theme.primary.opacity(dark ? 0.7 : 0.4),
                                                theme.secondary.opacity(dark ? 0.5 : 0.2), .clear],
                                       center: .center, startRadius: 0, endRadius: diameter * 0.52)
                        Image("Field").renderingMode(.template).resizable()
                            .foregroundStyle(dark ? theme.tint : theme.secondary).opacity(dark ? 0.5 : 0.35)
                    }
                    // Accent headings lie over the glow when every list shows. A dark one stays faint enough to read them.
                    .opacity(dark && family.showsAllCollections && !wide ? 0.4 : 1)
                    .frame(width: diameter, height: diameter)
                    .mask(RadialGradient(colors: [.black, .black, .clear], center: .center,
                                         startRadius: 0, endRadius: diameter * 0.50))
                    .position(glowCenter(in: bounds.size))
                }
            }
        }
    }

    private func glowCenter(in size: CGSize) -> CGPoint {
        if compact { return CGPoint(x: size.width / 2 - 35, y: 30) }
        if wide { return CGPoint(x: 105, y: size.height * 0.39) }
        if expandedHeader { return CGPoint(x: size.width / 2, y: 76) }
        if family.showsAllCollections { return CGPoint(x: 32, y: 30) }
        return CGPoint(x: 58, y: size.height * 0.34)
    }

    /// The theme's own X, drawn no larger than it is shown: WidgetKit refuses a large image and then blanks every widget.
    @ViewBuilder private func mark(_ side: CGFloat) -> some View {
        let format = UIGraphicsImageRendererFormat()
        let _ = format.scale = scale
        if let art = UIImage(named: theme.collection.markAsset, in: .xenon,
                             compatibleWith: UITraitCollection(userInterfaceStyle: dark ? .dark : .light)) {
            let bounds = CGRect(x: 0, y: 0, width: side, height: side)
            theme.mark(Image(uiImage: UIGraphicsImageRenderer(bounds: bounds, format: format).image { _ in art.draw(in: bounds) }))
                .frame(width: side, height: side)
        }
    }

    private var wordmark: some View {
        HStack(spacing: 5) {
            mark(24).frame(width: 33, height: 33)
            Text("Xenon").font(.system(size: 19, weight: .bold, design: .rounded))
        }.accessibilityElement(children: .combine)
    }

    private var dashboard: some View {
        VStack(alignment: .leading, spacing: portrait ? 12 : 6) {
            if expandedHeader {
                VStack(spacing: 10) {
                    brand
                    HStack(spacing: 12) { shortcuts }
                }.frame(maxWidth: .infinity)
            } else if !wide {
                HStack(spacing: 8) {
                    wordmark
                    Spacer()
                    shortcuts
                }
            }
            ForEach(BrowserEntry.Collection.allCases, id: \.self) { section in
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 4) {
                        Link(destination: BrowserEntry.link(section.library)) {
                            Label(section.title, systemImage: section.symbol)
                                .font(.system(size: portrait || wide ? 17 : 15, weight: .bold, design: .rounded))
                                .foregroundStyle(accent)
                        }
                        Spacer(minLength: 0)
                        next(section)
                    }
                    .frame(height: 26)
                    pages(section)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .overlay(alignment: .bottom) {
                    if section != .reading { ink.opacity(0.15).frame(height: 1) }
                }
            }
        }
    }

    private var brand: some View {
        Link(destination: BrowserEntry.link(entry.collection.library)) {
            VStack(spacing: 0) {
                mark(wide ? 96 : expandedHeader ? 72 : 46)
                    .frame(width: wide ? 146 : expandedHeader ? 105 : 67, height: wide ? 132 : expandedHeader ? 100 : 64)
                Text("Xenon").font(.system(size: wide ? 28 : 18, weight: .bold, design: .rounded)).tracking(0.4)
            }
        }
        .accessibilityLabel("Open Xenon " + entry.collection.title)
    }

    @ViewBuilder private var shortcuts: some View {
        shortcut("search", title: "Search in Xenon", symbol: "magnifyingglass")
        shortcut("private", title: "New Private Tab", symbol: "hand.raised")
    }

    private func pages(_ section: BrowserEntry.Collection) -> some View {
        let shown = entry.pages(section, family: family)
        return VStack(alignment: .leading, spacing: 0) {
            if !family.showsAllCollections { Spacer(minLength: 1) }
            if shown.isEmpty {
                Link(destination: BrowserEntry.link(section.library)) {
                    Text(entry.unavailable ? "Library unavailable" : section == .reading ? "No saved articles" : "No " + section.title.lowercased() + " yet")
                        .font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                ForEach(shown) { page in
                    if page.id != shown.first?.id {
                        ink.opacity(0.12).frame(height: 1)
                    }
                    HStack(spacing: 3) {
                        Link(destination: BrowserEntry.link("\(section.rawValue)/\(page.id)")) {
                            HStack(spacing: 3) {
                                Text(page.title)
                                    .font(.system(size: shown.count == 1 && !family.showsAllCollections ? 17 : 15,
                                                  weight: .semibold, design: .rounded))
                                    .lineLimit(shown.count == 1 ? 2 : 1)
                                    .multilineTextAlignment(.leading)
                                    .minimumScaleFactor(0.85)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .privacySensitive()
                                if page.read == nil {
                                    Image(systemName: "arrow.up.right").font(.caption.bold()).foregroundStyle(.secondary)
                                }
                            }.frame(minHeight: family == .systemLarge || wide ? 24 : 34)
                        }
                        if let read = page.read {
                            Button(intent: LibraryIntent(.reading, offset: entry.offset(section), family: family, marking: page)) {
                                Image(systemName: read ? "checkmark.circle.fill" : "circle")
                                    .font(.title3).foregroundStyle(accent).frame(width: 30, height: family == .systemLarge || wide ? 24 : 34)
                            }
                            .accessibilityLabel(read ? "Mark unread" : "Mark read")
                        }
                    }
                }
            }
            Spacer(minLength: 1)
        }
    }

    private var navigation: some View {
        HStack(spacing: 0) {
            ForEach(BrowserEntry.Collection.allCases, id: \.self) { section in
                let selected = section == entry.collection
                Button(intent: LibraryIntent(section, offset: 0, family: family)) {
                    HStack(spacing: 4) {
                        Image(systemName: section.symbol)
                        if selected {
                            Text(section.title).font(.caption.bold()).lineLimit(1).minimumScaleFactor(0.8)
                        }
                    }
                    .foregroundStyle(!selected ? ink.opacity(0.62) : mode == .fullColor ? theme.paper : ink)
                    .frame(minWidth: 28, minHeight: 31)
                    .padding(.horizontal, selected ? 7 : 0)
                    .background(selected ? accent.opacity(mode == .fullColor ? 1 : 0.22) : .clear, in: Capsule())
                }
                .accessibilityLabel(section.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
            Spacer(minLength: 0)
            next(entry.collection)
        }.font(.system(size: 13, weight: .semibold))
    }

    @ViewBuilder private func next(_ section: BrowserEntry.Collection) -> some View {
        let count = entry.library[section.rawValue]?.count ?? 0
        if count > family.pageSize {
            let next = entry.offset(section) + family.pageSize
            Button(intent: LibraryIntent(section, offset: next < count ? next : 0, family: family)) {
                Image(systemName: "chevron.right").font(.caption.bold()).frame(width: 29, height: 29)
            }.accessibilityLabel("Next " + section.title)
        }
    }

    private func shortcut(_ path: String, title: String, symbol: String) -> some View {
        Link(destination: BrowserEntry.link(path)) {
            Image(systemName: symbol)
                .font(.system(size: wide ? 20 : compact ? 17 : 15, weight: .semibold))
                .frame(maxWidth: compact ? .infinity : nil)
                .frame(width: compact ? nil : wide ? 50 : 35, height: compact ? 38 : wide ? 50 : 35)
                .background(ink.opacity(0.11), in: Capsule())
                .overlay(Capsule().stroke(ink.opacity(0.13), lineWidth: 0.7))
        }.accessibilityLabel(title)
    }
}
