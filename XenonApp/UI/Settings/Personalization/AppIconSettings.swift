import SwiftUI
import XenonCore

extension AppIconCatalog {
    /// The app icon catalog bundled from `XenonApp/Resources/AppIcons.json`.
    static let bundled: Self = {
        var catalog = Bundle.main.decodeJSON(Self.self, resource: "AppIcons", fallback: Self(categories: [
            AppIconCategory(id: "default", title: "Default", icons: [
                AppIconEntry(id: "AppIcon", title: "Xenon", primary: true),
            ]),
        ]))
        #if XENON_FEATURE_CONTRIBUTOR
        let extra = Bundle.main.decodeJSON(Self.self, resource: "ContributorAppIcons", fallback: Self(categories: []))
        catalog.categories += extra.categories
        #endif
        return catalog
    }()

    private static let resource = AsyncResource<Self>()
    private static let loading = resource.loadDetached { bundled }

    /// The bundled catalog, read once off the main actor and shared by every caller.
    static func loadBundled() async -> Self {
        await loading.value
        return resource.current ?? bundled
    }
}

struct AppIconSettings: View {
    @Environment(BrowserStore.self) private var browser
    @Environment(\.supportStore) private var store
    @State private var catalog = AppIconCatalog(categories: [])
    @State private var selectedID: String?
    @State private var errorMessage: String?

    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        let available = Set(store.availableIcons(in: catalog).icons.map(\.id))
        let free = AppIconCategory(id: "included", title: "Included", icons: catalog.available().icons)
        let sections = [free] + catalog.nonEmptyCategories.filter {
            $0.requirement != nil && store.shows($0.requirement)
        }
        let columns = [GridItem(.adaptive(minimum: textSize.isAccessibilitySize ? 230 : 105), spacing: 10)]
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                ForEach(sections) { category in
                    Text(category.title).font(.headline).accessibilityAddTraits(.isHeader)
                    LazyVGrid(columns: columns, spacing: 10) {
                        ForEach(category.icons) { icon in
                            AppearanceChoice(title: icon.title, selected: selectedID == icon.id,
                                             locked: !available.contains(icon.id), tipTier: icon.minimumTipTier,
                                             canApply: UIApplication.shared.supportsAlternateIcons,
                                             choose: { choose(icon) }) {
                                Image(icon.previewAsset)
                                    .resizable().scaledToFit().frame(width: 64, height: 64)
                                    .padding(.top, 13)
                                    .accessibilityHidden(true)
                            }
                        }
                    }
                }
                if let errorMessage { Text(errorMessage).foregroundStyle(.red) }
            }
            .padding(16)
        }
        .task {
            catalog = await AppIconCatalog.loadBundled()
            syncSelection()
        }
        .onChange(of: store.iconName) { syncSelection() }
    }

    private func syncSelection() {
        selectedID = catalog.selectedIcon(for: store.installedIconName)?.id
    }

    private func choose(_ icon: AppIconEntry) {
        guard selectedID != icon.id else { return }
        errorMessage = nil
        Task {
            do {
                try await store.choose(icon, from: catalog)
                syncSelection()
                if selectedID == icon.id { browser.haptics.play(.tap) }
            } catch {
                errorMessage = error.localizedDescription
                syncSelection()
            }
        }
    }
}
