import Foundation

/// Scripts Xenon runs in a page for its Reader, for translation and to turn a page dark. They are here, apart
/// from the tab that runs them, so that they can be run against a page in a test.
public enum PageTools {
    /// The site's colour scheme, even when the user has not asked for recolouring.
    public static let authorDark = PageScripts.core.call("AuthorDark")

    /// Installed in WebKit's isolated client world. Leave the library dormant until the page needs it.
    public static func darkPage(engine: String, channel: UUID = UUID()) -> String {
        PageScripts.core.call("DarkPage", "function() {\n\(engine)\n}", "'\(channel.uuidString)'", authorDark)
    }

    public static func readerSource(in directory: URL) throws -> String {
        try ["Readability.js", "Readability-readerable.js"].map {
            try String(contentsOf: directory.appending(path: $0), encoding: .utf8)
        }.joined(separator: "\n")
    }

    /// Extract passive HTML and its spoken text together. Apply appearance only in the separate Reader view.
    public static let reader = PageScripts.core.call("Reader", "false")
    public static let readerAppearance = PageScripts.core.call("ReaderAppearance", "appearance")
    public static let articleText = PageScripts.core.call("Reader", "true")

    /// The article as the Reader view shows it, for one whose text a translation has replaced.
    public static let shownArticleText =
        "[...document.querySelectorAll('body > header > :is(h1, p), body > div')].map(part => part.innerText).join('\\n')"

    /// The language the page says it is in, empty when it doesn't.
    public static let pageLanguage = "document.documentElement.lang"

    /// Answers the page's next texts to translate, each as a number to hand its translation back under and the
    /// text. It starts with the page as it is and goes on to whatever the page adds; none left answers empty.
    public static let textsToTranslate = PageScripts.core.call("TextsToTranslate")

    /// Puts translations in the page. `answers` is the numbers `textsToTranslate` gave, each with its translation.
    /// Answers how many it applied: none when the page replaced every text in the meantime.
    public static let putTranslations = "globalThis.__xenonTranslation?.put(answers) ?? 0"

    /// Puts the page's own text back and stops looking for more to translate.
    public static let endTranslation = "globalThis.__xenonTranslation?.stop()"

    /// Tells the app, as a field takes focus, whether its page asks to shrink for the keyboard and scrolls only inside.
    /// WebKit shrinks such a page at once, which cuts the field off before the keyboard is there, and centres the page
    /// anew. It is kept at its full height instead, and `revealField` makes the room. The field can keep the page's focus
    /// while the keyboard is away, so this stands until a field elsewhere takes it.
    public static let reportField = PageScripts.core.call("ReportField", scrolling)

    /// Reveals the field being typed in once the keyboard is up, if the page left it out of sight. With `rising`
    /// the keyboard is on its way to leave `visible` of a page that `reportField` keeps at its full height, and the
    /// field is brought up with it.
    ///
    /// WebKit reveals a field against the page as it was when the keyboard began to rise. A page that shrinks for
    /// the keyboard after that clips the field out of its own scroller. A page that measures the keyboard while
    /// WebKit holds it scrolled past its end finds none, and is told to measure again. A field in sight stays where
    /// it is, and one inside a frame is left to WebKit.
    public static let revealField = "return await " + PageScripts.core.call("RevealField", scrolling)

    /// Brings a page that `revealField` made room in back down as the keyboard leaves, and takes the room away. The page
    /// stays as far down as it reaches without it.
    public static let lowerField = "return await " + PageScripts.core.call("LowerField", scrolling)

    private static let scrolling = PageScripts.core.call("FieldScrolling")
}
