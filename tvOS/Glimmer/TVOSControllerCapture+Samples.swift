// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: 2026 ugfugl.io

import GameController
import GlimmerEngine

extension TVOSControllerCapture {
    nonisolated static func sample(_ pad: GCExtendedGamepad) -> ControllerInputSample {
        let buttons = elements(pad).reduce(into: ControllerButtons()) { result, pair in
            if pair.0.isPressed { result.insert(pair.1) }
        }
        return ControllerInputSample(buttons: buttons,
            leftTrigger: pad.leftTrigger.value, rightTrigger: pad.rightTrigger.value,
            leftStickX: pad.leftThumbstick.xAxis.value, leftStickY: pad.leftThumbstick.yAxis.value,
            rightStickX: pad.rightThumbstick.xAxis.value, rightStickY: pad.rightThumbstick.yAxis.value)
    }

    // The Siri Remote has no sticks or triggers; its Menu key carries the start semantics.
    nonisolated static func sample(_ pad: GCMicroGamepad) -> ControllerInputSample {
        var buttons = ControllerButtons()
        if pad.buttonA.isPressed { buttons.insert(.a) }
        if pad.buttonX.isPressed { buttons.insert(.options) }
        if pad.buttonMenu.isPressed { buttons.insert(.menu) }
        if pad.dpad.up.isPressed { buttons.insert(.dpadUp) }
        if pad.dpad.down.isPressed { buttons.insert(.dpadDown) }
        if pad.dpad.left.isPressed { buttons.insert(.dpadLeft) }
        if pad.dpad.right.isPressed { buttons.insert(.dpadRight) }
        return ControllerInputSample(buttons: buttons)
    }

    nonisolated static func descriptor(_ controller: GCController) -> ControllerDescriptor {
        if let pad = controller.extendedGamepad {
            let buttons = elements(pad).reduce(into: ControllerButtons()) { $0.insert($1.1) }
            let profile: ControllerDescriptor.Kind = pad is GCXboxGamepad ? .xbox
                : pad is GCDualSenseGamepad || pad is GCDualShockGamepad ? .playStation : .unknown
            let symbols = [pad.buttonA, pad.buttonB, pad.buttonX, pad.buttonY].map(\.unmappedSfSymbolsName)
            let kind = ControllerDescriptor.Kind.identify(productCategory: controller.productCategory,
                                                          profile: profile, faceSymbols: symbols)
            return ControllerDescriptor(kind: kind, supportedButtons: buttons, capabilities: [.analogTriggers])
        }
        return ControllerDescriptor(kind: .nintendo, supportedButtons: [.a, .menu, .options, .dpadUp, .dpadDown,
                                                                        .dpadLeft, .dpadRight], capabilities: [])
    }

    private nonisolated static func elements(
        _ pad: GCExtendedGamepad
    ) -> [(GCControllerButtonInput, ControllerButtons)] {
        var values: [(GCControllerButtonInput?, ControllerButtons)] = [
            (pad.buttonA, .a), (pad.buttonB, .b), (pad.buttonX, .x), (pad.buttonY, .y),
            (pad.dpad.up, .dpadUp), (pad.dpad.down, .dpadDown),
            (pad.dpad.left, .dpadLeft), (pad.dpad.right, .dpadRight),
            (pad.leftShoulder, .leftShoulder), (pad.rightShoulder, .rightShoulder),
            (pad.leftThumbstickButton, .leftStick), (pad.rightThumbstickButton, .rightStick),
            (pad.buttonMenu, .menu), (pad.buttonOptions, .options), (pad.buttonHome, .home)
        ]
        if let xbox = pad as? GCXboxGamepad { values.append((xbox.buttonShare, .share)) }
        return values.compactMap { button, flag in button.map { ($0, flag) } }
    }
}
