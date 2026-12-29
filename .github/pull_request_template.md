## Change

For app changes, read the [release note](https://github.com/MaudeCode/.github/blob/main/RELEASES.md#release-notes)
alongside related unreleased entries. Check that each line describes one change a reader can recognize.

## Regression proof

## Validation

For app changes, include the [responsiveness evidence](https://github.com/xenonbrowser/browser/blob/main/Docs/responsiveness.md) needed for release.

- [ ] Record the focused tests you ran, their results and the commit. The merge queue runs the `pnpm test` selection. Include affected devices, runtime and fixture sizes when relevant.
- [ ] Show progress before releasing blocked work, including privacy and late replies where applicable.
- [ ] Compare launch, app switching, Tabs and address input against the budgets. Attach changed UI evidence.
- [ ] If `.github/app-size.json` changes, give the size before and after and the reason ([App size](https://github.com/xenonbrowser/browser/blob/main/AGENTS.md#app-size)).

For a native UI change, follow the [Xenon UI rules](https://github.com/xenonbrowser/browser/blob/main/XenonApp/AGENTS.md).

- [ ] Identify the shared surface and controls used, and explain any new pattern.
- [ ] Show theme, accessibility and layout coverage, including alternate entry points and empty states.
- [ ] Include motion evidence and the Reduce Motion result for changed interactions.
- [ ] For features in the [walkthrough map](https://github.com/xenonbrowser/browser/blob/main/XenonApp/AGENTS.md#keep-the-walkthrough-current), name the steps checked against the app and any updates to the tour, replay and tests.

## Risk and rollback
