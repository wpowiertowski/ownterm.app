# Building and distributing OwnTerm

How a build gets from this repository to a device. Three routes, from fastest to most
automatic:

1. [Run from Xcode](#1-run-from-xcode) on a connected device.
2. [Xcode Cloud](#3-xcode-cloud) archives a branch and sends the build to TestFlight.
3. TestFlight installs that build on any device signed in to an internal tester's account.

Identifiers used throughout:

| What | Value |
|---|---|
| Bundle ID | `app.ownterm` |
| Team ID | `6AS496S47T` (in `project.yml`) |
| Xcode project and scheme | `OwnTerm.xcodeproj`, `OwnTerm` |
| Xcode version | 27.2 (also `XCODE_VERSION` in `.github/workflows/ci.yml`) |

## 1. Run from Xcode

```sh
scripts/build-bridge.sh ios     # the Go bridge; needs Go (brew install go)
open OwnTerm.xcodeproj
```

Choose the `OwnTerm` scheme and your device, then Run. Signing is automatic: the first run
registers the App ID `app.ownterm` and the device with the team. The device needs Developer
Mode on (Settings, Privacy & Security).

Rebuild the bridge whenever `Bridge/` changes. Xcode does not do it: the app links
`Bridge/build/OwnTermBridge.xcframework`, which is not committed.

## 2. App Store Connect record

Needed once, before the first TestFlight build.

1. **App ID.** At developer.apple.com, under Certificates, Identifiers & Profiles,
   Identifiers: if running from Xcode has not already created `app.ownterm`, add an App ID
   with that explicit bundle ID. No capabilities are needed yet. iCloud, CloudKit and push
   come with milestone M5.
2. **App record.** At appstoreconnect.apple.com, Apps, New App: platform iOS, a name, the
   primary language, bundle ID `app.ownterm`, and any SKU (for example `ownterm-ios`). The
   name must be free on the App Store; it can be changed until the first release.

Xcode offers to create the app record during Xcode Cloud setup if it does not exist, so
step 2 can also be done from there.

## 3. Xcode Cloud

Xcode Cloud builds the committed project from GitHub, so the app target must be on a
pushed branch first. Workflows are stored in App Store Connect, not in this repository;
this section records how ours is set up.

### What the repository provides

| File | Runs | Does |
|---|---|---|
| `ci_scripts/ci_post_clone.sh` | after the clone | Installs Go with Homebrew, pins it to the `toolchain` line of `Bridge/go.mod`, and builds the bridge xcframework. For an archive it builds the device slice only. Then it lets Xcode run SwiftTerm's build plugin (see below). |
| `ci_scripts/ci_pre_xcodebuild.sh` | before `xcodebuild` | Sets the build number to Xcode Cloud's `CI_BUILD_NUMBER`, so every upload has a new one. |

Both were rehearsed locally in a fresh copy of the repository with the Xcode Cloud
variables set. They have not yet run in Xcode Cloud itself.

### SwiftTerm's build plugin

SwiftTerm, the terminal engine, comes with a build plugin, `SwiftTermBuildInfoPlugin`.
Xcode refuses to run a package's plugin until someone approves it, and a build from the
command line fails with "Validate plug-in" instead of asking. So:

- In Xcode, the first build asks: choose Trust & Enable.
- `xcodebuild` takes `-skipPackagePluginValidation`. CI passes it
  (`.github/actions/ios-app/action.yml`), and an archive made by hand needs it too.
- Xcode Cloud has no flag to pass, so `ci_post_clone.sh` sets the Xcode default that does
  the same. This is the part that has not run yet.

What the plugin does was read in version 1.99.8, the one `Package.resolved` fixes: it
runs `git` in SwiftTerm's own checkout to read its version, and writes two Swift files
into the build directory, one with that version and one with a terminfo table. It does
not use the network and writes nowhere else. The version is fixed with `exact:` in
`Package.swift`; read the plugin again before raising it.

### Creating the workflow

1. Open `OwnTerm.xcodeproj` in Xcode, signed in (Settings, Accounts) with an Apple Account
   that is Admin, App Manager or Account Holder for the team.
2. Report navigator, Cloud tab, Get Started. Select the `OwnTerm` product.
3. Edit the suggested workflow before starting it:
   - **Environment:** Xcode 27.2, the version CI uses.
   - **Start condition:** changes to `main`. To save compute time, restrict it to manual
     starts until builds are needed on every merge.
   - **Action:** Archive, platform iOS, scheme `OwnTerm`, prepared for TestFlight internal
     testing.
   - **Post-action:** TestFlight Internal Testing, with the group from section 4.
4. Grant Xcode Cloud access to the GitHub repository when asked. This installs Apple's
   Xcode Cloud GitHub app on the repository and needs an owner or admin of it.
5. Start the first build from `main`.
6. Xcode writes `OwnTerm.xcodeproj/xcshareddata/xcodecloud/manifest.json`. Commit it.

### If a build fails

| Symptom | Cause |
|---|---|
| `There is no XCFramework found at ... OwnTermBridge.xcframework` | `ci_post_clone.sh` did not run or failed. Its log is the first step of the build. |
| `ci_post_clone.sh` fails in `brew install go` or while Go downloads modules | Network trouble in the build environment. Retry the build. |
| Upload rejected as a duplicate build | `ci_pre_xcodebuild.sh` did not stamp the build number; check its log. |
| Signing error about `app.ownterm` | The App ID or the app record from section 2 is missing, or belongs to another team. |

## 4. TestFlight

1. In App Store Connect, open the app, TestFlight, Internal Testing, and create a group.
   Add yourself. Internal testers must be users of the App Store Connect team (up to
   100). Turn on automatic distribution for the group.
2. Install the TestFlight app on the device and accept the invitation.
3. Each Xcode Cloud archive then appears in TestFlight after Apple finishes processing
   it. A build can be tested for up to 90 days.

### Export compliance

The Go bridge ships its own SSH and, with the Tailscale node, WireGuard. These are
standard algorithms, but the app carries the implementation; it is not the system's.

App Store Connect decides what that requires. Under App Information, App Encryption
Documentation, the questions were answered on 1 January 2027 as follows:

| Question | Answer |
|---|---|
| Which encryption algorithms does the app implement? | Standard encryption algorithms instead of, or in addition to, using or accessing the encryption within Apple's operating system. Not proprietary ones. |
| Will the app be available for distribution in France? | No (docs/ARCHITECTURE.md, assumption A11) |

Apple's result: no documents need to be uploaded, and the Info.plist may say so to avoid
the questions on every submission. `ITSAppUsesNonExemptEncryption` is therefore `false`
in `project.yml`. In practice the key says whether Apple needs documentation, not whether
the app encrypts anything.

Two things follow:

- The value is right only while both answers hold. If the app adds a proprietary
  algorithm, or is to be sold in France, answer the questions again first. France needs
  an approved French encryption declaration, and Apple then issues a code that goes into
  the Info.plist as `ITSEncryptionExportComplianceCode`.
- France must stay unticked when the app's availability is set in App Store Connect.

With the key set to `true` and no code, App Store Connect rejects the upload with
"Invalid Export Compliance Code". That is what the first upload of this app ran into.

The yearly US self-classification report that section 4.8 of the architecture plan
mentions is separate from App Store Connect and is not filed through it.

## Versions

- `MARKETING_VERSION` in `project.yml` is the version users see. Change it by hand, then
  run `scripts/generate-project.sh` and commit the project.
- The build number comes from Xcode Cloud. Local builds are always build 1.
- Build 1 of version 0.1.0 was archived on a Mac and uploaded with `xcodebuild` and an
  App Store Connect API key, before the Xcode Cloud workflow existed. When the workflow
  is created, set its next build number above the last build uploaded this way (in the
  workflow's settings in App Store Connect), or its first upload is rejected as a
  duplicate.
