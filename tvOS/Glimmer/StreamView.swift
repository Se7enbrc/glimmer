// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: 2026 ugfugl.io

import GlimmerEngine
import SwiftUI

// Full-screen video with a focus-friendly overlay. Menu toggles the overlay; Disconnect and Quit
// end the stream, which onDisappear releases through onDismiss.
struct StreamView: View {
    @State private var model: StreamSessionModel
    @Environment(\.scenePhase) private var scenePhase
    private let onDismiss: () -> Void

    init(launch: StreamLaunch, onDismiss: @escaping () -> Void) {
        _model = State(initialValue: StreamSessionModel(launch: launch))
        self.onDismiss = onDismiss
    }

    var body: some View {
        StreamSurface { surface in
            model.start(surface: surface)
        }
        .ignoresSafeArea()
        .overlay { statusOverlay }
        .overlay { controlOverlay }
        .onExitCommand {
            if model.phase.isEnded {
                onDismiss()
            } else if model.phase != .stopping {
                model.toggleControls()
            }
        }
        .onChange(of: model.shouldDismiss) { _, dismiss in
            if dismiss { onDismiss() }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            model.availabilityChanged(active: phase == .active)
        }
        .onDisappear {
            model.availabilityChanged(active: false)
            onDismiss()
        }
    }

    @ViewBuilder
    private var statusOverlay: some View {
        switch model.phase {
        case .connecting:
            labeledNotice("Connecting to \(model.launch.pcName)…")
        case .reconnecting:
            labeledNotice("Reconnecting to \(model.launch.pcName)…")
        case .stopping:
            labeledNotice(model.quittingGame ? "Quitting \(model.launch.appName)…" : "Disconnecting…")
        case .ended(let message):
            VStack(spacing: 24) {
                Text(message)
                    .font(.title3)
                    .multilineTextAlignment(.center)
                if let code = model.diagnosticCode {
                    Text("Error code: \(code)")
                        .font(.footnote.monospaced())
                        .foregroundStyle(.secondary)
                }
                Button("Close") {
                    onDismiss()
                }
                .font(.title3)
                .buttonBorderShape(.roundedRectangle)
            }
            .padding(40)
            .background(.black.opacity(0.6), in: .rect(cornerRadius: 16))
            .foregroundStyle(.white)
            .focusSection()
        default:
            EmptyView()
        }
    }

    @ViewBuilder
    private var controlOverlay: some View {
        if model.controlsVisible, !model.phase.isEnded, model.phase != .stopping {
            VStack {
                Spacer()
                HStack(spacing: 24) {
                    Button("Resume") {
                        model.resumeInput()
                    }
                    Button("Disconnect") {
                        model.disconnect()
                    }
                    Button("Quit \(model.launch.appName)") {
                        model.quitGame()
                    }
                }
                .font(.title3)
                .buttonBorderShape(.roundedRectangle)
                .padding(40)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.black.opacity(0.35))
            .focusSection()
            .transition(.opacity)
        }
    }

    private func labeledNotice(_ text: String) -> some View {
        VStack(spacing: 16) {
            ProgressView()
            Text(text)
                .font(.title3)
        }
        .padding(40)
        .background(.black.opacity(0.6), in: .rect(cornerRadius: 16))
        .foregroundStyle(.white)
    }
}
