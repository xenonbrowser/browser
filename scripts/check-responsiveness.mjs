// The iOS suite enforces these blocking-API restrictions even on hosts without a simulator.
// The Xenon scheme separately exercises progress while work is held.
import { globSync, readFileSync } from "node:fs";

function check(owner, rules, scope = /[\s\S]+/) {
  const file = (owner.startsWith("Core/") ? owner : "XenonApp/" + owner) + ".swift";
  const source = readFileSync(file, "utf8").replace(/^[ \t]*\/\/.*$/gm, "");
  const region = scope.exec(source);
  if (!region) throw new Error("Review the responsiveness rules for " + file);
  for (const [pattern, message] of rules) {
    const match = pattern.exec(region[0]);
    if (!match) continue;
    const line = source.slice(0, region.index + match.index).split("\n").length;
    console.error(file + ":" + line + " " + message);
    process.exitCode = 1;
  }
}

// Every native target shares the browser's preference. Keep direct playback in one file.
for (const file of globSync(["XenonApp/**/*.swift", "Core/Sources/**/*.swift"])) {
  if (file === "XenonApp/Browser/BrowserHaptics.swift") continue;
  const owner = file.replace(/^XenonApp\//, "").replace(/\.swift$/, "");
  check(owner, [
    [/\b(?:UI(?:Impact|Notification|Selection)?FeedbackGenerator|CHHaptic\w*|SensoryFeedback|kSystemSoundID_Vibrate)\b|\.\s*(?:sensoryFeedback|impactOccurred|notificationOccurred|selectionChanged)\s*\(/,
      "Send the action to BrowserHaptics so it respects Haptic Strength."],
    // Settings' stack binds a typed path. A page pushed by a flag over it kept SwiftUI requeuing the push on every
    // update on hosted iPads, so the main thread never went idle (XEN-264).
    [/\.navigationDestination\s*\(\s*isPresented:/, "Push a page with a NavigationLink or a stack value, never a presentation flag."],
  ]);
}

for (const owner of ["Browser/BrowserStore", "Browser/BrowserProfiles", "Core/Sources/XenonCore/LibraryModels"]) {
  check(owner, [[/\.sync\s*[{(]|\.wait\s*\(/, "Never join storage from a scene or clear action."]]);
}
// Widget files, their reading changes and the Spotlight index belong to the SystemLibrary actor (XEN-408).
for (const owner of ["Browser/BrowserStore", "Browser/BrowserProfiles", "UI/ProfileSettings"]) {
  check(owner, [[/\bCSSearchableIndex\b|\bWidgetCenter\b|\bpublishWidget\s*\(|\bReadingChange\.pending\s*\(/,
    "Withdraw and publish exported copies through the SystemLibrary actor."]]);
}
check("Browser/SystemLibrary", [
  [/@MainActor|DispatchQueue\.main|MainActor\.run/, "Keep widget files and the Spotlight index off the main actor."],
], /^actor SystemLibrary\b[\s\S]*/m);
check("Browser/BrowserStore", [
  [/(?<!\bTask\.detached\s*\{\s*try\s+\w+\s*)\.\s*isDefault\s*\(/,
    "Run the synchronous default-browser status query directly in a detached task."],
  [/(?<!await )\bkagiSession\.read\(\)/, "Read the session through the asynchronous Keychain owner."],
  [/\bAddressSuggestions\.LocalResults\s*\(/, "Schedule ranking through the shared suggestion request."],
]);
// Check the profile and scene separately so removing either boundary requires review.
for (const scope of [/^    final class Profile\b[\s\S]*?^    \}/m, /^    (?:private )?init\([\s\S]*?^    \}/m]) {
  check("Browser/BrowserStore", [
    [/\b(?:jpegData|pngData|contentsOfFile)\b|\b(?:Self|BrowserStore)\.read\(defaults, \[(?:Bookmark|HistoryEntry|SavedTab)/,
      "Defer image work and library decoding until controls are usable."],
    [/Task\.detached\s*\{[^}]*\bsource\./,
      "Read saved state through SnapshotReader.offPool, so a held read never takes a thread another window needs."],
  ], scope);
}
// The start page is drawn once, from memory: its tiles never decode a picture and warming never asks a site.
check("UI/NewTabView", [
  [/UIImage\s*\(|preparingForDisplay|Task\.detached/, "Read a favorite's picture from the shared prepared cache."],
], /^struct FavoriteIcon\b[\s\S]*?^\}/m);
check("UI/XenonTheme", [
  [/\bfetch\s*\(|\bdownloads\b|URLSession/, "Warm icons from the device alone."],
], /^    func warm\b[\s\S]*?^    \}/m);
check("Browser/BrowserStore", [
  [/finishRestoration|startPageReveal|warmIcons/, "Take the next foreground refresh without waiting for icons."],
], /^    func activate\b[\s\S]*?^    \}/m);
check("UI/NewTabView", [
  [/\bcontent\(\)(?!\s*:\s*nil)/, "Draw the start page's content only once the store reports it ready."],
], /^    private func viewport\b[\s\S]*?^    \}/m);
check("UI/BrowserRootView", [
  [/capturePagePreview\s*(?:\(\s*shown:|\{)/, "Open Tabs independently of snapshots."],
]);
const feedbackPresentation = [
  [/\b(?:captureFeedbackSnapshot|takeSnapshot)\s*\(/, "Present Report a Problem independently of snapshots."],
];
check("Core/Sources/XenonCore/Feedback", [
  [/\.write\(to:|\.createDirectory\(/, "Stage feedback screenshots outside the main actor."],
], /^@MainActor\s+@Observable\s+public final class XenonFeedbackStore\b[\s\S]*?^\}/m);
check("UI/BrowserRootView", feedbackPresentation);
// Capturing a page is allowed only after presentation, when the sender requests an attachment.
check("UI/FeedbackSheet", feedbackPresentation, /^struct FeedbackModalView\b[\s\S]*?^\}/m);
check("UI/SettingsView", [
  [/\b(?:String|Data)\s*\(\s*contentsOf:|BookmarkFile\.(?:read|html)\s*\(/,
    "Use asynchronous, on-demand bookmark transfers."],
], /struct ImportExportSettings\b[\s\S]*?^\}/m);
check("Browser/AppLinks", [
  [/catalog\.filter\s*\{/, "Yield between batches of installed-app probes."],
]);
check("Browser/BrowserWebView", [
  [/addUserScript|evaluateJavaScript|callAsyncJavaScript|URLSession|\.applyDarkPagesSetting\(/,
    "Prepare page themes in navigation policy and react to changes outside view updates."],
], /func updateUIView\b[\s\S]*?^    \}/m);
check("Browser/BrowserTab", [
  [/\b(?:String|Data)\(contentsOf:|URLSession\.shared/, "Keep script loading and network access off the tab's main actor."],
]);
check("Browser/BrowserTab", [
  [/^(?!private static let readerSource\s*=\s*Task\.detached\b)/, "Load Readability in a detached task."],
], /private static let readerSource\b[^\n]*/);
check("Browser/CookieAnswers", [
  [/^(?!static let consentSource\s*=\s*Task\.detached\b)/, "Prepare the bundled consent engine in a detached task."],
], /static let consentSource\b[^\n]*/);
check("Browser/DarkPages", [
  [/\b(?:String|Data)\(contentsOf:/, "Read the theme engine in the detached source task."],
], /private let session\b[\s\S]*$/);
// The dark page being left stays on screen only as the render server's picture, and only until a native deadline.
check("Browser/BrowserTab", [
  [/takeSnapshot|UIGraphicsImageRenderer|\.pngData|\.jpegData/,
    "Hold the page being left with a view snapshot, never an image prepared during navigation."],
], /^    private func holdPage\b[\s\S]*?\bclock\.sleep\(for: \.milliseconds[\s\S]*?^    \}/m);
// Resource reads, bulk parsing and trust evaluation belong in detached tasks.
// A call counts as detached when any block enclosing it opens straight after `Task.detached(...)`.
const outsideDetachedTask = call => ({
  exec(text) {
    // Blank string contents, keeping their length, so a brace in a string never opens or closes a block.
    const source = text.replace(/"(?:\\.|[^"\\\n])*"/g, string => '"' + " ".repeat(string.length - 2) + '"');
    const blocks = [];
    for (let i = 0; i < source.length; i++) {
      if (source[i] === "{") blocks.push(/\bTask\.detached\s*(?:\([^)]*\))?\s*$/.test(source.slice(Math.max(0, i - 120), i)));
      else if (source[i] === "}") blocks.pop();
      else if (source.startsWith(call, i) && !blocks.includes(true)) return { index: i };
    }
    return null;
  },
});
check("Browser/BrowserProfiles", [
  [outsideDetachedTask("FileManager.default"), "Remove profile files off the main actor."],
]);
check("Core/Sources/XenonCore/PublicSuffixList", [
  [outsideDetachedTask("String(contentsOf:"), "Read the bundled suffix list off the main actor."],
  [outsideDetachedTask("PublicSuffixList("), "Parse the suffix list in the detached loading task."],
]);
check("Core/Sources/XenonCore/AdultSiteList", [
  [outsideDetachedTask("String(contentsOf:"), "Read the bundled adult-site list off the main actor."],
  [outsideDetachedTask("AdultSiteList("), "Parse the adult-site list in the detached loading task."],
]);
check("UI/ConnectionPanel", [
  [outsideDetachedTask("ServerCertificates.evaluate("), "Evaluate a page's certificates in a detached task."],
  [/\bCertificateSummary\s*\(\s*der:|\bSecTrust(?:Evaluate|CopyCertificateChain)/,
    "Parse and evaluate certificates only through ServerCertificates.evaluate."],
]);

// WebKit isolates its async API to MainActor. Keep the batch and conversion on the concurrent executor.
for (const method of ["prepare", "compile"]) {
  check("Browser/FilterLists", [
    [/^(?!.*@concurrent\b)/, "Prepare and compile filter lists outside the main actor."],
  ], new RegExp(`^.*static func ${method}\\(`, "m"));
}
