# Xenon Accounts

A profile can connect to a Xenon Account, whose service is [Xenon Sync](https://github.com/xenonbrowser/sync). The
service stores only encrypted data. The keys stay in the device keychain and in the recovery kit a person saves.

Browsing never needs an account. A profile without one sends nothing to the service.

## Availability

Native Accounts and Sync share one temporary condition, `XENON_FEATURE_SYNC`. Use it for every collection,
profile, Send Tab, storage, migration, background task and request that belongs to Sync. Keep simulated services
inside their additional `DEBUG || XENON_DEV` guard. Follow [Temporary features](building.md#temporary-features)
to change the declaration. The next release after 1.9.1 excludes Sync regardless of version, including internal
and external TestFlight, rebuilds and the App Store. Completing the prerequisites does not lift the exclusion.

- `Config/Features.json` registers the capability and `Config/FeatureReleases.json` records the owner's decision.
  The 1.10.0 review boundary stops builds for a fresh owner decision. It never grants activation. Revisit activation at planning for the first release after the excluded
  release or completion of the prerequisites, whichever is earlier. Only a later release with XEN-89 and XEN-765
  complete and fresh explicit owner approval on XEN-767 may activate it.
- The generated `Config/DevFeatures.xcconfig` enables the same code in the app, XenonCore and tests.
  The simulator runner passes it explicitly. Xenon Dev includes it via `Config/Dev.xcconfig` even in Release.
  Plain Debug, distribution and standalone Swift package builds leave it off.
- `Config/Sync.xcconfig` supplies permission wording and selects the pinned swift-sodium checkout's static iOS
  library. Leave Xcode's SourcePackages folder in its default location under DerivedData. The Swift package
  dependency is limited to macOS for package tests. At activation, move the iOS dependency back into the package,
  promote the dedicated assets, credits and permission wording and review [associated domains](signing.md#associated-domains).

### Check a release candidate

Use the [TestFlight feature checks](releasing.md#testflight-feature-checks) before **each** TestFlight build,
rebuild or App Store submission. The shared verifier checks the dispatch plan against the selected SHA, then
validates the signed product and retains evidence. For local proof, use the run's original main commit as
`DISPATCH`, the selected full commit as `SHA`, the numeric `VERSION` and `CHANNEL` of `internal` or `release`. Start in a clean checkout of the selected commit with the pinned tools and dependencies.
Stop on missing or inconsistent evidence. Never substitute a newer commit or change the flags to get a pass.

```bash
set -euo pipefail
test "$(git rev-parse HEAD)" = "$SHA"
test -z "$(git status --porcelain)"
pnpm xcodegen generate
git diff --exit-code
node scripts/lib/features.mjs check
node scripts/lib/features.mjs release "$DISPATCH" "$SHA" "$VERSION" "$CHANNEL"
for variant in distribution dev; do
  root=".build/sync-$SHA-$variant"
  options=(-project Xenon.xcodeproj -scheme Xenon -configuration Release -destination 'generic/platform=iOS'
           -derivedDataPath "$root" CODE_SIGNING_ALLOWED=NO LD_GENERATE_MAP_FILE=YES)
  if [[ $variant = dev ]]; then options+=(-xcconfig Config/Dev.xcconfig); fi
  xcodebuild "${options[@]}" -showBuildSettings -json > "$root-settings.json"
  xcodebuild build "${options[@]}" > "$root-build.log"
  app="$root/Build/Products/Release-iphoneos/Xenon.app"
  node scripts/lib/features.mjs inspect "$app" "$variant" | tee "$root-proof.json"
  find "$root/Build/Intermediates.noindex/Xenon.build" -name '*LinkMap*.txt' -print
  plutil -p "$app/Info.plist" | grep -E 'CameraUsage|FaceIDUsage|CFBundleIdentifier'
done
pnpm test:focus XenonTests/SyncHostedTests/testJoinedAccountIsRefusedToAnotherProfile
printf '// No development settings.\n' > .build/plain.xcconfig
XCODE_XCCONFIG_FILE="$PWD/.build/plain.xcconfig" pnpm test:focus \
  'XenonTests/BrowserMenusTests/settingsSearchOffersAccountSetupOnlyWithSync()' \
  XenonTests/EdgeToolbarHostedTests/testFirstAddressLoadsAfterSwitchingIntoAProfile \
  XenonTests/LibraryHostedTests/testBookmarkEditorFromSettingsNeedsNoOpenTab
```

Record the SHA, decision, settings, product hashes, link maps and test result. Require the SYNC record with
every observation present in Dev and absent in distribution. Check the compiler invocations for both modules,
the account and recovery code, preference and keychain names, pairing and custom server paths, and the compiled
catalog. Only the Dev app may link libsodium. No extension may link it. A resolved source checkout is normal.
Compare the app and extension entitlement inputs. Distribution must preserve the default-browser entitlement,
production push and app group, without account domains. Check the actual signed archive before upload too.

```bash
app="$ARCHIVE/Products/Applications/Xenon.app"
node scripts/lib/features.mjs inspect "$app" distribution
for product in "$app" "$app"/PlugIns/*.appex; do
  codesign -d --entitlements - "$product"
done
```

Keep the selected release on hold if the signed product cannot be checked. These commands never authorize
signing, an upload or activation.

## Where things live

| Part | Does |
| --- | --- |
| `SyncTransport`, `SyncService` | The one HTTP boundary. It follows no redirect. A custom server has to identify itself before anything private is sent |
| `SyncCrypto`, `RecoveryKit`, `SyncRecords` | Encryption, in the formats the browser extension also reads. `Core/Tests/XenonCoreTests/SyncFixtures` holds vectors both sides open |
| `SyncAccount` | The account of one profile: keys, sign-in, joining, devices, kits, export and erasing. An actor, away from the main actor |
| `SyncModel` | What Settings shows of it. Each `BrowserStore.Profile` owns one |
| `SyncGuide` | Leads from what Xenon Sync is to a connected profile, and shows every new recovery kit. `SyncModel` decides which page is due, so a guide that was closed goes on where it stopped |
| `BrowserProfiles` | Keeps an account to one profile per device, and erases the keys with a removed profile |

## Rules to keep

- **One account per profile.** A mark in the profile's preferences names its account by a digest, so a profile that is
  not open can still refuse a second one. Keys without a mark are left from an earlier installation and are erased.
- **Keys go first.** Disconnecting and removing a profile erase the keys at once, offline too. The service hears of it
  when it can be reached. Until then the account still lists the device.
- **Late answers count for nothing.** Work belongs to a revision of the model, and joining checks that the keys were not
  dropped meanwhile.
- **Signing in opens nothing.** It manages the account. Only a connected device or the recovery kit opens the data.
- **An email code can't change the account.** Sensitive changes need a passkey, Apple, Google or GitHub sign-in from the
  last five minutes.
- **Every page of the guide can be left.** Closing says what stays behind, and an account made a moment ago can be deleted
  from there.
- **A saved kit proves itself.** After Save to Files the app reads the file back and opens the account with it. Only a kit
  that was copied, or a file that can't be read, has to be opened or pasted. A complete kit is checked at once.
- **Say only what works.** The guide says that bookmarks start syncing in an update. The change that syncs them removes
  that line, and the launch waits for it.
- **The device owner approves** another device, new keys, a new kit, a device's removal and an export.

## Trying it

Explicit development simulators and Xenon Dev show Development at the end of the Xenon Sync page. Service changes the three addresses
together, and only while no profile has an account.

- **Production** and **Staging** are the live services. Passkeys and provider pages need the associated domain that
  [Signing](signing.md#associated-domains) describes.
- **Simulated** runs the service inside the app. No network, passkey or real account is used. Its sign-in screens let you
  answer as someone new, as Alex Rivera, whose other device approves requests, or as someone who declines. Alex Rivera's
  address is `alex@example.test`, and the email code is `123456`.
