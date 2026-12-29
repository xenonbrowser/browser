extension SettingsPage {
    static var profilesData: Group {
        var entries = [
        Entry(.profiles, "Profiles", "person.2", controls: [
            ("Profiles", ["account", "switch", "add profile"]),
            (Control.profileIcon, []),
            (Control.lockProfile, ["edit profile"])
        ]),
        ]
        #if XENON_FEATURE_SYNC
        entries.append(Entry(.sync, "Xenon Sync", "arrow.triangle.2.circlepath", controls: [
            (Control.setUpSync, ["create account", "sign up", "bookmarks", "encryption"]),
            (Control.haveAccount, ["log in", "sign in", "passkey", "apple", "google", "github", "email"]),
            (Control.useYourOwnServer, ["self-hosted"]),
            (Control.devices, ["account", "approve", "pair", "qr code"]),
            (Control.recoveryKit, ["account", "backup"]),
            (Control.signInAndData, ["account", "passkey", "email", "sign-in methods"]),
            (Control.exportAccountData, ["download"]),
            (Control.eraseAccountData, ["reset"]),
            (Control.deleteAccount, ["close"]),
            (Control.disconnect, ["account", "sign out"])
        ]))
        #endif
        entries += [
        Entry(.library, "Library", "books.vertical"),
        Entry(.bookmarks, "Bookmarks", "book", parent: .library, aliases: ["folders"]),
        Entry(.readingList, "Reading List", "eyeglasses", parent: .library, aliases: ["offline", "read later"]),
        Entry(.history, "History", "clock", parent: .library, aliases: ["clear"]),
        Entry(.downloads, "Downloads", "arrow.down.circle", parent: .library, aliases: ["files"]),
        Entry(.importExport, "Import & Export Bookmarks", "arrow.up.arrow.down", controls: [
            (Control.importBookmarks, []),
            (Control.exportBookmarks, [])
        ]),
        ]
        return Group(title: "Profiles & Data", entries: entries)
    }
}
