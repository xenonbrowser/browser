import SwiftUI
import XenonCore

struct ThemeSettings: View {
    @Environment(BrowserStore.self) private var browser
    @AppStorage(XenonTheme.Collection.holidaysKey) private var automaticHolidays = true
    @AppStorage(XenonTheme.Collection.christmasKey) private var christmas = true
    @AppStorage(Snowfall.Amount.key) private var snowfall = Snowfall.Amount.medium
    @Environment(\.christmasWeek) private var christmasWeek
    @Environment(\.regularCollection) private var regular
    @Binding var selection: XenonTheme.Collection?
    var matching: XenonTheme?
    var privateBrowsing = false
    var pickingForProfile = false
    @Environment(\.browserTheme) private var theme
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.supportStore) private var store

    // Holiday and private settings write through to the current window.
    // A profile draft must only change its own regular theme selection.
    private var showsBrowserOptions: Bool { matching == nil && !pickingForProfile }

    private var selected: XenonTheme.Collection? {
        if privateBrowsing, let selection, !store.offers(selection) { return nil }
        return selection?.available(in: store)
    }

    var body: some View {
        if privateBrowsing, let matching {
            let palette = store.privatePalette(matching: matching.collection, selection: selection)
            gallery(palette)
                .settingsPage(SettingsPage.Control.privateTheme)
                .browserPalette(palette)
        } else {
            gallery(theme)
        }
    }

    private func holidayOptions(_ palette: XenonTheme) -> some View {
        VStack(spacing: 10) {
            Toggle(SettingsPage.Control.automaticHolidayThemes, isOn: $automaticHolidays)
                .frame(minHeight: 44)
            Divider()
            Toggle(isOn: $christmas) {
                HStack {
                    XenonTheme.christmas.swatch
                    VStack(alignment: .leading) {
                        Text(SettingsPage.Control.christmas)
                        Text("December 19–25").font(.subheadline).foregroundStyle(.secondary)
                    }
                }
            }
            .frame(minHeight: 44)
            .accessibilityIdentifier(SettingsPage.Control.christmas)
            .disabled(!automaticHolidays)
            Divider()
            SettingsLink(id: SettingsPage.Control.snowfall) {
                SnowSettings()
            } label: {
                HStack {
                    XenonTheme.glyph("snowflake", color: palette.primary, styled: true)
                    Text(SettingsPage.Control.snowfall)
                    Spacer(minLength: 4)
                    Text(snowfall.rawValue).foregroundStyle(.secondary)
                    DisclosureChevron()
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier(SettingsPage.Control.snowfall)
            .accessibilityValue(snowfall.rawValue)
        }
        .padding(12)
        .xenonPanel(radius: 17)
    }

    private func gallery(_ palette: XenonTheme) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if showsBrowserOptions {
                    if christmasWeek { holidayOptions(palette) }
                    PrivateThemeLink(showsChevron: true)
                        .buttonStyle(.plain)
                        .padding(12)
                        .xenonPanel(radius: 17)
                }
                if let matching {
                    Button {
                        choose(nil)
                    } label: {
                        HStack {
                            matching.swatch
                            Text(privateBrowsing ? "Match Browser Theme" : "Match Theme")
                            Spacer()
                            if selected == nil { Image(systemName: "checkmark").foregroundStyle(.tint) }
                        }
                        .padding(12)
                        .xenonPanel(radius: 17)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected == nil ? .isSelected : [])
                }
                if showsBrowserOptions, regular == .christmas {
                    Text("Usual Theme").font(.headline).accessibilityAddTraits(.isHeader)
                }
                choices(tips: false)
                Text("One-Time Tip").font(.headline).accessibilityAddTraits(.isHeader)
                choices(tips: true)
            }
            .padding(16)
        }
        .task { await store.loadTipIcons() }
    }

    private func choose(_ item: XenonTheme.Collection?) {
        let previous = selection
        selection = item
        if previous != item || showsBrowserOptions { browser.haptics.play(.tap) }
    }

    private func choices(tips: Bool) -> some View {
        let available = store.availableThemes
        let items = XenonTheme.Collection.permanent.filter {
            store.shows($0.requirement) && ($0.requirement == .qualifyingTip) == tips
        }
        let columns = [GridItem(.adaptive(minimum: textSize.isAccessibilitySize ? 270 : 144), spacing: 12)]
        return LazyVGrid(columns: columns, spacing: 12) {
            ForEach(items, id: \.self) { item in
                let locked = !available.contains(item)
                let tier = store.tipIcon(for: item)?.minimumTipTier
                AppearanceChoice(title: item.rawValue, selected: selected == item,
                                 locked: locked, tipTier: tier, choose: {
                    guard store.offers(item), !privateBrowsing || store.active else { return }
                    choose(item)
                }) {
                    (privateBrowsing ? item.privateVariant : item.palette).preview(markSize: 48).frame(height: 91)
                }
            }
        }
    }
}

private struct SnowSettings: View {
    @AppStorage(Snowfall.Amount.key) private var snowfall = Snowfall.Amount.medium
    @AppStorage(Snowfall.Amount.settlesKey) private var settles = true
    @AppStorage(Snowfall.Amount.movementKey) private var movement = true
    @AppStorage(SleighRide.key) private var sleigh = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Form {
            Section(SettingsPage.Control.snowfall) {
                Picker(SettingsPage.Control.snowfall, selection: $snowfall) {
                    ForEach(Snowfall.Amount.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            Section {
                Toggle("Let Snow Settle", isOn: $settles)
                Toggle("Move Snow with Device", isOn: $movement)
            } footer: {
                if reduceMotion {
                    Text("Reduce Motion keeps the scene still.")
                }
            }
            .disabled(snowfall == .off)
            Section {
                Toggle("Occasional Sleigh Rides", isOn: $sleigh)
            }
        }
        .settingsPage(SettingsPage.Control.snowfall)
    }
}
