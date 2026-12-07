---
description:
  Update Glimmer on Mac, iPhone, iPad or Apple TV, or try a beta release.
icon: arrows-rotate
---

# Update Glimmer

On Mac, Glimmer checks for updates through Sparkle. iPhone and iPad update
through the App Store, with optional
[TestFlight](#test-the-apple-tv-or-beta-app) beta builds. The Apple TV app runs
in TestFlight.

1. On Mac, choose Glimmer › Check for Updates…

{% hint style="info" %}

Automatic checks default to daily and wait until streaming ends. Manual checks
run immediately. Turning off automatic checks stays saved.

{% endhint %}

## Homebrew

1. Run:

   ```bash
   brew upgrade --greedy glimmer
   ```

## Try release candidates

For the Mac app:

1. [Download a candidate](https://github.com/Se7enbrc/glimmer/releases).
2. [Verify the download](VERIFY_DOWNLOAD.md).
3. Quit Glimmer after saving your game.
4. Install the candidate.
5. Run before reopening:

   ```bash
   defaults write io.ugfugl.Glimmer GlimmerUpdateChannel -string rc
   ```

{% hint style="info" %}

Enrollment includes future candidates and stable releases. To leave, run this
before reopening Glimmer; it won't downgrade the app:

```bash
defaults write io.ugfugl.Glimmer GlimmerUpdateChannel -string stable
```

{% endhint %}

Send feedback on a candidate to
[glimmer-prerelease@ugfugl.io](mailto:glimmer-prerelease@ugfugl.io).

## Test the Apple TV or beta app

The Apple TV app is in beta on TestFlight. iPhone and iPad install from the App
Store; to try beta builds early, or to test the Apple TV app, email
[glimmer-prerelease@ugfugl.io](mailto:glimmer-prerelease@ugfugl.io) with the
device you'll test on, and you'll get an invitation. You need a PC running
Sunshine, plus iOS 26 or later on iPhone, iPadOS 26 or later on iPad, or tvOS 26
or later on Apple TV.

Next: [read the release notes](https://github.com/Se7enbrc/glimmer/releases).
