extension SettingsPage {
    static let browsing = Group(title: "Browsing", entries: [
        Entry(.search, "Search & Address Bar", "magnifyingglass", controls: [
            (Control.searchSuggestions, []),
            (Control.pastSearches, ["address"]),
            (Control.openTabs, ["address"]),
            (Control.fillInAddresses, ["autocomplete"]),
            (Control.showBangButton, ["bang", "exclamation mark"]),
            (Control.showStartPageWhenTapped, []),
            (Control.addressSignIn, ["credentials", "password", "user name", "HTTP authentication"]),
            (Control.standardKeyboard, [])
        ]),
        Entry(.searchEngine, Control.searchEngine, "magnifyingglass", parent: .search,
              aliases: SearchEngine.builtIn.map(\.displayName) + ["custom", "add", "edit", "provider"]),
        Entry(.bangs, Control.bangs, "exclamationmark.circle", parent: .search,
              aliases: ["search shortcuts", "custom", "favorite", "add", "edit", "remove", "restore"]),
        Entry(.tabs, "Tabs", "square.on.square", controls: [
            (Control.showTabsOpens, ["toolbar"]),
            (Control.tabLayout, ["stack", "tiles", "overview"]),
            (Control.tabPreviews, ["features"])
        ]),
        Entry(.tabGroups, "Tab Groups", "square.on.square", parent: .tabs, aliases: ["rename", "reorder"]),
        Entry(.startPage, "Start Page", "house", controls: [
            ("Start Page", ["sections", "favorites", "recently closed"]),
            (Control.background, ["wallpaper"]),
            (Control.artwork, ["glow"]),
            (Control.smallHeader, ["compact"]),
            (Control.openStartPageAfter, ["features", "return"]),
            (Control.resetStartPage, [])
        ]),
        Entry(.websiteSettings, "Website Defaults", "globe", aliases: ["website settings"], controls: [
            (Control.darkPages, []),
            (Control.pageZoom, ["zoom", "text size"]),
            (Control.desktopWhenWide, ["request desktop website", "mobile", "unfolded", "computer"]),
            (Control.scrollBounce, []),
            (Control.linkPreviews, ["features"])
        ]),
        Entry(.savedWebsites, Control.websites, "globe", parent: .websiteSettings, aliases: ["site", "overrides", "exceptions", "add website", "edit website"]),
        Entry(.openLinks, "Open Links in Apps", "arrow.up.forward.app", controls: [
            ("Open Links in Apps", ["app links", "site links", "pages opening apps", "other links", "saved sites", "URL schemes"]),
            (Control.yourApps, ["available apps"]),
            (Control.resetLinks, [])
        ]),
        Entry(.reading, "Reading & Translation", "text.book.closed", controls: [
            (Control.readerAppearance, ["font", "installed fonts", "text size", "paper", "sepia", "typeface"]),
            (Control.translatePagesInto, ["features", "language"]),
            (Control.listenVoices, ["features", "speech", "reader", "premium", "enhanced", "download", "siri"]),
            (Control.readingVoice, ["features"]),
            (Control.previewVoice, [])
        ]),
        Entry(.defaultBrowser, "Default Browser", "globe", aliases: ["default apps"]),
    ])
}
