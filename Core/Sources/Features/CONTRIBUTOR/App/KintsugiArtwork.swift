import SwiftUI
import XenonCore

extension View {
    /// The sky scrolls with the mark. Its last seam ends before the first row.
    @ViewBuilder func kintsugiSky(_ theme: XenonTheme, center: CGFloat, size: CGFloat, height: CGFloat) -> some View {
        if theme.collection == .kintsugi {
            mask(alignment: .top) {
                LinearGradient(colors: [.black, .clear],
                               startPoint: UnitPoint(x: 0.5, y: (center + size / 4) / height),
                               endPoint: .bottom)
                    .frame(height: height)
            }
        } else {
            self
        }
    }
}

extension XenonTheme {
    func statusBarGlaze(inset: CGFloat) -> some View {
        LinearGradient(stops: [
            .init(color: paper.opacity(0.90), location: 0),
            .init(color: paper.opacity(0.79), location: 0.46),
            .init(color: paper.opacity(0.26), location: 0.78),
            .init(color: .clear, location: 1)
        ], startPoint: .top, endPoint: .bottom)
        .frame(height: inset + 28)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// A personal thank-you, never a page in the public What’s New catalog.
struct ContributorUnlock: View {
    @Environment(BrowserStore.self) private var browser
    @Environment(\.supportStore) private var store
    @Environment(\.regularCollection) private var collection
    @Environment(\.browserTheme) private var theme
    @Environment(\.browserAnimation) private var motion
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.dismiss) private var dismiss
    @State private var appeared = false
    @State private var previousTheme: (theme: ThemeCollection, background: String?, christmas: Bool?)?
    @State private var catalog = AppIconCatalog(categories: [])
    @State private var previousIcon: AppIconEntry?
    @State private var installedIcon: AppIconEntry?
    @State private var changingIcon = false
    @State private var iconError: String?
    let fix: (() -> Void)?

    private var rewardIcon: AppIconEntry? {
        catalog.categories.first { $0.requirement == .contributor }?.icons.first
    }

    private var usesIcon: Bool { installedIcon != nil && installedIcon == rewardIcon }

    var body: some View {
        WalkthroughSurface { room in
            WalkthroughPage(size: room.size, room: room, artHeight: min(280, room.size.height * 0.46)) { art in
                let side = min(154, art.width * 0.52, art.height * 0.7)
                Image(decorative: "KintsugiIconPreview")
                    .resizable().scaledToFit()
                    .frame(width: side, height: side)
                    .shadow(color: theme.primary.opacity(0.22), radius: 18, y: 8)
                    .scaleEffect(appeared || motion == nil ? 1 : 0.82)
                    .onAppear { withAnimation(motion) { appeared = true } }
            } lesson: {
                VStack(spacing: 14) {
                    WalkthroughHeading(title: "Kintsugi is yours",
                                       detail: "Your feedback helped us fix a bug. This theme and matching app icon are our way of saying thanks.")
                    let actions = textSize.isAccessibilitySize
                        ? AnyLayout(VStackLayout(spacing: 12))
                        : AnyLayout(HStackLayout(alignment: .top, spacing: 12))
                    actions {
                        action("Use Theme", symbol: SettingsPage.browserTheme.symbol,
                               undo: collection == .kintsugi ? "Undo Theme" : nil, perform: toggleTheme)
                            .accessibilityIdentifier("Choose Kintsugi")
                        action("Use Icon", symbol: SettingsPage.appIcon.symbol,
                               undo: usesIcon ? "Undo Icon" : nil, perform: toggleIcon)
                            .disabled(changingIcon || rewardIcon == nil || !UIApplication.shared.supportsAlternateIcons)
                        if let fix { action("View fix", symbol: "doc.text.magnifyingglass", feedback: .automatic, perform: fix) }
                    }
                    .padding(.top, 6)
                    if let iconError { Text(iconError).font(.footnote) }
                }
                .multilineTextAlignment(.center)
            }
        }
        .overlay(alignment: .topTrailing) {
            BrowserControl(dismissing: "Close Kintsugi") { dismiss() }
                .floatingBrowserControl(in: Circle())
                .padding(12)
        }
        .foregroundStyle(theme.ink)
        .presentationBackground {
            theme.startCanvas().overlay { theme.paper.opacity(0.52) }
        }
        .task {
            catalog = await AppIconCatalog.loadBundled()
            installedIcon = catalog.selectedIcon(for: store.installedIconName)
        }
        .onChange(of: store.iconName) {
            installedIcon = catalog.selectedIcon(for: store.installedIconName)
        }
        .statusClusterInCorner()
    }

    private func toggleTheme() {
        let defaults = browser.profile.defaults
        if collection == .kintsugi {
            let prior = previousTheme?.theme ?? .standard
            prior.apply(in: defaults)
            if let previousTheme {
                defaults.set(previousTheme.background, forKey: ThemeCollection.groundKey)
                defaults.set(previousTheme.christmas, forKey: ThemeCollection.christmasKey)
            }
        } else {
            guard store.offers(.kintsugi) else { return }
            // The picker also clears a custom background and can turn off holiday artwork.
            previousTheme = (.saved(in: defaults), defaults.string(forKey: ThemeCollection.groundKey),
                             defaults.object(forKey: ThemeCollection.christmasKey) as? Bool)
            ThemeCollection.kintsugi.apply(in: defaults)
        }
        browser.haptics.play(.tap)
    }

    private func toggleIcon() {
        guard !changingIcon, let target = usesIcon ? previousIcon ?? catalog.primaryIcon : rewardIcon else { return }
        if !usesIcon { previousIcon = installedIcon }
        changingIcon = true
        iconError = nil
        Task {
            defer { changingIcon = false }
            do {
                try await store.choose(target, from: catalog)
                installedIcon = catalog.selectedIcon(for: store.installedIconName)
                if installedIcon == target { browser.haptics.play(.tap) }
            } catch {
                iconError = error.localizedDescription
            }
        }
    }

    private func action(_ title: String, symbol: String, undo: String? = nil,
                        feedback: BrowserHaptics.Feedback = .actionOwned, perform: @escaping () -> Void) -> some View {
        Button(action: browser.haptics.action(feedback, perform: perform)) {
            VStack(spacing: 8) {
                BrowserControl.glyph(undo == nil ? symbol : "arrow.uturn.backward", size: 18)
                    .contentTransition(motion == nil ? .identity : .symbolEffect(.replace))
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(undo == nil ? theme.tint : theme.paper)
                    .frame(width: 48, height: 48)
                    .background(undo == nil ? Color.clear : theme.tint, in: Circle())
                    .floatingBrowserControl(in: Circle())
                    .accessibilityHidden(true)
                Text(undo ?? title).font(.subheadline.weight(.medium))
            }
            .animation(motion, value: undo)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(undo ?? title)
    }
}
