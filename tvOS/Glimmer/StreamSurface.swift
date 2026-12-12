// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: 2026 ugfugl.io

import AVFoundation
import GlimmerEngine
import SwiftUI
import UIKit

// The video host for SwiftUI: one AVSampleBufferDisplayLayer on a black, full-bleed view.
struct StreamSurface: UIViewRepresentable {
    let onReady: @MainActor (StreamSurfaceView) -> Void

    func makeUIView(context: Context) -> StreamSurfaceView {
        MainActor.assumeIsolated {
            let view = StreamSurfaceView()
            view.onWindowAttached = onReady
            return view
        }
    }

    func updateUIView(_ uiView: StreamSurfaceView, context: Context) {
        MainActor.assumeIsolated {
            uiView.onWindowAttached = onReady
            uiView.notifyIfReady()
        }
    }
}

@MainActor
final class StreamSurfaceView: UIView {
    private(set) var displayLayer = AVSampleBufferDisplayLayer()
    var onWindowAttached: ((StreamSurfaceView) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true
        configureDisplayLayer()
        isAccessibilityElement = true
        accessibilityLabel = "Video from the PC"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        notifyIfReady()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.frame = bounds
        CATransaction.commit()
        notifyIfReady()
    }

    func notifyIfReady() {
        guard window?.windowScene?.screen != nil else { return }
        onWindowAttached?(self)
    }

    var streamPixels: CGSize {
        guard let screen = window?.windowScene?.screen else { return .zero }
        let native = screen.currentMode?.size ?? screen.nativeBounds.size
        let size = StreamQuality.encodableSize(width: Int(native.width), height: Int(native.height))
        return CGSize(width: size.width, height: size.height)
    }

    func replaceDisplayLayer(attach: (AVSampleBufferDisplayLayer) -> Void) -> AVSampleBufferDisplayLayer {
        displayLayer.removeFromSuperlayer()
        displayLayer = AVSampleBufferDisplayLayer()
        configureDisplayLayer()
        setNeedsLayout()
        attach(displayLayer)
        return displayLayer
    }

    private func configureDisplayLayer() {
        // Apple TV panels match the stream shape; fill the whole window like the iOS app.
        displayLayer.videoGravity = .resizeAspectFill
        displayLayer.frame = bounds
        displayLayer.backgroundColor = UIColor.black.cgColor
        layer.addSublayer(displayLayer)
    }

    var pacerDisplay: PacerDisplay {
        PacerDisplay(makeLink: { [weak self] target, selector in
            guard let screen = self?.window?.windowScene?.screen else { return nil }
            return screen.displayLink(withTarget: target, selector: selector)
        }, screen: { [weak self] in
            guard let screen = self?.window?.windowScene?.screen else {
                return PacerScreen(identity: "detached", maximumHz: 0, minimumHz: nil, scale: 1)
            }
            return PacerScreen(identity: String(describing: ObjectIdentifier(screen)),
                maximumHz: Double(screen.maximumFramesPerSecond), minimumHz: nil, scale: Double(screen.scale))
        }, tickOffMain: { true }, prepareTickThread: {})
    }
}
