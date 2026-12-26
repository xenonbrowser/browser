# Xenon Accounts

A profile can connect to a Xenon Account, whose service is [Xenon Sync](https://github.com/xenonbrowser/sync). The
service stores only encrypted data. The keys stay in the device keychain and in the recovery kit a person saves.

Browsing never needs an account. A profile without one sends nothing to the service.

## Availability

Xenon Accounts are compiled only into Debug builds and [Xenon Dev](building.md#xenon-dev) until the launch is approved.
A TestFlight or App Store build holds none of the code, artwork or permission wording.

- `Config/Accounts.xcconfig` holds the app's side: the `XENON_ACCOUNTS` compilation condition, two permission sentences
  and the `Accounts.xcassets` catalog that Release leaves out. `Config/Dev.xcconfig` includes it.
- `Package.swift` sets the same condition for `XenonCore` in Debug.

The launch removes the condition, its `#if` blocks and that file. Where `DEBUG || XENON_DEV` also guards something, such
as the simulated service, it stays.

The released app already has the [associated domain](signing.md#associated-domains), which does nothing without the code.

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

Debug builds and Xenon Dev show Development at the end of the Xenon Sync page. Service changes the three addresses
together, and only while no profile has an account.

- **Production** and **Staging** are the live services. Passkeys and provider pages need the associated domain that
  [Signing](signing.md#associated-domains) describes.
- **Simulated** runs the service inside the app. No network, passkey or real account is used. Its sign-in screens let you
  answer as someone new, as Alex Rivera, whose other device approves requests, or as someone who declines. Alex Rivera's
  address is `alex@example.test`, and the email code is `123456`.
