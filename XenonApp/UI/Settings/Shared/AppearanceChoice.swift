import SwiftUI
import XenonCore

extension XenonTheme {
    func preview(markSize: CGFloat) -> some View {
        horizon(markSize: markSize)
            .background(paper)
            .overlay { headerMark(size: markSize) }
            .accessibilityHidden(true)
    }

    var swatch: some View {
        preview(markSize: 17)
            .frame(width: 31, height: 31)
            .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

/// The same lock, selection indicator and Support destination for icons, themes and backgrounds.
struct AppearanceChoice<Preview: View>: View {
    @Environment(\.browserAnimation) private var motion
    @Environment(\.browserTheme) private var theme
    let title: String
    let selected: Bool
    let locked: Bool
    let tipTier: Int?
    var canApply = true
    var compact = false
    let choose: () -> Void
    @ViewBuilder let preview: () -> Preview

    var body: some View {
        Group {
            if locked {
                SettingsLink(id: "Support \(tipTier ?? 0)") {
                    SupportSettings(tipTier: tipTier).settingsPage(SettingsPage.support.title)
                } label: { tile }
            } else {
                Button(action: choose) {
                    if compact {
                        preview()
                            .frame(width: 44, height: 44)
                            .overlay { if selected { Image(systemName: "checkmark").fontWeight(.bold) } }
                    } else { tile }
                }.disabled(!canApply)
            }
        }
        .buttonStyle(.plain)
        .animation(motion, value: selected)
        .accessibilityLabel(title)
        .accessibilityValue(locked ? "Locked" : "")
        .accessibilityHint(locked ? "Opens Support Xenon" : "")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var tile: some View {
        VStack(spacing: 0) {
            preview()
            HStack(spacing: 6) {
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(theme.ink)
                Spacer(minLength: 0)
                if locked {
                    Image(systemName: "lock.fill").font(.caption).foregroundStyle(.secondary)
                } else if selected {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.tint)
                }
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 41)
            .padding(.vertical, 2)
        }
        .background(theme.panel)
        .clipShape(RoundedRectangle(cornerRadius: 17))
        .overlay {
            RoundedRectangle(cornerRadius: 17)
                .strokeBorder(selected ? theme.tint : theme.border(0.09), lineWidth: selected ? 2 : 0.6)
        }
        .contentShape(Rectangle())
    }
}

/// Reach the same private override from Browser Theme and Private Browsing.
struct PrivateThemeLink: View {
    var showsChevron = false
    @Environment(\.regularCollection) private var regular
    @AppStorage(XenonTheme.Collection.privateKey) private var selection: XenonTheme.Collection?
    @Environment(\.privateBrowserTheme) private var palette
    @Environment(\.supportStore) private var store

    var body: some View {
        SettingsLink(id: SettingsPage.Control.privateTheme) {
            PrivateThemeSettings()
        } label: {
            HStack {
                palette.swatch
                Text(SettingsPage.Control.privateTheme).foregroundStyle(.primary)
                Spacer(minLength: 6)
                if store.active {
                    Text(selection.flatMap { store.offers($0) ? $0.rawValue : nil } ?? "Match Browser")
                        .foregroundStyle(.secondary)
                    if showsChevron {
                        DisclosureChevron()
                    }
                } else {
                    Image(systemName: "lock.fill").foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier(SettingsPage.Control.privateTheme)
        .accessibilityValue(store.active ? palette.collection.rawValue : "Locked")
        .accessibilityHint(store.active ? "Choose a theme for private tabs" : "Opens Support Xenon")
    }
}

private struct PrivateThemeSettings: View {
    @Environment(\.regularCollection) private var regular
    @AppStorage(XenonTheme.Collection.privateKey) private var selection: XenonTheme.Collection?
    @Environment(\.supportStore) private var store

    var body: some View {
        if store.active {
            ThemeSettings(selection: $selection, matching: regular.privateVariant, privateBrowsing: true)
        } else {
            SupportSettings().settingsPage(SettingsPage.support.title)
        }
    }
}
