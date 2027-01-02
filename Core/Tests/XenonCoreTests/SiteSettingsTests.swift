import Testing
@testable import XenonCore

@Suite("Site settings")
struct SiteSettingsTests {
    @Test(arguments: [
        (SiteSettings(zoom: 1.25), "125%", "Zoom=125%"),
        (SiteSettings(darkPage: true), "Dark", "Dark Page=on"),
        (SiteSettings(darkPage: false), "Not dark", "Dark Page=off"),
        (SiteSettings(popUpBanners: true), "Pop-up banner on", "PopUpBanners=on"),
        (SiteSettings(popUpBanners: false), "Pop-up banner off", "PopUpBanners=off"),
        (SiteSettings(location: true), "Location allowed", "Location=allow"),
        (SiteSettings(location: false), "Location not allowed", "Location=deny"),
        (SiteSettings(clearCamera: true), "Buttons clear of camera", "ClearCamera=on"),
        (SiteSettings(clearCamera: false), "Buttons not clear of camera", "ClearCamera=off"),
        (SiteSettings(reader: true), "Automatic Reader", "Reader=on"),
        (SiteSettings(desktop: true), "Desktop", "Desktop=on"),
        (SiteSettings(desktop: false), "Mobile", "Desktop=off"),
        (SiteSettings(desktopUnfolded: true), "Desktop when unfolded", "DesktopWide=on"),
        (SiteSettings(desktopUnfolded: false), "Mobile when unfolded", "DesktopWide=off"),
        (SiteSettings(), "", nil),
    ])
    func settingsAndReportsNameTheSameChoice(_ site: SiteSettings, shown: String, reported: String?) {
        #expect(site.userSummary(folds: true) == shown)
        #expect(site.diagnosticSummary == reported)
    }

    @Test func anEditReplaysOnlyTheChoicesItChanged() {
        let none = SiteSettings()
        let all = SiteSettings(zoom: 1.5, darkPage: true, desktop: false, reader: true, popUpBanners: true,
                               location: false, clearCamera: true, desktopUnfolded: true)
        var site = none
        site.applyEdit(from: none, to: all)
        #expect(site == all)
        // The screen showed only two of the site's choices. One was changed and one cleared.
        site.applyEdit(from: SiteSettings(zoom: 1.25, reader: true), to: SiteSettings(zoom: 2))
        #expect(site == SiteSettings(zoom: 2, darkPage: true, desktop: false, popUpBanners: true, location: false, clearCamera: true,
                                     desktopUnfolded: true))
        site.applyEdit(from: all, to: none)
        #expect(site == none)
    }

    @Test func everyStoredChoiceHasAPlaceInBothSummaries() {
        let site = SiteSettings(zoom: 1.25, darkPage: true, desktop: true, reader: true, popUpBanners: true,
                                location: true, clearCamera: true, desktopUnfolded: true)
        // A property added without an entry makes the stored count higher.
        let stored = Mirror(reflecting: site).children.count
        #expect(site.userSummary(folds: false).split(separator: ", ").count == stored)
        #expect(site.diagnosticSummary?.split(separator: ", ").count == stored)
    }
}
