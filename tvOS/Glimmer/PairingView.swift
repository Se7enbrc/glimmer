// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: 2026 ugfugl.io

import SwiftUI

@MainActor
struct PairingView: View {
    let prompt: LauncherModel.PairingPrompt
    let cancel: () -> Void

    var body: some View {
        VStack(spacing: 20) {
            Text("Enter this PIN in Sunshine on \(prompt.name).")
                .font(.title2)
                .multilineTextAlignment(.center)
            Text(prompt.pin)
                .font(.system(size: 72, weight: .semibold).monospacedDigit())
                .accessibilityLabel("Pairing PIN")
                .accessibilityValue(prompt.pin.map(String.init).joined(separator: " "))
            ProgressView("Waiting for the PC…")
            Button("Cancel", role: .cancel, action: cancel)
                .buttonBorderShape(.roundedRectangle)
                .padding(.top, 8)
        }
        .padding(56)
        .background(.thinMaterial, in: .rect(cornerRadius: 28))
        .padding(96)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black.opacity(0.55))
    }
}
