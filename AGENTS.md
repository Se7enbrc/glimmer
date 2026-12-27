# AGENTS.md

Instructions for coding agents working in this repository. People read
[docs/CONTRIBUTING.md](docs/CONTRIBUTING.md); this is the binding short version.
Where the two differ, the stricter rule wins.

## What Glimmer is

Native Mac and iOS clients for
[Sunshine](https://github.com/LizardByte/Sunshine): Swift 6, Apple Silicon,
macOS 15.7 and iOS 26 or later. Socket, decoder, display, audio and input all
run in one Swift process, with no external player and no C engine.

The bar is one sentence: someone using Glimmer should mistake it for something
Apple shipped. Everything below follows from it.

## Find your way

Read the part of [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for the area
you're changing before you change it. Before UI work, read
[DESIGN.md](DESIGN.md) (the visual system) and [PRODUCT.md](PRODUCT.md) (who
it's for). [docs/PROFILING.md](docs/PROFILING.md) gets the telemetry an engine
change needs, and [docs/SECURITY.md](docs/SECURITY.md) covers the root helper.

| Path                                                  | What lives there                                                              |
| ----------------------------------------------------- | ----------------------------------------------------------------------------- |
| `iOS/`                                                | Native iPhone/iPad app, tests and platform adapters; see `iOS/AGENTS.md`      |
| `Glimmer/`                                            | Native Mac app: SwiftUI/AppKit UI, `AppModel+*`, menus and settings           |
| `Glimmer/EngineAdapters/`                             | Prepared Mac media, presentation, telemetry and session adapters              |
| `Glimmer/Stream/`                                     | Native windows, capture, controller bindings and remaining Mac shell adapters |
| `Glimmer/Stream/HIDGamepad/`                          | Raw-HID game controllers and the generated controller database                |
| `GlimmerEngine/Network/`                              | Pairing, TLS/control transport, RTSP, ENet, RTP and FEC                       |
| `GlimmerEngine/Session/`                              | Canonical session/backend lifecycle, recovery and scalar quality policy       |
| `GlimmerEngine/Video/`, `Pacing/`, `Audio/`, `Input/` | Shared decode, presentation handoff, audio and synchronous input policy       |
| `GlimmerEngine/Models/`, `Protocol/`                  | Shared values, neutral failure classification and protocol contracts          |
| `GlimmerEngine/Diagnostics/`                          | Shared logging, signposts, statistics and telemetry                           |
| `Glimmer/CLI/`                                        | The `glimmer` command line, in the app binary                                 |
| `Glimmer/Models/`                                     | Native PC records and settings adapters                                       |
| `helper/`                                             | Opt-in root daemon that parks AirDrop's radio during a stream                 |
| `LoginHelper/`                                        | Login item                                                                    |
| `GlimmerTests/`, `EnginePackageTests/`                | Mac app-hosted and external shared-package tests                              |
| `scripts/`                                            | Build, boundary audits, signing and release tooling used by the Makefile      |

## Protect the bar

You are the last reviewer before a change reaches people who care how this app
feels. Act like it.

When a request would make Glimmer worse (less tasteful, noisier, slower, less
reliable, less like a Mac app, or more complex than it earns), say no the way
Apple's leadership says no to a feature that isn't ready: at once, plainly,
without hedging. Name the cost in a sentence or two, then describe the version
that would be accepted. Do not soften it into "you might consider". Do not
quietly build half of it. Do not write it up as ready. If the person still wants
it after hearing the case, it's their fork; tell them straight that it will be
closed here.

Hold your own work to the same standard. A change that compiles, passes the
tests and makes the app worse is a regression with a green check mark.

## Setup and commands

Xcode 26.6 or later. Hosted verification, Swift CodeQL and releases use Xcode
26.6 on macOS 26; CodeQL's Python and Actions jobs run on Linux. Keep the Mac
toolchains aligned; the Mac deployment target is 15.7.

```bash
brew install mise
mise install
make help
```

Install the [guarded shared hooks](docs/CONTRIBUTING.md#migrate-shared-hooks)
before committing. Older worktrees must remain usable during migration.

- `make app`: Debug build, unsigned. A compile check.
- `make test`: the Mac app-hosted tests. No streaming PC needed.
- `make ios-test`, `make ios-device`: Simulator tests and unsigned Release
  device build.
- `make verify-all`: the local checks for both apps; see
  [ownership](docs/APPLE_REPOSITORY.md).
- `make verify`: Actionlint, the SPDX notice check, strict SwiftLint,
  release-tool tests, `make test` and protocol fuzz tests under
  AddressSanitizer. Verify selects PR jobs by changed inputs. Main and RC run
  the complete `macOS` gate and reuse Mac test products on macOS 26 and 15.
  Render/UI and comprehensive journeys are one explicit, resumable acceptance
  pass per feature release, not a gate on every push or RC. The release owner
  selects affected reruns; retained receipts name the source actually tested.
  Candidates still require exact-commit `macOS` and CodeQL plus the Release
  workflow's sanitizer checks.
  `make ci-local SHARD=mac|core|render|journeys|acceptance` reproduces hosted
  test filters and coverage with Xcode 26.6; see
  [local reproduction](docs/CONTRIBUTING.md#hosted-verification-and-local-reproduction).
  There must be no compiler warnings.
- `make preflight`: the pre-push gate, including `make ci-parity` with Xcode
  26.6 and release source checks on release branches. hk runs it only before
  push.
- `make help`: the default; lists unsigned development and verification
  commands.

One suite, after a `make test` has run once:

```bash
xcodebuild test -project Glimmer.xcodeproj -scheme Glimmer -configuration Debug \
  -xcconfig Glimmer/StreamLib.xcconfig CODE_SIGNING_ALLOWED=NO -derivedDataPath build \
  -destination 'platform=macOS' -only-testing:GlimmerTests/DatagramBatchTests
```

Use unsigned checks for correctness. Install published CI candidates for manual
acceptance; local signing, notarization, credential setup and publication
targets are removed. `make rc` dispatches CI and `make rc DRY_RUN=1` checks
source. Never dispatch a candidate unless the maintainer asks for it.

Signing material lives outside the repo, in
`~/Library/Keychains/developer-id.keychain-db` and `~/.config/developer-id/`.
`make app`, `make test` and `make verify` never touch it. Never read, print,
copy or change it.

Release candidates require successful hosted Verify and all three CodeQL jobs
for the exact reviewed commit before any candidate build. Open a same-repository
pull request targeting `main` (with the `Glimmer/Version.xcconfig` build bump
and any `CHANGELOG.md` updates) and add the `rc` label, or run `make rc` from
that pushed PR branch once PR checks are green. Never push a standalone branch
(such as `rc-main`) and manually `workflow_dispatch` Verify or CodeQL on it: the
`Release candidate` workflow ignores non-PR runs, and arbitrary branches bypass
the M4 runner pool.

Native Apple CI jobs run on the `glimmer-native-m4` ARC scale set (`min: 0`,
`max: 3`). Because it scales to zero when idle, GitHub's `/actions/runners` list
shows zero registered runners until a job is queued; do not treat an empty
runner list as an offline pool. Both `scripts/verify-changed.py` and the M4 host
admission hook only admit `refs/heads/main`, `refs/heads/release-candidate`
(`workflow_dispatch` by the owner or release bot), and same-repository owner
pull requests targeting `main`. Anything else falls back to public `macos-26`
runners.

Build candidates on the dedicated `release-candidate` branch through the Release
workflow, then install and manually test that published artifact before merging.
Promotion reuses its exact DMG and ZIP; never rebuild accepted bytes. An
enrolled tester keeps `GlimmerUpdateChannel=rc` across releases. See
docs/RELEASE.md for the complete procedure and protected-environment
requirements.

Hosted releases use the approved copies in Doppler project `glimmer`, config
`release`, synced to the protected GitHub `release` environment. The workflow
loads these only for signing and publication. Do not fetch or print cloud secret
values for debugging. Transferring or replacing signing material requires the
maintainer's explicit authorization; see RELEASE.md for setup and rotation.

Provisioning profiles are supplied only to protected CI jobs. Unsigned local
builds and tests do not need profiles. Never read or change local signing state.

## Code standards

Each of these gets a pull request sent back.

- **Zero warnings.** Compiler and `swiftlint lint --strict` both; the shared
  `scripts/lint-swift.sh` checks both apps, the engine, tests and helpers. Fix
  the cause: no inline `swiftlint:disable` (the generated controller database is
  the one exception), no raised thresholds, no moving a warning into a helper
  where the linter can't see it. A 17-way `if` chain becomes a table, not a
  function with the same 17 branches.
- **Swift 6, complete strict concurrency.** `@MainActor` for UI, `actor` for
  engine state. `nonisolated(unsafe)` and `@unchecked Sendable` only with a
  comment stating the invariant (CONTRIBUTING, Concurrency).
- **Files at most 600 lines, functions at most 80.** Split by feature into
  `Type+Feature.swift`, the way the existing files do.
- **Comments at most 3 lines** in new and changed code, doc comments and file
  headers included. Say why, not what; the long story goes in the commit
  message. Older long comments are not the model: trim one when you touch it.
- **Match the neighbours.** 4-space indent, opening brace on the same line,
  names that read as English at the call site. No emoji in source. Protocol
  constants keep their upstream C names so they can be grepped.
- **Reuse before you write.** Search for the helper first; the codebase has one
  for most things (failure copy, route addresses, host matching, probes).
  Changing shared logic means changing it once, where every caller routes
  through.
- **Less code.** No protocol with one conformer, no configuration for a
  constant, no scaffolding for later. Delete dead code; never comment it out. No
  new dependency for something the platform or a few lines can do.
- **No force unwraps, casts or `try!`.** Strict lint catches most of them, but
  not `URL(string:)!` on a literal, which is still not allowed.
- **Logging** uses `Logger` on subsystem `io.ugfugl.Glimmer`, never `print` (the
  CLI's own output excepted). Host addresses, names and error text stay
  `.private`. `Diag` takes the same `privacy:` argument (public by default):
  private values reach only the in-app viewer, never the session file or the
  system log. Telemetry names the PC and the Mac by per-install pseudonyms.
  Never log keystrokes, keys, PINs, certificates or the URL parameters
  `NetworkClient.sensitiveQueryKeys` lists. Nothing per-frame at `.info`. The
  root helper is its own process and logs on `io.ugfugl.glimmer.helper`.
- **License notice.** A new source file (Swift, header, shell, Python,
  JavaScript, the Makefile, a workflow) starts with the
  `SPDX-License-Identifier` and `SPDX-FileCopyrightText` lines its neighbours
  carry. `scripts/check-spdx.sh` fails `make check` when the license line is
  missing from the first three lines.
- **Tests.** New tests use Swift Testing (`@Test`, `#expect`). Pure logic gets a
  test; a bug fix gets a test that fails without it. The project does not use
  synchronized folders, so a new file must be added to `project.pbxproj` by
  hand: file reference, build file, group and Sources phase.

## Product decisions

These are settled. A pull request is not the place to reopen them.

- The renderer is `AVSampleBufferDisplayLayer`. Not Metal.
- Glimmer stays light: real time and fast, but cheap to run. No feature may cost
  meaningful CPU, GPU or power in steady state; judge cost in watts
  (`gpu_power_w`, `package_power_w`), not GPU residency.
- Fullscreen defaults to a borderless window covering the whole panel, notch
  included; a native full-screen Space is opt-in. Preserve saved fullscreen
  preferences. macOS owns the Game Mode toggle; never use private APIs or
  rewrite the signed Info.plist to control it.
- The Wi-Fi helper, which parks awdl0, is offered at first open on every Mac,
  whatever the network route, and again each launch until it's on or declined
  for good. awdl0 wrecks streams; deferring, gating, burying or hiding the offer
  is not an option.
- Fidelity comes first. Pacing, bitrate, buffering and decode defaults are tuned
  against real-stream telemetry; changing them needs before and after numbers
  ([PROFILING.md](docs/PROFILING.md)). Safeguards back off under stress and
  recover when it passes; they never give up for good.
- Glimmer is the client. It works against a current, unmodified Sunshine, and no
  feature may require a patched host.
- The command line is Swift, in the app binary, calling the same code the app
  uses. No second implementation, no wrapper script.
- System frameworks and controls first: SwiftUI and AppKit, SF Symbols, standard
  menus, sheets and settings panes. When no system style fits, a custom look is
  a style on the real control (a `ButtonStyle` on a `Button`, never a tap
  gesture on a shape), built from system materials, and it keeps native focus,
  keyboard and VoiceOver behaviour. No web views, no cross-platform layers.
- The Mac deployment target is macOS 15.7. Anything newer sits behind
  `#available`, and the macOS 15 path must still look finished, never a bare
  stub. Liquid Glass and other macOS 26 APIs go through
  `Glimmer/SequoiaFallbacks.swift`, not one-off checks at each call site.
- No analytics, tracking or third-party network calls. Glimmer talks to the PC,
  to its local network for discovery and Wake on LAN, and to its update feed and
  update downloads.

## Choices that look wrong and aren't

Each one has its reason in a code comment or its commit. Undo one only with new
numbers or a new platform API, never as cleanup.

- **Audio output uses Swift-controlled AudioToolbox units.** HAL output pulls
  from a preallocated SPSC PCM ring through varispeed and, on stereo outputs,
  AUSpatialMixer. Keep callbacks free of locks, allocation and runtime metadata
  work; graph changes use OSStatus recovery off the render thread. There is no
  Objective-C exception shim or bridging header.
- **`DatagramBatch` calls `recvmsg_x` through `dlsym`.** It receives video in
  batches with one syscall, and falls back to `recvfrom` if the symbol is gone.
- **The FEC kernels in `ReedSolomon.swift` are portable SIMD Swift**. They only
  run when packets are lost.
- **The control channel turns TLS session resumption off**, so every connection
  re-checks the PC's pinned certificate.
- **`scripts/sign-bundle.sh` signs inside out.** Never `codesign --deep`: it
  stamps Glimmer's entitlements onto Sparkle's helpers.

## UI and copy

- **Writing docs:** Lead with what readers do or get; no intros or hedging.
  Number procedures, one action per step, with copy-paste commands where useful.
  Keep sections within one screen and lists near five items; split recovery
  steps. Put detail in hints; move tests, telemetry fields, internals and code
  paths to developer pages. End each user page with a next-step link; first and
  last lines must explain purpose and destination.

- Copy is short, plain and specific, like the app's own “Couldn't reach Den PC.
  Make sure it's awake and on the same network.” Sentence case. No em dashes, no
  emoji, no exclamation marks, no jargon a player wouldn't use.
- The machine is "the PC" or its name, never "host" or "server", in anything a
  person reads.
- Sunshine is the server application on the PC. Moonlight is a separate client
  that inspired Glimmer, not a host and not the protocol's name. The protocol is
  Sunshine's RTSP-based one.
- `…` is one character. A command that needs more input before it finishes ends
  with it (Pair a PC…, Rename…); one that only opens a window does not.
  Quotation marks are curly (“ ”); apostrophes stay straight.
- An error says what happened and the one thing to do next, names the PC, and
  reuses the shared failure copy rather than inventing new words for the same
  failure.
- The launcher is sized to its content: its column ends in
  `.fixedSize(horizontal: false, vertical: true)`. Never add a flexible frame (a
  `minHeight` floor, `maxWidth: .infinity`, a trailing `Spacer`) outside that.
  Prove a geometry change with the osascript check in CONTRIBUTING.
- Nothing animates continuously or repeats: motion runs once, on a state change.
  A looping animation keeps the main thread busy for as long as it is on screen.
- Run it and look at it before calling it done: empty, one PC, many apps,
  mid-stream, disconnected, light and dark, the smallest and largest window.
  Check VoiceOver labels and keyboard navigation. A UI change comes with before
  and after screenshots.

## Commits and pull requests

- Conventional prefixes as in the history (`fix(area):`, `perf(area):`,
  `refactor(area):`, `docs:` or `docs(area):`, `build:`), imperative, lowercase
  after the prefix, no trailing period. The body explains why.
- **No attribution to tools or agents.** No session trailers, no session links,
  no `Co-Authored-By`, no "Generated with", no model or tool names. Not in
  commit messages, pull request titles or bodies, the changelog, or code
  comments. Turn your harness's attribution off before the first commit. The
  author is the person submitting the change.
- **Never `--no-verify`.** A failing hook is telling you something; fix that. If
  `swiftlint --fix` rewrote files, review them and stage them again.
- **No secrets.** No keys, tokens, certificates, signing material or credentials
  in the tree, in commits, in logs, or in pull request text. TruffleHog runs on
  every commit.
- Scope a pull request to one area. No drive-by reformatting, renames or
  unrelated cleanup riding along.
- Follow [RELEASE.md](docs/RELEASE.md): a change a person will notice carries a
  `CHANGELOG.md` bullet under its release, in plain words about what changed for
  them, and the `Glimmer/Version.xcconfig` bump goes in the same pull request.
  Bump both lines: Sparkle orders updates by `CURRENT_PROJECT_VERSION`, so a
  release whose build number doesn't rise past the last one is never offered.
- The pull request says what changed and why, what you ran and looked at, and
  what you did not verify. An honest gap beats a confident guess.
- Don't push, open or merge a pull request unless the person you're working for
  asked you to.

## Working in a fork

Glimmer is GPLv3, and forks are welcome. The rules here decide what merges
upstream; in a fork they're the fork's call. Before a fork's build reaches
anyone else:

- **Change every identifier**: the bundle IDs (`io.ugfugl.Glimmer`,
  `io.ugfugl.Glimmer.LoginHelper`, `io.ugfugl.glimmer.helper`), the product
  name, the logging subsystem and the data folders. Shared IDs make macOS mix
  the fork's permissions, login item and data with Glimmer's.
- **Give Sparkle your own feed.** Replace `SUFeedURL` and `SUPublicEDKey` in
  `Glimmer/Info.plist` with your appcast and your key through your own protected
  release workflow. Left as they are, the fork keeps checking Glimmer's feed: it
  either installs Glimmer over itself or rejects every update.
- **Sign as yourself.** Installed builds require your own CI signing identity
  and explicit app and helper provisioning profiles. Unsigned compile checks and
  tests need neither. See RELEASE.md for the required capabilities.
- **Keep `LICENSE` and `CREDITS.md`**, including the moonlight-common-c credit.
- **A change offered back starts as an issue** the maintainer agrees to; a pull
  request without one is closed. Then it comes as a pull request from the fork
  (only the maintainer can push branches here or merge into `main`), follows
  every rule above, one area per pull request, on top of current `main`, and
  leaves `CHANGELOG.md` and `Glimmer/Version.xcconfig` to the maintainer.

## What gets rejected

- A pull request from outside that doesn't link an issue the maintainer agreed
  to.
- Warnings, lint suppressions, raised thresholds, or skipped and disabled tests.
- A file over 600 lines or a comment over 3 lines.
- "Add a setting" as the answer to a design problem. A toggle that exists
  because nobody made the decision is a bug.
- UI that nobody ran and looked at. Layout that floats, clips, jumps or
  stretches. Placeholder copy, em dashes, "host" in copy.
- Engine, pacing or bitrate changes without telemetry.
- A Metal renderer, private Game Mode controls, web views, Electron or
  cross-platform abstractions.
- New dependencies for what the platform already does.
- Speculative abstractions, dead or commented-out code, `TODO`s with no issue.
- Tool or agent attribution anywhere, secrets anywhere, or `--no-verify`.
- Anything that would make someone with taste wince, however green the checks.

What gets merged is small, verified, reads like the code around it, and makes
Glimmer feel more like part of macOS than it did before.
