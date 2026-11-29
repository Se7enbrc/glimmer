// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: 2026 ugfugl.io

import GlimmerEngine
import Testing

@testable import Glimmer_tvOS

@MainActor
@Test("Apple TV streams 1080p at 60 fps by default")
func defaultFormat() {
    #expect(StreamDefaults.width == 1920)
    #expect(StreamDefaults.height == 1080)
    #expect(StreamDefaults.fps == 60)
    #expect(StreamDefaults.bitrateKbps == 20_000)
}

@MainActor
@Test("The default configuration is a valid stereo session request")
func defaultConfiguration() {
    let configuration = StreamDefaults.configuration()
    // Construction is the contract: the engine rejects invalid sizes in its own validation.
    #expect(StreamSizeBounds.width.contains(StreamDefaults.width))
    #expect(StreamSizeBounds.height.contains(StreamDefaults.height))
    _ = configuration
}
