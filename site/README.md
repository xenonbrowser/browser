# xenonbrowser.com

The public home page, FAQ, privacy policy, support page, and custom `404.html` / `500.html` error pages for Xenon Browser. Static HTML, CSS and a small self-hosted
WebGL script (`duo3d.js`): `build.mjs` wraps each page in `src/` in `src/layout.html` and writes the result to `dist/`.
`pages.mjs` holds the shared layout and the generated pages, `changelog.mjs` the release notes and `app-bundle.mjs`
the offline changelog the app carries.

```sh
pnpm install --frozen-lockfile
pnpm exec playwright-core install chromium-headless-shell
node site/build.mjs
node --test site/build.test.mjs
```

On Linux, add `--with-deps` to `playwright-core install` so Chromium's system libraries are present for the browser reflow audit.

Everything in `src/` that is not a page is served as it is:

- `icon.png` (102 px, for the header, footer and browser tab) and `apple-touch-icon.png` (180 px, for home screens and
  favorites) are the app icon. When the icon changes, render it at 360 px with Icon Composer's `ictool` (`--platform iOS
  --rendition Default`), convert it from Display P3 to sRGB and scale it down to both.
- `shots/` holds light and dark captures (`*-light.webp`, `*-dark.webp`, and the looping `reading-*.mp4` and `tabs-*.mp4` clips) of the
  app on iPhone 18 Pro, iPad and iPhone Duo simulators, switched automatically with `prefers-color-scheme`.
  The iPad frame in `src/style.css` is an iPad Pro 11-inch (M5). Use that simulator for new iPad captures. The current
  `ipad-*.webp` pair came from an iPad Air 11-inch, so it is 10 pixels taller than a Pro capture at the same width.
  Use the free Default theme in both appearances and the shipping toolbar order from `ToolbarButton.standard`.
  Choose readable sites, dismiss overlays and inspect every visible tab preview and the entire clip for popups.
  Capture Website Settings fully expanded. Check the sheet meets the device frame along both sides and the bottom.
  Update posters, reduced-motion fallbacks, alt text, video labels and footer attribution with each capture change.
  The repository README's `Docs/Images/` are drawn from these captures and the 360 px icon render by the program attached to
  XEN-527. Redraw them, and update the photo credits in `NOTICE.md`, when the captures or the icon change.
- `og-image.jpg` is the 1200×630 Open Graph preview card for link shares, saved from a lossless original as JPEG at
  quality 90 without chroma subsampling. `vercel.json` redirects its old address, `/og-image.png`.

`build.mjs` gives every page except the error pages its canonical address and lists those addresses in `/sitemap.xml`,
which `/robots.txt` names. A page the build leaves out, such as `/sync` before launch, is absent from both.

It also writes `/bimi.svg`, the logo mail apps can show beside messages from xenonbrowser.com, from the design
package's X. The domain's `default._bimi` DNS record names that address, so never move or rename it. Mail apps accept
only SVG Tiny PS and ignore the file otherwise. After a design update that changes the X, check the built file with the
[BIMI Group's schema](https://bimigroup.org/resources/SVG_PS-latest.rnc.txt) (`jing -c <schema> bimi.svg`).

## Shared design

The brand tokens, the Unbounded heading face (with its SIL Open Font License) and the X, stars and warp artwork come
from [`@xenonbrowser/design`](https://github.com/xenonbrowser/design), pinned in `package.json` here to the full source
commit of one of its releases (`github:xenonbrowser/design#<commit>`) and locked in the repository's `pnpm-lock.yaml`.
`build.mjs` copies the package's `styles/`, `assets/` and `NOTICE.md` to `/vendor/xenon-design/` in the site and in
the app's offline changelog, and `src/style.css` imports its font, token and theme stylesheets from there.
`<body data-xn-surface="marketing">` selects the package's dark marketing theme; the light-appearance product previews
on the home page are marked `data-xn-surface="app"`.

Keep site-specific composition, media and behaviour in `src/`. Use the package's `--xn-*` tokens for brand values
and never copy its font or artwork into `src/`: `build.test.mjs` runs the package's shared audit on the built site and
offline changelog, and fails on hardcoded brand colours, duplicate fonts or logos, missing notices and broken local
asset URLs.

Nothing is fetched from a design service when the site or the app loads.

### Design updates

The website's maintainers own the pin: they review and merge every design update here, and the design repository
only publishes releases. `pnpm design-update`, run from the repository root, is the one updater for it
(`pnpm tool-updates` lists the pin but proposes nothing).

1. `pnpm design-update` compares the pin with the design repository's releases. It reports `current`, exits 1 naming
   the newest stable release, or stops with the reason when a release's tag, version, commit or manifest disagree, or
   when the pinned commit no longer matches a release. It never proposes prereleases or drafts.
2. On a new branch, `node scripts/design-update.mjs --write > "$TMPDIR/design-update.md"` pins that release's commit,
   runs `pnpm install` and checks `package.json`, `pnpm-lock.yaml` and the installed files against the release with
   the design package's shared update-proposal check. A failed check puts both files back. `--releases <file>` reads
   a reviewed release list instead of GitHub.
3. Commit only `site/package.json` and `pnpm-lock.yaml`, as `build(site): update Xenon Design to <version>`, and open a
   pull request with the printed body. It names the release, its commit, the served files that change and the visual
   comparison to attach: the Vercel preview against xenonbrowser.com at desktop, phone and iPhone Duo sizes. A
   lockfile change runs every CI suite, the site build and its shared design audit included, and Vercel builds the
   preview because its ignored build step counts `pnpm-lock.yaml`.
4. Merge by hand once the screenshots are reviewed. Nothing merges or deploys an update on its own.

To hold an update, leave its pull request open or close it. To roll one back, revert its merge commit, or pin an
earlier release's commit, run `pnpm install` and rerun the site tests. Either way the site redeploys from main.

`vercel.json` deploys `site/` as its own Vercel project, with `site` as the project's root directory: it runs the
build, serves `dist/` with clean URLs and adds the security headers, including a content security policy that allows
only this site's own scripts, styles, images, media and fonts. It installs the
pinned packages with the repository's pnpm version, which `scripts/install-pnpm.mjs` downloads and [checks against the
lockfile](../Docs/tool-updates.md#node-and-pnpm), and skips a build (`node build.mjs --ignore`) when a push changes
neither `site/`, that script nor the repository's pnpm lockfile or workspace, and the changelog it serves already
lists every release with the same notes, distribution, selected build and publication date. Only a production build
asks GitHub for that comparison: a preview whose push left those files alone is skipped without a request, because
every pull request, agent branch and merge queue entry asking uses up GitHub's limit for requests without a token.

Set `XENON_PUBLIC_FEED` to `https://relay.maudeco.de/changelog/v1/xenon` in Vercel production
and the protected `testflight` environment. The [public Pipeline changelog](../Docs/releasing.md#switching-distribution-consumers)
supplies confirmed releases and disables this site’s Apple receiver. The public GitHub archive
preserves earlier release pages, sections and links. If the configured feed fails, the build stops
and the last deployment stays available. Keep credentials off the site.

Before cutover, on Vercel (`VERCEL=1`) or with `FETCH_RELEASES=1`, a failed GitHub read fails a production build. Local offline
builds and previews that cannot read GitHub use the sample history in `src/releases.json`.

The public archive, version pages and `/changelog/index.json` require a recorded public TestFlight or App Store
milestone. Uploads, approvals and unverified tags stay out. A private rebuild leaves the public notes in place.
A Store build takes precedence for its version, even if a later beta exists. Before the first Store release,
`latest` is null and there is no `/changelog/latest`. After launch that URL shows the latest Store release.
Use `?channel=all` for all public versions or `?channel=testflight` for public beta history.

## Fix evidence

From a full checkout with a current `origin/main`, run `node scripts/distribution.mjs fixes`.
This read-only command checks the remote main SHA and prints one JSON snapshot from public Git history
and GitHub releases. With Pipeline enabled, use the same public feed URL and existing private receipt access.
Only a verified product that includes a gated feature can establish availability for its owner, prerequisites
or activation. It needs no Apple credentials. Discard a failed read and refresh before publishing.

- `main` identifies the snapshot. Each row in `changes` identifies one source fragment by its first-parent
  `commit`, `fragment` file name, public `pr` and `anchors`. `state: "present"` supports a fix on main, and so does
  `"skipped"`: that change shipped without a note, so it has no anchors to link. Match the exact
  associated PR and commit. An edit without original provenance, removal or explicit Git revert
  cannot confirm a fix. A later addition gets a new identity even if the prose is identical.
- Each change's `builds` lists the exact `sha`, `version`, build `number`, `channel` and matching `anchors`.
  `publishedAt` preserves a past milestone. Only `available: true` confirms a fix people can install as of
  reconciliation, with at most one build per channel. It means the channel's live build contains the change
  by commit order on main, and it marks the first public build that did. That build may no longer be live.
  The row already belongs to its change, so never require an anchor to accept availability. `anchors` only
  proves which entries that build's own notes list: version notes for TestFlight, cumulative notes for Store.
  It is empty for builds published before anchors existed.
  If `consistent` is false, discard availability until a complete reconciliation succeeds. The live
  builds must agree on the same set of channel milestones and selections. This also requires a fresh
  reconciliation after upgrading from an older writer. Never infer availability from an upload.
- Link to `/changelog/<version>#<anchor>` only for an ID in that build’s `hostedAnchors` after confirming
  the deployed page contains that ID. A newer beta can include entries missing from the version page
  because the page shows the Store build first. Leave those entries unlinked. Both archive variants
  and the hosted page use the same source IDs. Existing version and section links still work.
  The reviewed backfill below can annotate older records when the complete generated Markdown agrees.
  It cannot rewrite a previously installed archive. Leave ambiguous historical entries unlinked.

## Distribution rollout

Apple sends distribution changes to Relay. Pipeline verifies availability with Apple and
refreshes the public feed before starting **Reconcile distribution** on `main`. The daily
schedule catches missed changes. A repeated delivery with the same public content should
leave the site alone. The former site endpoint `/api/apple` returns 410 in this mode.
Keep the separate TestFlight feedback subscription unchanged.

When changing the feed, follow the [consumer cutover checklist](../Docs/releasing.md#switching-distribution-consumers).
Verify the production build uses the new feed and compare `/changelog/index.json` and historical
version links with the last good deployment. An ignored build leaves the previous deployment active.

### Historical backfill and recovery

Run this checklist only with rollout approval. Leave TestFlight Public and App Store submission manual.
The two archive paths use the same numbered build receipt. Signing requires an up-to-date store history.
The hidden `xenon-builds:v1` comment stores compressed immutable notes per build and the observed milestones.
The trailing `testflight-build` comment tracks the latest processed rebuild. Preserve both comments.
Backfill applies only to the original observer. A configured Pipeline feed supplies the selected builds.

1. Check the protected `testflight` environment has the existing `APP_STORE_CONNECT_KEY_ID`,
   `APP_STORE_CONNECT_ISSUER_ID`, `APP_STORE_CONNECT_PRIVATE_KEY` and `VERCEL_DEPLOY_HOOK_URL` references.
   Confirm the US storefront serves Xenon and the external Public group's invitation matches the site.
   Before launch a missing store listing is expected. A selected version waiting for storefront propagation retries.
2. Dispatch **Reconcile distribution** on main with dry run enabled and `backfill` set to `[]`.
   Review the plan against the tags, processed uploads and attached Apple builds. The import matches upload
   filenames to source commits and excludes internal variants. For intermediate builds and historical dates
   supply a reviewed JSON array of records with `tag`, `sha`, `number` (string), and where applicable
   `store` (previous shipped SHA), `publicAt` and `storeAt` (UTC dates). Use confirmed distribution evidence,
   never the date of beta review or upload. A historical store date requires Apple's matching replaced build.
   Resolve every uncertainty before applying the same inputs with dry run disabled. Repeat the preview to
   verify no changes. A blank backfill input leaves unmapped legacy releases untouched.
3. Keep the distribution webhook on Relay during recovery. Check its delivery and replay status
   in Pipeline before retrying reconciliation. Never return distribution events to the retired site URL.
4. In Pipeline schedule `distribution.yml` on main daily with `dry_run=false` and no backfill.
   Confirm a repeat run writes nothing and skips the hook. A stale served manifest retries deployment even
   when the GitHub update already succeeded. Verify the served JSON, the archive, individual pages and
   Latest against Apple. Check the Public link only appears for an available beta.
5. To pause website refreshes, pause the reconciliation schedule in Pipeline. Retain version tags,
   build records and signed binaries. Correct disputed mappings from verified evidence before resuming.

Update the privacy policy, and its date, in the same change as any app change to what leaves the device.

## Xenon Sync launch

`/sync` explains Xenon Accounts, the recovery kit, export and deletion, and links self-hosters to the canonical
[Xenon Sync installation guide](https://github.com/xenonbrowser/sync/blob/main/docs/installation.md), which owns every
command and storage option. Until launch the site builds without it: no `/sync` page, navigation link, or Sync
sections in the privacy policy, support page and tips page, so the shipping disclosures stay as they are.

| Vercel build environment variable | Effect |
| --- | --- |
| `XENON_SYNC_LAUNCH=1` | Builds `/sync`, its header and footer links, the Sync sections of `/privacy` and `/support`, and the Sync wording on `/contribute` |
| `XENON_SYNC_DESKTOP=1` | Lists verified desktop extensions on `/sync` |
| `XENON_SYNC_PHONE=1` | Lists verified iPhone and iPad apps on `/sync` |

Template blocks between `<!--launch-->` and `<!--/launch-->` appear only in the launch build, and
`<!--prelaunch-->` blocks only before it. `src/sync-clients.json` lists each app and extension with its `status`
(`pending`, `verified` or `rejected`), store `url`, verified `syncs` and `setup` steps. A listing is public only when
it is verified, its URL is HTTPS with no query or fragment, and its kind's variable is set. Every listing starts
pending; mark one verified only after its package is checked against the Sync compatibility matrix.
Once Xenon Accounts accept sign-ups, keep `XENON_SYNC_LAUNCH=1` for as long as any account or backup exists:
unsetting it also removes the Sync sections of the privacy policy. To withdraw a listing, mark it `pending` or unset its
kind's variable instead.

Changing only these variables needs a redeploy with **Use project's Ignore Build Step** cleared, as for
[website tips](#website-tips).

## Support form

Set the Vercel build environment variable `XENON_INTAKE_ORIGIN` to the HTTPS origin that receives reports from `/support`.
Without it the form stays disabled and points to GitHub Issues. Only `/support` allows connections. Its `connect-src`
in `vercel.json` must match that exact origin or the build fails. Change both together.

## Website tips

The hearts in the website header and footer open `/contribute`. The static build includes only the choices with
distinct, public Stripe Payment Links. With none, it omits both hearts and the page. The offline app changelog
never includes the link. Tips for using Xenon give no in-app benefits.

Create one [Payment Link](https://docs.stripe.com/payment-links/create) per row. For the first, select
**Customers choose what to pay** and USD. For the others, select **Products or subscriptions**, use a recurring
USD price with quantity fixed at one, and leave trials and optional extras off.

| Vercel build environment variable | Stripe checkout |
| --- | --- |
| `XENON_STRIPE_ONCE` | Customer chooses the USD amount, once |
| `XENON_STRIPE_MONTHLY_3` | $3 every month |
| `XENON_STRIPE_MONTHLY_5` | $5 every month |
| `XENON_STRIPE_MONTHLY_10` | $10 every month |
| `XENON_STRIPE_ANNUAL_30` | $30 every year |
| `XENON_STRIPE_ANNUAL_50` | $50 every year |
| `XENON_STRIPE_ANNUAL_100` | $100 every year |

Before offering recurring tips, [activate Stripe’s customer portal](https://docs.stripe.com/customer-management/activate-no-code-customer-portal),
allow cancellation and payment method updates, and enable customer emails. Verify the portal link in a sandbox
email. Contributors use their checkout email address to sign in to the portal and manage or cancel their subscription.

Use only the original public `https://buy.stripe.com/…` URLs without query parameters. No Stripe keys are needed.
Use sandbox links for local checks. The build ignores `test_` links when `VERCEL_ENV=production`. Open each live
link with the owner and confirm the recipient, currency, amount and renewal interval without submitting payment.
The build cannot infer a price from a URL. With approval, stage the verified URLs in Vercel’s Production
environment. Leave `XENON_STRIPE_ENABLED` unset so routine changelog builds keep live links hidden.
Only after deployment approval, set `XENON_STRIPE_ENABLED=1` in Production.

For a settings-only change, including replacing a link or disabling tips, open the current production deployment
of `main` in Vercel and choose **Redeploy**. Clear **Use project's Ignore Build Step** as described in
[Vercel’s redeploy instructions](https://vercel.com/docs/project-configuration/project-settings#ignore-build-step-on-redeploy).
Otherwise the changelog check can skip the build and leave the old links online.

After every rollout, verify both hearts and every amount, interval and destination on the public site.
When disabling tips, confirm both hearts are gone and `/contribute` returns 404. To stop a link that people
already have, deactivate it in Stripe as well.
