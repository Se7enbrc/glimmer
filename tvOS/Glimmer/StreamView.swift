// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: 2026 ugfugl.io

import GameController
import GlimmerEngine
import SwiftUI
import UIKit

// Full-screen video hosted inside a GCEventViewController so controller buttons (including B)
// go solely to the stream while input is focused instead of synthesizing UIKit Menu/Back presses.
struct StreamView: View {
    @State private var model: StreamSessionModel
    @Environment(\.scenePhase) private var scenePhase
    private let onDismiss: () -> Void

    init(launch: StreamLaunch, onDismiss: @escaping () -> Void) {
        _model = State(initialValue: StreamSessionModel(launch: launch))
        self.onDismiss = onDismiss
    }

    var body: some View {
        StreamViewContainer(model: model, onDismiss: onDismiss)
            .ignoresSafeArea()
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
}

private struct StreamViewContainer: UIViewControllerRepresentable {
    let model: StreamSessionModel
    let onDismiss: () -> Void

    func makeUIViewController(context: Context) -> TVOSStreamViewController {
        TVOSStreamViewController(model: model, onDismiss: onDismiss)
    }

    func updateUIViewController(_ controller: TVOSStreamViewController, context: Context) {
        controller.applyInputFocus(model.inputFocused)
    }
}

@MainActor
final class TVOSStreamViewController: GCEventViewController {
    let model: StreamSessionModel
    let surface = StreamSurfaceView()
    private let overlay: UIHostingController<StreamOverlayView>
    private let onDismiss: () -> Void

    init(model: StreamSessionModel, onDismiss: @escaping () -> Void) {
        self.model = model
        self.onDismiss = onDismiss
        overlay = UIHostingController(rootView: StreamOverlayView(model: model, onDismiss: onDismiss))
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        surface.frame = view.bounds
        surface.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        surface.onWindowAttached = { [weak self] surface in
            self?.model.start(surface: surface)
        }
        view.addSubview(surface)

        addChild(overlay)
        overlay.view.backgroundColor = .clear
        overlay.view.frame = view.bounds
        overlay.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(overlay.view)
        overlay.didMove(toParent: self)

        // Intercept UIKit Menu presses (Siri Remote Back/Menu, or B while the overlay is open)
        // so fullScreenCover never dismisses an active stream.
        let menuTap = UITapGestureRecognizer(target: self, action: #selector(menuPressed))
        menuTap.allowedPressTypes = [NSNumber(value: UIPress.PressType.menu.rawValue)]
        view.addGestureRecognizer(menuTap)

        model.inputCaptureChanged = { [weak self] focused in
            self?.applyInputFocus(focused)
        }
        applyInputFocus(model.inputFocused)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        surface.notifyIfReady()
    }

    func applyInputFocus(_ focused: Bool) {
        controllerUserInteractionEnabled = !focused
    }

    @objc private func menuPressed() {
        handleMenuPress()
    }

    func handleMenuPress() {
        if model.phase.isEnded {
            onDismiss()
        } else if model.phase != .stopping {
            model.toggleControls()
        }
    }
}

private struct StreamOverlayView: View {
    let model: StreamSessionModel
    let onDismiss: () -> Void

    var body: some View {
        Color.clear
            .overlay { statusOverlay }
            .overlay { startNoticeOverlay }
            .overlay { controlOverlay }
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
    private var startNoticeOverlay: some View {
        if let notice = model.startNotice, !model.controlsVisible, model.phase == .streaming {
            VStack {
                HStack(spacing: 12) {
                    Image(systemName: "gamecontroller.fill")
                        .imageScale(.medium)
                        .accessibilityHidden(true)
                    Text(notice)
                        .lineLimit(1)
                }
                .font(.callout.weight(.medium))
                .foregroundStyle(.white)
                .padding(.vertical, 14)
                .padding(.horizontal, 24)
                .background(.black.opacity(0.65), in: .capsule)
                .overlay(Capsule().strokeBorder(.white.opacity(0.16), lineWidth: 1))
                .shadow(color: .black.opacity(0.25), radius: 12, y: 4)
                .padding(.top, 44)
                Spacer()
            }
            .allowsHitTesting(false)
            .transition(.opacity)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(notice)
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
                    if model.controllerConnected {
                        Button("Guide") {
                            model.sendGuide()
                        }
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
