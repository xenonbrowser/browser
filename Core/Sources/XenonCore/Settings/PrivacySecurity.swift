extension SettingsPage {
    private static var statsControls: [Item] {
        var items: [Item] = [(Control.browsingTotals, ["statistics", "usage", "totals", "local browsing stats"])]
        #if XENON_FEATURE_REPORT_SYNC
        items.append((Control.syncStats, ["combine", "devices", "browsing totals"]))
        items.append((Control.linkThisProfile, [Control.profileLinkCode, "create link code"]))
        items.append((Control.profileLinkCode, []))
        #endif
        return items
    }

    static let privacySecurity = Group(title: "Privacy & Security", entries: [
        Entry(.privacy, "Site Protections", "hand.raised", controls: [
            (Control.blockAdsAndTrackers, ["content blockers", "shields"]),
            (Control.level, ["aggressive"]),
            (Control.ads, []),
            (Control.trackers, []),
            (Control.cleanTrackingLinks, ["utm", "tracking parameters"]),
            (Control.thirdParty, []),
            (Control.fingerprint, []),
            (Control.https, []),
            (Control.scripts, ["javascript"]),
            (Control.globalPrivacyControl, []),
            (Control.doNotTrack, []),
            (Control.answerCookiePopups, ["cookies"])
        ]),
        Entry(.filterLists, Control.filterLists, "line.3.horizontal.decrease.circle", parent: .privacy, aliases: ["ad blocker"]),
        Entry(.historyData, "History & Website Data", "clock.arrow.circlepath", aliases: ["privacy"], controls: [
            (Control.lockHistory, ["face id", "touch id", "passcode"]),
        ] + statsControls + [
            (Control.clearHistoryAndWebsiteData, [])
        ]),
        Entry(.unrecordedSites, Control.unrecordedSites, "eye.slash", parent: .historyData, controls: [
            (Control.unrecordedSites, ["don’t record", "recently closed"]),
            (Control.excludeAdultSites, ["nsfw"])
        ]),
        Entry(.websiteData, Control.websiteData, "externaldrive.fill", parent: .historyData, aliases: ["storage", "cookies", "cache", "site data"]),
        Entry(.privateBrowsing, "Private Browsing", "hand.raised.fill", controls: [
            (Control.privateTheme, ["appearance", "private colors"]),
            (Control.alwaysOpenPrivateTabs, ["private", "links", "widgets", "bookmarks"]),
            (Control.showFavoritesInPrivateSearch, ["private", "favorites", "start page", "search"]),
            (Control.blockAdsAndTrackers, ["private"]),
            (Control.privateDarkPages, ["dark pages in private tabs", "use website defaults"]),
            (Control.lockPrivateTabs, ["private", "face id", "touch id", "passcode"])
        ]),
    ])
}
