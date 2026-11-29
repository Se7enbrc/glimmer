// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: 2026 ugfugl.io

import GlimmerEngine

// Apple TV streams one honest mode: 1080p60 SDR stereo at the shared bitrate.
@MainActor
enum StreamDefaults {
    static let width = 1920
    static let height = 1080
    static let fps = 60
    static let bitrateKbps = 20_000

    static func configuration() -> StreamConnection.Configuration {
        StreamConnection.Configuration(width: width, height: height, fps: fps, bitrateKbps: bitrateKbps,
                                       videoFormats: .hardwareSupported, audio: .stereo)
    }
}
