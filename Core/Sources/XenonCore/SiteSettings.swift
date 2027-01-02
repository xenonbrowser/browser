import Foundation

/// What a site is shown with, where it differs from the Website Settings defaults.
public struct SiteSettings: Codable, Equatable, Sendable {
    public var zoom: Double?
    public var darkPage: Bool?
    public var desktop: Bool?
    /// The layout asked for while the window is wide, over `desktop`. `nil` follows it.
    public var desktopUnfolded: Bool?
    public var reader: Bool?
    public var popUpBanners: Bool?
    /// Whether the site may use the device's location in a regular tab; `nil` asks.
    public var location: Bool?
    /// Whether the site's own bars stay below the camera; `nil` follows the Toolbars setting.
    public var clearCamera: Bool?

    public init(zoom: Double? = nil, darkPage: Bool? = nil, desktop: Bool? = nil, reader: Bool? = nil,
                popUpBanners: Bool? = nil, location: Bool? = nil, clearCamera: Bool? = nil, desktopUnfolded: Bool? = nil) {
        self.zoom = zoom
        self.darkPage = darkPage
        self.desktop = desktop
        self.reader = reader
        self.popUpBanners = popUpBanners
        self.location = location
        self.clearCamera = clearCamera
        self.desktopUnfolded = desktopUnfolded
    }

    /// Replays only the choices that changed, clearing included, so a stale copy keeps the site's other saved ones.
    public mutating func applyEdit(from before: Self, to after: Self) {
        func copy<Value: Equatable>(_ key: WritableKeyPath<Self, Value>) {
            if before[keyPath: key] != after[keyPath: key] { self[keyPath: key] = after[keyPath: key] }
        }
        copy(\.zoom)
        copy(\.darkPage)
        copy(\.desktop)
        copy(\.desktopUnfolded)
        copy(\.reader)
        copy(\.popUpBanners)
        copy(\.location)
        copy(\.clearCamera)
    }

    /// What Settings lists beside the site. Empty when nothing differs.
    public func userSummary(folds: Bool) -> String { choices(folds: folds).map(\.shown).joined(separator: ", ") }

    /// What a problem report says about the site, or nil when nothing differs.
    public var diagnosticSummary: String? {
        let choices = choices(folds: false)
        return choices.isEmpty ? nil : choices.map(\.reported).joined(separator: ", ")
    }

    /// Every choice made for the site, as Settings shows it and as a problem report names it.
    /// A new property adds its entry here and in `applyEdit`.
    private func choices(folds: Bool) -> [(shown: String, reported: String)] {
        let wide = " when " + ToolbarLayout.wide.title(folds: folds).lowercased()
        let percent = zoom.map { $0.formatted(.percent) }
        return [
            percent.map { ($0, "Zoom=\($0)") },
            darkPage.map { $0 ? ("Dark", "Dark Page=on") : ("Not dark", "Dark Page=off") },
            popUpBanners.map { $0 ? ("Pop-up banner on", "PopUpBanners=on") : ("Pop-up banner off", "PopUpBanners=off") },
            location.map { $0 ? ("Location allowed", "Location=allow") : ("Location not allowed", "Location=deny") },
            clearCamera.map {
                $0 ? ("Buttons clear of camera", "ClearCamera=on") : ("Buttons not clear of camera", "ClearCamera=off")
            },
            reader == true ? ("Automatic Reader", "Reader=on") : nil,
            desktop.map { $0 ? ("Desktop", "Desktop=on") : ("Mobile", "Desktop=off") },
            desktopUnfolded.map {
                $0 ? ("Desktop" + wide, "DesktopWide=on") : ("Mobile" + wide, "DesktopWide=off")
            },
        ].compactMap { $0 }
    }
}
