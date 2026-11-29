// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: 2026 ugfugl.io

import SwiftUI

@main
@MainActor
struct GlimmerApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var launcher: LauncherModel

    init() {
        _launcher = State(initialValue: LauncherModel.make())
    }

    var body: some Scene {
        WindowGroup {
            LauncherView(model: launcher)
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            launcher.availabilityChanged(active: phase == .active)
        }
    }
}
