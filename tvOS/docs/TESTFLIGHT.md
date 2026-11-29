# Test Glimmer for Apple TV through TestFlight

Build an Apple TV beta eligible for internal and external testing from an exact
reviewed commit using CI. The Mac and iPhone/iPad release paths are separate.
The tooling is shared: the tvOS workflows drive the same
`scripts/ios-testflight.py` with `TESTFLIGHT_PLATFORM=tvos`.

## First-time setup

Complete these steps once with the maintainer. Never paste private keys,
certificates, passwords or provisioning profiles into an issue or chat.

1. Create a tvOS app record in App Store Connect for `io.ugfugl.Glimmer.tvos`.
   Use that exact identifier; it is distinct from `io.ugfugl.Glimmer.iOS` and
   needs its own app record. App Store display name: **Glimmer: Game
   Streaming**. Suggested primary language: **English (U.S.)**; suggested SKU:
   **glimmer-tvos**.
2. Prepare an Apple Distribution certificate (the same distribution certificate
   as iOS may be reused) and a tvOS App Store distribution provisioning profile
   for `io.ugfugl.Glimmer.tvos`. iOS profiles do not cover tvOS app identifiers.
   Development and Mac Developer ID credentials do not serve this purpose.
3. Authorize App Store Connect API access for uploading this app. An existing
   approved API key may be reused if its permissions cover the tvOS app. Confirm
   agreements and access are current.
4. Configure the protected GitHub `tvos-testflight` environment with a
   maintainer reviewer and deployments restricted to `main`. Keep its signing
   and upload values in environment secrets, using the existing approved
   secret-management process. Never expose them as repository variables.
5. Create an **Internal** TestFlight group with **Enable automatic
   distribution** selected. Review the app's encryption declaration before the
   first upload. It must match the shipped pairing and transport implementation,
   as audited for iOS in [iOS/docs/TESTFLIGHT.md](../../iOS/docs/TESTFLIGHT.md).

### Protected environment values

Sync only these tvOS credentials into `tvos-testflight`. The upload API key pair
may be the same approved key as iOS when its permissions cover both apps. Keep
values out of command output and build artifacts.

| Secret                           | Contents                                                     |
| -------------------------------- | ------------------------------------------------------------ |
| `TVOS_TEAM_ID`                   | Approved Apple development team identifier                   |
| `TVOS_DISTRIBUTION_P12_BASE64`   | Base64 Apple Distribution certificate and private key export |
| `TVOS_DISTRIBUTION_P12_PASSWORD` | Password protecting that export                              |
| `TVOS_APP_STORE_PROFILE_BASE64`  | Base64 tvOS App Store distribution provisioning profile      |
| `ASC_KEY_BASE64`                 | Base64 App Store Connect API private key (`.p8`)             |
| `ASC_KEY_ID`                     | Identifier of that API key                                   |
| `ASC_ISSUER_ID`                  | Issuer identifier for the API key                            |

Environment approval must remain enabled for every upload. Provisioning and
credential creation are maintainer actions; the workflow never registers a
device or repairs account signing state.

## App Icon and Top Shelf before the first upload

The Apple TV App Icon is a layered imagestack in
`tvOS/Glimmer/Assets.xcassets/App Icon & Top Shelf Image.brandassets`: the
400x240 px Small (400x240 @1x, 800x480 @2x) and the 1280x768 px Large App Store
icon, each with a Front layer (the eclipse mark on transparency) over a Back
layer (the purple-to-black gradient). These assets are populated; keep the
layers full-bleed and the icon shapeless, tvOS applies the parallax and shape
itself.

Top Shelf art is optional for TestFlight uploads and is populated: the 1920x720
px (1920x720 @1x, 3840x1440 @2x) and wide 2320x720 px (2320x720 @1x, 4640x1440
@2x) imagesets. Replace the artwork only when a purposeful launch-screen design
exists; a stretched placeholder is not an upgrade.

Run `make tvos-app` and look at the icon in the Simulator before uploading.

## Prepare each build

1. Land reviewed release tooling on `main` before using it. The protected phase
   uses trusted tooling from `main`; app source comes from the reviewed
   candidate commit.
2. Require successful Verify and all three CodeQL analyses for the exact source
   commit, with no unresolved CodeQL alerts. Use the complete 40-character SHA.
3. Use the shared CalVer from `Glimmer/Version.xcconfig` and choose an unused,
   increasing Apple build number for the tvOS app. Build numbers are per app
   record; check App Store Connect before dispatching. A retry after Apple
   accepts an upload must not reuse that number.
4. Dispatch **tvOS TestFlight Build** on the candidate branch whose HEAD is that
   exact SHA, with the version, build number and `flavour` (`beta` or
   `production`). The builder rejects `main` and the repository's default
   branch, and archives `tvOS/Glimmer.xcodeproj` for `generic/platform=tvOS`
   without credentials.
5. After that build succeeds, dispatch **tvOS TestFlight** from `main`. Provide
   the same source SHA, version, build number and flavour, plus the successful
   build's run ID as `archive_run_id`. Review the run's source identity and
   verification evidence before approving the protected job.
6. After Apple processes the upload, confirm automatic availability in
   **Internal** and enter a short **What to Test** description. Only a
   production archive is eligible as App Store submission source.

Every export sets `testFlightInternalTestingOnly = false`, so builds are
eligible for external groups and Beta App Review. The signed receipt, identity
checks, digests, attestation and two-gate credentials model match
[iOS/docs/TESTFLIGHT.md](../../iOS/docs/TESTFLIGHT.md).

## What CI must preserve

The candidate-branch workflow builds a Release archive for
`generic/platform=tvOS` without signing credentials, sealing the archive,
matching dSYMs and the `GlimmerBuildFlavour` identity. The main workflow never
checks out candidate code; it validates the run, workflow, source, producing
attempt, artifact digest, manifest, compiled flavour and bundle identity
(`io.ugfugl.Glimmer.tvos`, platform `AppleTVOS`, executable `Glimmer-tvOS`)
before signing, exporting and uploading the existing bytes. Local unsigned
archives prove packaging and symbol matching only; the first authorized CI run
establishes Apple Distribution signing and processing.
