import Foundation

/// A colour a page shows or names, as sRGB channels from 0 to 1.
public struct PageColour: Equatable, Sendable {
    public var red, green, blue: Double

    public init(red: Double, green: Double, blue: Double) {
        (self.red, self.green, self.blue) = (red, green, blue)
    }

    var isLight: Bool {
        func linear(_ channel: Double) -> Double {
            channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue) >= 0.5
    }

    /// Dark Reader already supplies the rendered background. A site's unmodified theme colour
    /// is useful only when it agrees with the appearance of an unthemed page.
    public static func band(named: PageColour?, own: PageColour, dark: Bool) -> PageColour {
        guard !dark, let named, named.isLight == own.isLight else { return own }
        return named
    }
}
