# Responsiveness

A stalled page must always have an exit. On iPhone and iPad, keep Tabs (tap and pinch), switching, closing,
address editing, Return and Report a Problem independent of a renderer, a snapshot and the storage worker.
Show a cached preview or a placeholder immediately. The first cover has a three-second native deadline, including
when the page never calls back. It uncovers a page that is still waiting to open or still loading. Only an error
WebKit reports can fail that page. A first load that is stopped, becomes a download or gets an empty reply leaves an
empty tab at its address, with no error, and only the person asks for it again. Never bypass privacy rules, replay a
form or add a history visit to recover a renderer.

| Boundary | Budget | How to verify |
| --- | --- | --- |
| Launch | Zero library, launch-picture or Keychain waits before the controls are usable. Restore at most 16 tabs between yields. Only the start page's content waits, for the saved tabs, the library and the icons kept on the device, and never for a site. | Hold the library read, edit the address and switch a split pane before releasing it. The start page shows its canvas alone until then. |
| App switching and clearing history | Zero synchronous worker joins. One app probe per yield. | Repeat leave, background and return. Check the newest session and the cleared library after the writer drains. |
| Tabs and reporting | Zero snapshot replies required to present. | Withhold the renderer, open Tabs and close the stalled page. Check a private report shows the URL switch, omits the URL when turned off and never captures the page. |
| Typing and Return | Zero synchronous full-library rankings. Share one ranking per tab, edit and library revision. | Type into a large imported library and submit while ranking. A stale result must never replace a newer edit. |
| Main-thread work | Keep synchronous input, scene-change and store construction work under 16 ms each. Investigate any stall of 100 ms or more. | Measure app work separately from XCTest launch, keyboard and accessibility waits. |

Keep file access, image work, Keychain, bulk parsing, merging and ranking off the UI actor. Launch reads of saved
state wait on a dispatch thread, so a stalled read never takes a Swift concurrency thread another window needs.
Keep defaults observer delivery on main. Never make a scene callback wait for a queue or let a late reply restore a
cleared preview.
Use immutable inputs, reject stale results and preserve edits made during restore or import.

Follow the [native test workflow](testing.md#native-test-workflow) and record the selected checks.
CI runs the checks in stages. [Testing and CI](testing.md#merge-queue) has the details.

- A pull request's `CI Gate` covers the tooling and site checks. It never builds the app or boots a simulator.
- For a PR that selects the iOS suite, the merge queue runs the responsiveness script, builds the app and runs the
  affected tests on the simulators they need. The [GetMac jobs](testing.md#merge-queue) split iPad and iPhone
  work when both are selected. Duo tests reuse the iPhone build when present, or the primary build otherwise.
  Package tests run when their inputs change.
- `main` runs the responsiveness script, the package tests and the full simulator regression on five GitHub-hosted
  Macs. One push tests at a time and only the newest waiting push runs next, so a commit between them can go without
  a full run.
- A release reuses a full pass on its exact commit. Otherwise GetMac tests what changed since main's last full pass,
  or runs the full suite when there is no earlier pass to compare with.

Locally the full command exercises both iPad targets and the iPhone Duo tests, plus all six [session suites](testing.md#adding-a-test) and the stalled renderer, typing and
Return interactions on iPhone.

## App PR and release checklist

Apply each item to the affected behaviors on a PR and to the complete range before release.

- [ ] Record the tested commit, simulator models, runtime, fixture sizes, CI Gate and local suite results.
- [ ] Compare the same synthetic library and session on both builds. Use 10,000 bookmarks and 200 tabs for store
  work. Record launch to editable field, background to active controls, Tabs to visible cards, input to results and
  synchronous main-thread stalls separately. Use the same launch arguments for both UI samples.
- [ ] Prove progress while the operation is still held. Check cancellation, replacement, privacy, split panes and
  stale callbacks. Drive deadline tests with a controlled clock. Attach the relevant screenshots and recordings.
- [ ] Before release, verify the app PRs in the release range carry the evidence and the chosen commit passed the
  iOS checks. Recheck affected scenarios after a change. Treat a missed budget or a blocked control as a release blocker.
