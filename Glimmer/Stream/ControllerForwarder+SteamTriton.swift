// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: 2026 ugfugl.io

import Foundation
import GlimmerEngine

extension InputForwarder {
    struct AttachedTritonController {
        let slot: UInt8
        let device: SteamTritonDevice
        let arrival: ControllerArrival
    }

    func setupSteamTriton() {
        let manager = SteamTritonManager.shared
        manager.onAttach = { [weak self] device in self?.attachSteamTriton(device) }
        manager.onDetach = { [weak self] device in self?.detachSteamTriton(device) }
        manager.retain()
        for device in manager.devices.values where device.isConnected {
            attachSteamTriton(device)
        }
    }

    func attachSteamTriton(_ device: SteamTritonDevice) {
        guard attachedTritonControllers[device.id] == nil else { return }
        // If GameController already attached a duplicate Steam Controller slot, retire it first.
        for (id, attached) in Array(attachedControllers) {
            if let gc = attached.controller, SteamTritonManager.shared.ownsGameController(gc) {
                detach(gamepad: gc)
                _ = id
            }
        }
        guard let slot = inputCore.reserveControllerSlot() else {
            Diag.notice("Steam Triton attach refused: all 16 slots occupied (\(device.name))", "Controller")
            return
        }
        publishInputSnapshot()
        _ = ControllerMotion.shared.register(slot: slot, capture: device.motionCapture,
                                             inputEnabled: forwardsControllerEvents)
        _ = ControllerBattery.shared.register(slot: slot, capture: device.batteryCapture)
        let arrival = SteamTritonProtocol.arrival
        attachedTritonControllers[device.id] = AttachedTritonController(slot: slot, device: device, arrival: arrival)
        if isReady { sendArrival(slot: slot, arrival) }
        let token = UUID()
        inputCore.withLock { inputCore.hidRegistrations[slot] = token }
        device.setStateHandler { [inputCore] state, timestamp in
            inputCore.receiveHID(slot: slot, token: token, buttons: state.buttons,
                                 analog: state.analog, capturedAt: timestamp)
            inputCore.forwardDualTouchpad(slot: slot, left: state.leftPad, right: state.rightPad)
        }
        SteamTritonManager.shared.register(slot: slot, device: device)
        if isReady { pushSteamTriton(device) }
    }

    func pushSteamTriton(_ device: SteamTritonDevice) {
        guard forwardsControllerEvents,
              let attached = attachedTritonControllers[device.id],
              let state = device.state else { return }
        publishInputSnapshot()
        let result = inputCore.receive(slot: attached.slot, buttons: state.buttons, analog: state.analog)
        if result == .chord {
            armQuitChordDwell(slot: attached.slot) { [weak device] in
                device?.state.map { ($0.buttons, $0.analog) }
            }
        }
        inputCore.forwardDualTouchpad(slot: attached.slot, left: state.leftPad, right: state.rightPad)
    }

    func detachSteamTriton(_ device: SteamTritonDevice, sendFinal: Bool = true) {
        guard let attached = attachedTritonControllers.removeValue(forKey: device.id) else { return }
        streamControls?.controllerRemoved(slot: attached.slot)
        inputCore.releaseControllerTouches(slot: attached.slot)
        inputCore.withLock {
            inputCore.hidRegistrations[attached.slot] = nil
            inputCore.current[attached.slot] = nil
            inputCore.updateChord(slot: attached.slot, held: false, invalidate: true)
        }
        device.setStateHandler(nil)
        ControllerMotion.shared.unregister(slot: attached.slot)
        ControllerBattery.shared.unregister(slot: attached.slot)
        SteamTritonManager.shared.unregister(slot: attached.slot)
        gamepadMask &= ~(UInt16(1) << attached.slot)
        if quitChordDwellSlot == attached.slot { cancelQuitChordDwell(reason: "Steam Triton detached") }
        if isReady && sendFinal { sendControllerRemoval(slot: attached.slot) }
    }

    func releaseSteamTriton() {
        for state in Array(attachedTritonControllers.values) {
            detachSteamTriton(state.device, sendFinal: false)
        }
        let manager = SteamTritonManager.shared
        manager.onAttach = nil
        manager.onDetach = nil
        manager.release()
    }
}
