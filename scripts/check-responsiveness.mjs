// The iOS suite enforces these blocking-API restrictions even on hosts without a simulator.
// The Xenon scheme separately exercises progress while work is held.
// Rules name Swift declarations, never files, so code can move between files and change its indentation.
import { globSync, readFileSync } from "node:fs";

const blank = text => text.replace(/[^\n]/g, " ");

// Swift reads a slash where a value starts as a regex literal, and anywhere else as division.
const literal = /\/\/[^\n]*|\/\*|(?:(?<=[(,=:[{]\s*|\breturn\s+)\/(?![\s/*])(?:\\.|[^\\\n/])+\/|(?<slashes>#+)\/[^]*?\/\k<slashes>)|(#*)("""|")|[()]|[^/#"()]+|[^]/y;

// Blank comments, regexes and string contents at the same length, so offsets and lines still match the source. Code
// interpolated into a string stays.
function blankLiterals(source) {
  let code = "", at = 0;
  const keep = length => { code += source.slice(at, at += length); };
  const drop = length => { code += blank(source.slice(at, at += length)); };
  function string(hashes, quotes) {
    keep(hashes.length + quotes.length);
    while (at < source.length) {
      if (source.startsWith(quotes + hashes, at)) return keep(quotes.length + hashes.length);
      if (source.startsWith("\\" + hashes + "(", at)) {
        drop(1 + hashes.length);
        swift(true);
      } else drop(source.startsWith("\\" + hashes, at) ? 2 + hashes.length : 1);
    }
  }
  function swift(interpolated) {
    for (let depth = 0; at < source.length;) {
      literal.lastIndex = at;
      const [token, , hashes, quotes] = literal.exec(source);
      if (quotes) string(hashes, quotes);
      else if (token === "/*") {
        let nested = 0;
        do {
          const edge = source.startsWith("/*", at) ? 1 : source.startsWith("*/", at) ? -1 : 0;
          nested += edge;
          drop(edge ? 2 : 1);
        } while (nested && at < source.length);
      } else if (token.length > 1 && /^#*\//.test(token)) drop(token.length);
      else {
        keep(token.length);
        if (token === "(") depth++;
        else if (token === ")" && --depth === 0 && interpolated) return;
      }
    }
  }
  swift(false);
  return code;
}

const token = new RegExp([
  "[{}()\\[\\]]",
  // Attributes and modifiers belong to the declaration they precede.
  "(?<![.\\w`])(?:@[\\w.]+(?:\\([^()]*\\))?\\s+|(?:public|package|internal|fileprivate|private|open|final|static|class|nonisolated|"
    + "override|required|convenience|lazy|weak|unowned|mutating|indirect)(?:\\(\\w+\\))?\\s+)*"
    + "(?:(?:class|struct|enum|actor|protocol|extension)\\s+(?<type>`?[\\w.]+`?)|func\\s+(?<method>`?\\w+`?|[^\\s\\w(]+)|"
    + "(?:let|var)\\s+(?<property>`?\\w+`?)|(?<init>init)[?!]?\\s*(?:<[^>]*>\\s*)?(?=\\())",
].join("|"), "g");

// Every type, extension, function and property with its qualified name, such as BrowserStore.Profile.init().
// A property ends with its line, anything else with its closing brace.
export function declarations(source, file = "source", { propertyBodies = false } = {}) {
  const code = blankLiterals(source);
  const found = [], open = [];
  let pending;
  for (const match of code.matchAll(token)) {
    const [text] = match, { index } = match;
    if ("{([".includes(text)) {
      // A brace inside a declaration's own parentheses is a default value, not its body.
      const body = text === "{" && pending?.depth === open.length ? pending : undefined;
      if (body) pending = undefined;
      open.push({ text, body });
    } else if ("})]".includes(text)) {
      const { text: opened, body } = open.pop() ?? {};
      if (opened !== "{(["["})]".indexOf(text)]) throw new Error("Cannot read the declarations in " + file);
      if (body) body.end = index + 1;
      if (pending?.depth > open.length) pending = undefined;
    } else {
      const { type, method, property, init } = match.groups;
      const name = (type ?? property ?? (method ?? init) + "()").replaceAll("`", "");
      const outer = open.findLast(block => block.body)?.body.name;
      const declaration = { name: outer ? outer + "." + name : name, start: index, depth: open.length };
      found.push(declaration);
      if (property) {
        const newline = code.indexOf("\n", index + text.length);
        declaration.end = newline < 0 ? code.length : newline;
      }
      // A protocol's requirement has no body, so whatever is declared after it replaces it.
      // The selector also needs the extent of a computed property. Keep the responsiveness
      // rules' original single-line regions for properties and never absorb a later sibling.
      if (!property || (propertyBodies && /^[^=;{}]*\{/.test(code.slice(index, declaration.end)))) pending = declaration;
      else if (pending?.depth === open.length) pending = undefined;
    }
  }
  if (open.length) throw new Error("Cannot read the declarations in " + file);
  return { code, found: found.filter(({ end }) => end) };
}

// A call counts as detached when any block enclosing it opens straight after `Task.detached(...)`, or after the
// `loadDetached` of AsyncResource, whose own rule below holds it to that.
const outsideDetachedTask = call => ({
  exec(code) {
    const blocks = [];
    for (let i = 0; i < code.length; i++) {
      if (code[i] === "{") blocks.push(/\b(?:Task\.detached\s*(?:\([^)]*\))?|loadDetached|\.updatePicture)\s*$/.test(code.slice(Math.max(0, i - 120), i)));
      else if (code[i] === "}") blocks.pop();
      else if (code.startsWith(call, i) && !blocks.includes(true)) return { index: i };
    }
    return null;
  },
});

const app = "XenonApp/", core = "Core/Sources/", all = "";
const feedbackPresentation = [
  [/\b(?:captureFeedbackSnapshot|takeSnapshot)\s*\(/, "Present Report a Problem independently of snapshots."],
];

const notConcurrent = /^(?!(?:@\w+(?:\([^()]*\))?\s+|\w+\s+)*?@concurrent\b)/;

// Each entry applies its rules to the named declarations, extensions included, or to all code under `root`. A name
// matches at any nesting, so Profile is also BrowserStore.Profile. `except` leaves out the declarations that own the work.
const policy = [
  { root: app, rules: [
    [/\bAdultSiteList\.preload\(/, "Load adult domains only for profiles that opted in."],
  ] },
  { root: core, in: ["AdultSiteList"], rules: [
    [/\.enumerateLines\b/, "Split the domain list with native Swift."],
  ] },
  { root: app, in: ["Profile.init()", "TabManager.init()", "FilterLists.init()", "UpdateNotices.init()"], rules: [
    [/\b(?:JSONDecoder|persistentDomain|BrowserStore\.read)\s*\(/, "Restore launch settings on the snapshot reader."],
  ] },
  { root: app, in: ["DownloadRows"], rules: [
    [/\.resourceValues\b/, "Read download metadata in the disk inventory."],
  ] },
  { root: app, in: ["PrivateLock", "SpokenArticle"], rules: ["canEvaluatePolicy(", "setCategory(", "setActive("].map(call =>
    [outsideDetachedTask(call), "Keep authentication probes and audio session changes off the main actor."]) },
  { root: app, except: ["LinkApp"], rules: [
    [/\bLinkApp\.catalog\b/, "Await the link catalog before routing or presenting apps."],
  ] },
  { root: app, in: ["BrowserRootView.init()"], rules: [
    [/\.composer\(/, "Open the feedback composer on demand."],
  ] },
  { root: app, in: ["SiteIcons.keep()", "SiteIcons.restore()", "SiteIcons.warm()"], rules: [
    [/\bUIImage\(data:/, "Prepare site thumbnails on the icon worker."],
  ] },
  // Every native target shares the browser's preference. Keep direct playback in one type.
  { root: all, except: ["BrowserHaptics"], rules: [
    [/\b(?:UI(?:Impact|Notification|Selection)?FeedbackGenerator|CHHaptic\w*|SensoryFeedback|kSystemSoundID_Vibrate)\b|\.\s*(?:sensoryFeedback|impactOccurred|notificationOccurred|selectionChanged)\s*\(/,
      "Send the action to BrowserHaptics so it respects Haptic Strength."],
  ] },
  { root: all, rules: [
    // Settings' stack binds a typed path. A page pushed by a flag over it kept SwiftUI requeuing the push on every
    // update on hosted iPads, so the main thread never went idle (XEN-264).
    [/\.navigationDestination\s*\(\s*isPresented:/, "Push a page with a NavigationLink or a stack value, never a presentation flag."],
    [/(?<!\bAppStore)\.sync\s*[{(]|\.wait\s*\(/, "Never join storage from a scene or clear action."],
  ] },
  // Strings are read too, since a resource is known by its name.
  { root: all, except: ["BangTable", "BangResolver.init()"], strings: true, rules: [
    [/\bBangResolver\s*\(\s*shortcuts:|\bBangTable\s*\(|forResource:\s*"Bangs"|"Bangs\.json"/,
      "Share the one bang table. Building or reading another costs thousands of entries."],
  ] },
  { root: core, in: ["BangTable"], except: ["BangTable.init()"], rules: [
    [/\bentries\b(?!\s*[:[])/, "Look a bang up by its key, never by going through the table."],
  ] },
  { root: app, in: ["LibraryStore.recordNavigation()", "Profile.recordVisit()"], rules: [
    [/\b(?:profile\.history|historyIndex\.entries)\b/, "Use the history index during navigation."],
  ] },
  { root: core, in: ["HistoryIndex.record()", "HistoryIndex.prepend()", "HistoryIndex.unlink()"], rules: [
    [/\b(?:for|while|entries|firstIndex|first|values|keys|map|filter|sorted)\b/, "Keep history promotion and eviction constant time."],
  ] },
  { root: app, rules: [
    [/(?<!\bTask\.detached\s*\{\s*try\s+\w+\s*)\.\s*isDefault\s*\(/,
      "Run the synchronous default-browser status query directly in a detached task."],
    [/(?<!await )\bkagiSession\.read\(\)/, "Read the session through the asynchronous Keychain owner."],
    [/\bAddressSuggestions\.LocalResults\s*\(/, "Schedule ranking through the shared suggestion request."],
    [/\bUserDefaults\.didChangeNotification\b(?![^{}]*?\)\s*\.(?:sinkOnMain\b|receive\(on:\s*(?:DispatchQueue|RunLoop|OperationQueue)\.main\b))/,
      "Deliver defaults notifications on main."],
    [outsideDetachedTask("ServerCertificates.evaluate("), "Evaluate a page's certificates in a detached task."],
    [/\bCertificateSummary\s*\(\s*der:|\bSecTrust(?:Evaluate|CopyCertificateChain)/,
      "Parse and evaluate certificates only through ServerCertificates.evaluate."],
  ] },
  // A profile lock withdraws the widget and Spotlight copies through the SystemLibrary actor alone.
  { root: app, except: ["SystemLibrary"], rules: [
    [/\b(?:publishWidget|writeWidget|(?<!\bextension )CSSearchableIndex|ReadingChange\.(?:pending|discardStale))\b/,
      "Write the widget, Spotlight and reading changes through SystemLibrary, off the main actor."],
  ] },
  // Leaving the app keeps a picture of the page in front, after the tabs are saved.
  { root: app, except: ["noteLeaving()", "TabSnapshotController.capturePagePreview()"], rules: [
    [/capturePagePreview\s*(?:\(\s*shown:|\{)/, "Open Tabs independently of snapshots."],
  ] },
  // Capturing a page is allowed only after presentation, when the sender requests an attachment.
  { root: app, except: ["TabSnapshotController.capturePagePreview()", "TabSnapshotController.captureFeedbackSnapshot()", "attachCurrentPage()",
    "captureWholePage()", "PageHost.whenDrawn()"], rules: feedbackPresentation },
  // A folding pane may request a paint acknowledgement, never an image to present or a wait on WebKit.
  { root: app, in: ["PageHost.resize()", "PageHost.lead()", "PageHost.undoLead()", "PageHost.whenDrawn()"], rules: [
    [/\bcaptureFeedbackSnapshot\s*\(|\btakeSnapshot\s*\((?!\s*with:\s*\.layoutProbe\s*\))|\bawait\s+page\./,
      "Keep a fold independent of WebKit except for the asynchronous layout probe."],
  ] },
  // Name the profile, the window and each owner it starts apart so removing any boundary requires review.
  { root: app, in: ["Profile", "BrowserStore.init()", "TabManager.init()", "TabManager.begin()", "LibraryStore.init()",
    "PrivacyController.init()", "OfflineArticleStore.init()"], rules: [
    [/\b(?:jpegData|pngData|contentsOfFile)\b|\b(?:Self|BrowserStore)\.read\((?:profile\.)?defaults, \[(?:TabManager\.)?(?:Bookmark|HistoryEntry|SavedTab)/,
      "Defer image work and library decoding until controls are usable."],
    [/Task\.detached\s*\{[^}]*\bsource\./,
      "Read saved state through SnapshotReader.offPool, so a held read never takes a thread another window needs."],
  ] },
  // Back and Forward lists can be a megabyte each. `BrowserSnapshots` edits them on its own worker.
  { root: app, except: ["TabManager.savedHistory()"], rules: [
    [/\btabHistories\b/, "Read a tab's saved history through SnapshotReader.offPool once the tab is shown."],
  ] },
  { root: app, in: ["BrowserStore.activate()"], rules: [
    [/finishRestoration|startPageReveal|warmIcons/, "Take the next foreground refresh without waiting for icons."],
  ] },
  // The start page is drawn once, from memory: its tiles never decode a picture and warming never asks a site.
  { root: app, in: ["FavoriteIcon"], rules: [
    [/UIImage\s*\(|preparingForDisplay|Task\.detached/, "Read a favorite's picture from the shared prepared cache."],
  ] },
  { root: app, in: ["SiteIcons.warm()"], rules: [
    [/\bfetch\s*\(|\bdownloads\b|URLSession/, "Warm icons from the device alone."],
  ] },
  { root: app, in: ["TabManager.pages()", "TabManager.warmIcons()", "TabManager.revealStartPage()"], rules: [
    [/\bbookmarks\s*\.\s*(?:filter|map|compactMap)\b/, "Select the visible bookmark batch before mapping pages."],
    [/\bAddressSuggestions\.site\b/, "Resolve library icon hosts off the main actor."],
  ] },
  { root: app, in: ["LibraryStore.favoriteOffers()"], rules: [
    [/\bAddressSuggestions\.mostVisited\b/, "Rank favorite offers off the main actor."],
  ] },
  { root: app, in: ["FavoriteEditor"], rules: [
    [/\bbookmarks\s*\.\s*(?:contains|first|filter)\b/, "Check bookmark destinations using the profile's URL index."],
  ] },
  { root: app, in: ["NewTabView.viewport()"], rules: [
    [/\bcontent\(\)(?!\s*:\s*nil)/, "Draw the start page's content only once the store reports it ready."],
  ] },
  { root: app, in: ["ImportExportSettings"], rules: [
    [/\b(?:String|Data)\s*\(\s*contentsOf:|BookmarkFile\.(?:read|html)\s*\(/, "Use asynchronous, on-demand bookmark transfers."],
  ] },
  { root: app, in: ["LinkApp"], rules: [
    [/catalog\.filter\s*\{/, "Yield between batches of installed-app probes."],
  ] },
  { root: app, in: ["BrowserWebView.updateUIView()"], rules: [
    [/addUserScript|evaluateJavaScript|callAsyncJavaScript|URLSession|\.applyDarkPagesSetting\(/,
      "Prepare page themes in navigation policy and react to changes outside view updates."],
  ] },
  { root: app, in: ["BrowserTab", "TabWebView", "BundledChangelogSchemeHandler", "TabPageDialogs", "TabPopUpController", "PopUpObserver",
    "TabPrintController", "PrintObserver", "InertPage",
    "TabReaderController", "TabSnapshotController", "TabTranslationController"], rules: [
    [/\b(?:String|Data)\(contentsOf:|URLSession\.shared/, "Keep script loading and network access off the tab's main actor."],
  ] },
  { root: app, in: ["TabReaderController.readerSource"], rules: [
    [/^(?!.*\bstatic let readerSource\s*=\s*Task\.detached\b)/, "Load Readability in a detached task."],
  ] },
  { root: app, in: ["PageScripts.reading"], rules: [
    [/^(?!.*\bstatic var reading\s*=\s*Task\.detached\b[^{]*\{[^}]*\bapp\b[^}]*\bcore\b)/,
      "Read the app's and the package's page scripts in one detached task."],
  ] },
  { root: app, in: ["PageTools.consentSource"], rules: [
    [/^(?!.*\bstatic let consentSource\s*=\s*Task\.detached\b)/, "Prepare the bundled consent engine in a detached task."],
  ] },
  { root: app, in: ["DarkPages"], rules: ["String(contentsOf:", "Data(contentsOf:"].map(call =>
    [outsideDetachedTask(call), "Read the theme engine in the detached source task."]) },
  // The dark page being left stays on screen only as the render server's picture, and only until a native deadline.
  { root: app, in: ["TabSnapshotController.holdPage()", "TabSnapshotController.showHeldPage()"], rules: [
    [/takeSnapshot|UIGraphicsImageRenderer|\.pngData|\.jpegData/,
      "Hold the page being left with a view snapshot, never an image prepared during navigation."],
  ] },
  // Resource reads, bulk parsing and trust evaluation belong in detached tasks.
  { root: app, in: ["BrowserProfiles", "FocusProfile", "BrowsingFocusFilter"], rules: [
    [outsideDetachedTask("FileManager.default"), "Remove profile files off the main actor."],
  ] },
  { root: app, in: ["TabManager.bookmarkPages()", "TabManager.iconSites()", "FavoriteOffers.sections()", "Profile.index()"], rules: [
    [notConcurrent, "Build bookmark indexes, icon lists and favorite offers off the main actor."],
  ] },
  { root: core, in: ["BangIndex.build()", "BangIndex.matches()", "BangSearch.initialKeys()", "BangResolver.suggestions()"], rules: [
    [notConcurrent, "Keep bang indexing and filtering off the main actor."],
  ] },
  { root: core, in: ["OpenTabCandidate.suggestions()"], rules: [
    [notConcurrent, "Match and filter open tabs off the main actor."],
  ] },
  // WebKit isolates its async API to MainActor. Keep the batch and conversion on the concurrent executor.
  { root: app, in: ["prepare", "compile", "linkRules"].map(method => `FilterLists.${method}()`), rules: [
    [notConcurrent, "Prepare and compile filter lists outside the main actor."],
  ] },
  { root: core, in: ["XenonFeedbackStore"], rules: [
    [/\.write\(to:|\.createDirectory\(|FileManager\.default\.removeItem\(/, "Stage feedback screenshots outside the main actor."],
  ] },
  { root: core, in: ["AsyncResource"], rules: [
    [outsideDetachedTask("await read("), "Read a resource in the detached loading task."],
  ] },
  // The lists' own loaders extend AsyncResource.
  { root: core, in: ["PublicSuffixList", "AdultSiteList", "AsyncResource"], rules: [
    [outsideDetachedTask("String(contentsOf:"), "Read a bundled list off the main actor."],
    [outsideDetachedTask("Data(contentsOf:"), "Read a bundled list off the main actor."],
    [outsideDetachedTask("PublicSuffixList("), "Parse the suffix list in the detached loading task."],
    [outsideDetachedTask("AdultSiteList("), "Parse the adult-site list in the detached loading task."],
  ] },
];

/** The policy's findings in `sources`, each file's Swift by its path. A named declaration that is gone needs review. */
export function check(sources) {
  const files = Object.entries(sources).map(([file, source]) => ({ file, source, ...declarations(source, file) }));
  const findings = new Set();
  for (const { root, in: owners, except = [], strings, rules } of policy) {
    const missing = new Set([...owners ?? [], ...except]);
    for (const { file, source, code, found } of files.filter(({ file }) => file.startsWith(root))) {
      const named = names => names.flatMap(name => found.filter(declaration => {
        const matches = ("." + declaration.name).endsWith("." + name);
        if (matches) missing.delete(name);
        return matches;
      }));
      let text = strings ? source : code;
      for (const { start, end } of named(except)) text = text.slice(0, start) + blank(text.slice(start, end)) + text.slice(end);
      for (const { start, end } of owners ? named(owners) : [{ start: 0, end: text.length }]) {
        const region = text.slice(start, end);
        for (const [pattern, message] of rules) {
          const match = pattern.exec(region);
          if (match) findings.add(file + ":" + code.slice(0, start + match.index).split("\n").length + " " + message);
        }
      }
    }
    for (const name of missing) findings.add("Review the responsiveness rules for " + name);
  }
  return [...findings];
}

if (import.meta.main) {
  const files = globSync([app + "**/*.swift", core + "**/*.swift"]).sort();
  const findings = check(Object.fromEntries(files.map(file => [file, readFileSync(file, "utf8")])));
  for (const finding of findings) console.error(finding);
  if (findings.length) process.exitCode = 1;
}
