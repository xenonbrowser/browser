# Tool updates

From a clean checkout, run `pnpm install --frozen-lockfile && pnpm tool-updates`. Use the Node version in
`.node-version`. The checker reads public registries and GitHub. It accepts the existing `GITHUB_TOKEN` or
`GH_TOKEN` for GitHub API limits. Each row gives the state, ID, current pin, candidate, source and any hold
or error. Exit 0 means no actionable updates, 1 means updates are available and 2 means incomplete evidence.
Use `pnpm tool-updates --verify` for the offline consistency and asset checks in tooling CI.
An unavailable source does not hide other results. A dash means the source has no machine-selected candidate.

**Check dependencies** (`.github/workflows/tool-updates.yml`) runs this check on manual dispatch on main.
It writes a read-only job summary and fails on errors. The owner can register that dispatch in Pipeline.
There is no repository cron, bot installation or write token.

## Propose one candidate

1. Copy an ID from an `update` row. On a Mac with the [build prerequisites](building.md#build), run
   `pnpm tool-updates --write darkreader` to regenerate and validate a local patch. Review `git diff`.
   The command restores the input pins on a failed check. Reinstall with `pnpm install --frozen-lockfile`
   to restore the local packages after a failure.
2. To open a draft directly, start instead at a clean origin/main with authenticated Git and GitHub CLI.
   Run `pnpm tool-updates --pr darkreader --ticket XEN-N`, replacing N with the update ticket number.
   This runs the same regeneration, switches to a dedicated branch, commits only the selected files and
   opens a draft against main with source, diff summary, checks and rollback. An existing proposal for
   the same ticket, dependency and candidate, including a closed one, is reused. Reopen it to resume.
   If publication stops after pushing, inspect that branch and open its draft by hand.
3. Review release compatibility, local patches, attribution and generated diffs. Add any required app
   release note and run the normal PR checks before marking ready. Only merge through review and CI.
   Close a proposal to hold it. To pause a source across releases, put its ID and reason in `holds`
   in `scripts/update-policy.json`. Remove that entry to resume. Revert a merged update by reverting
   its merge commit through a PR.

## Sources and checks

- All package.json dependency blocks and the pnpm version use the workspace lock. Pin exact npm
  versions or GitHub commits. Stable npm latest and GitHub release commits are candidates. Repositories
  without releases use their default branch. Older or divergent revisions are held. All actions
  from one repository and commit update together. Keep full commit hashes.
- The site design pin delegates to [design-update](../site/README.md#design-updates) for release mapping,
  proposals and visual review. Run that updater separately.
- For a bundled package, list its files and licence in `scripts/third-party.json`, update
  `XenonApp/Resources/Acknowledgements.json` and `NOTICE.md` as needed and run `pnpm xcodegen generate`.
  The updater builds for the simulator, runs `scripts/third-party.sh --check` on the app and checks for project
  drift: only the package's own files may join or leave the build phase's inputs. Dark Reader also runs the WebKit dark page cases in PageToolsTests. The install stops when
  `patches/darkreader.patch` no longer fits the new version. Make the patch again with `pnpm patch darkreader`.
  Never check in the package script or licence. Filter subscriptions keep their existing runtime refresh path.
- Pin Swift revisions only in Package.swift, which the Xcode project uses as a local package, and resolve SwiftPM.
  The checker compares them with Package.resolved. Cargo uses the locked version for each direct crate and
  checks the new lock checksum. The adblock update also moves its two source attributions.
  Cargo build scripts execute local code, including in the mandatory push hook. Generate the patch
  with `--write` first. Inspect the lock diff and the fetched crate sources, including transitive
  changes, in an isolated environment. Only after review, run the usual `--pr` command on a clean
  checkout with `--reviewed-patch SHA256` using the digest printed by `--write`. A different resolution
  stops before any build. The approved patch runs locked Cargo tests and the shared AdblockFFI build.
- Add binary releases to `scripts/pinned-releases.cjs` with release tag, asset, SHA-256 and binary path.
  Proposals require an unambiguous upstream asset digest and run the verified installer. XcodeGen also
  regenerates the project. Keep project.yml's xcodeVersion at 16.0 pending project settings review.
  Rust and Xcode toolchain changes require manual runner checks, as does [Node](#node-and-pnpm). Verify Xcode on signing and CI images.
- Hand-selected trademark artwork has no release pin. Record its origin, licence and reviewed file SHA-256
  in `scripts/update-policy.json`. Check the original artwork and attribution before changing a digest.
  For a new manifest format add discovery and validation in `scripts/tool-updates-inventory.cjs`, release
  selection in `scripts/tool-updates.cjs` and regeneration in `scripts/tool-updates-proposal.cjs`.
  Exercise it offline with `node --test scripts/tool-updates.test.cjs`.

## Node and pnpm

**Node.** `.node-version` holds one full release, such as `26.15.1`, so every CI job of a commit runs the same Node.
`pnpm tool-updates --verify` refuses a major or a range. To bump it, read the newest LTS release in the `node` row of
`pnpm tool-updates` (held, so nothing proposes it), write that version to `.node-version` by hand and open a PR. That
file runs every CI suite. Stay on the same major until all runners support the next one.

Vercel offers Node majors only. The site builds on the newest release of the major in its Vercel project settings,
whatever `.node-version` says. Change that setting together with the major here.

**pnpm.** `packageManager` in `package.json` names the version and `pnpm-lock.yaml` pins its bytes: an integrity for
`pnpm` and for the native program of each platform, `@pnpm/exe.<platform>`. `pnpm tool-updates --verify` requires all of
them. Leave `packageManager` without a hash, because pnpm 12 ignores one there.

- Vercel installs through `scripts/install-pnpm.mjs`. It downloads the platform's program, refuses it unless its
  SHA-512 matches the lockfile and runs no install script.
- CI installs through `pnpm/action-setup`. It installs a first pnpm from its own lockfile, whose `pnpm self-update`
  refuses a version without a valid npm registry signature. The signing keys are part of that first pnpm. Check this
  again when the action's pinned commit changes.
