# AGENTS.md

Instructions for coding agents working in `tvOS/`. The root
[AGENTS.md](../AGENTS.md) applies in full; this is the Apple TV part.

## What lives here

The native Apple TV app: tvOS 26, focus-driven SwiftUI launcher. It links the
shared `GlimmerEngine` package (`..`) the way `iOS/` does. Milestone 2A is the
scaffold: discovery, pairing and the launcher. Streaming surface, audio,
controller input and tests land in Milestone 2B.

- `Glimmer/` app sources and resources
- `Config/` xcconfig files, same shape as `iOS/Config/`

Compile check:

```bash
xcodebuild build -project tvOS/Glimmer.xcodeproj -scheme Glimmer-tvOS \
  -configuration Debug -destination 'generic/platform=tvOS Simulator' \
  CODE_SIGNING_ALLOWED=NO
```

## Apple TV rules

- Every control is reachable by focus, from the Siri Remote and gamepad D-pad:
  real `Button`s, `.focusSection()` on scroll columns, visible focus effects.
  Never a tap gesture on a shape.
- 10-foot presentation: larger type, roomy padding, the PC's name on screen.
  Landscape only.
- Apple TV has no data protection, so pairing state is written directly; there
  is no `isProtectedDataAvailable` gate like iOS has.
- Keep it light: nothing animates continuously or repeats.
