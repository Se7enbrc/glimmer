// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: 2026 ugfugl.io

import Foundation
import GameController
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
            if let gc = attached.controller, shouldDeferGameController(gc) {
                detach(gamepad: gc, restoreDeferred: false)
                deferredGameControllers[id] = gc
            }
        }
        for (id, attached) in Array(attachedHIDControllers)
        where SteamTritonManager.shared.ownsHIDDevice(attached.device.device) {
            detachHID(attached.device, restoreDeferred: false)
            deferredHIDControllers[id] = attached.device
        }
        guard let slot = inputCore.reserveControllerSlot() else {
            Diag.notice("Steam Triton attach refused: all 16 slots occupied (\(device.name))", "Controller")
            // Duplicates were deferred above; restore them (and any other deferred
            // pads) instead of losing them when this Triton could not take a slot.
            // attach/attachHID re-defer if slots are still full or a Triton owns them.
            attachDeferredControllers()
            return
        }
        ControllerHaptics.shared.registerHID(slot: slot)
        publishInputSnapshot()
        _ = ControllerMotion.shared.register(slot: slot, capture: device.motionCapture,
                                             inputEnabled: forwardsControllerEvents)
        _ = ControllerBattery.shared.register(slot: slot, capture: device.batteryCapture)
        let arrival = SteamTritonProtocol.arrival
        attachedTritonControllers[device.id] = AttachedTritonController(slot: slot, device: device, arrival: arrival)
        SteamTritonManager.shared.register(slot: slot, device: device)
        if isReady { sendArrival(slot: slot, arrival) }
        let token = UUID()
        inputCore.registerHID(slot: slot, token: token, disablesMouseMode: true)
        device.setStateHandler { [inputCore] state, timestamp in
            inputCore.receiveHID(slot: slot, token: token, buttons: state.buttons,
                                 analog: state.analog, capturedAt: timestamp,
                                 dualTouchpad: (state.leftPad, state.rightPad))
        }
        if isReady { pushSteamTriton(device) }
    }

    func shouldDeferGameController(_ gamepad: GCController) -> Bool {
        let manager = SteamTritonManager.shared
        guard manager.hasConnectedDevices else { return false }
        if manager.ownsGameController(gamepad) { return true }
        guard let name = gamepad.vendorName else { return false }
        return HIDGamepadManager.shared.devices.values.contains {
            SteamTritonManager.namesMatch(name, $0.name) && manager.ownsHIDDevice($0.device)
        }
    }

    func attachDeferredControllers() {
        let liveControllers = Set(GCController.controllers().map(ObjectIdentifier.init))
        for id in deferredGameControllers.keys where !liveControllers.contains(id) {
            deferredGameControllers.removeValue(forKey: id)
        }
        let livePads = Set(HIDGamepadManager.shared.devices.keys)
        for id in deferredHIDControllers.keys where !livePads.contains(id) {
            deferredHIDControllers.removeValue(forKey: id)
        }
        // A disconnected Triton device can leave both representations alive. Use
        // GameController when it has a live fallback, otherwise use the raw-HID pad.
        let gameControllerIDs = Set(deferredGameControllers.keys)
        for (id, gamepad) in Array(deferredGameControllers) where liveControllers.contains(id) {
            deferredGameControllers.removeValue(forKey: id)
            attach(gamepad: gamepad)
        }
        let hasAttachedGameController = gameControllerIDs.contains { id in
            attachedControllers[id] != nil
        }
        if hasAttachedGameController {
            // A GameController fallback covers only the Triton-owned HID
            // representation of the same physical pad. Non-Triton HID pads
            // deferred for a full slot must stay pending and retry below,
            // not be dropped until a physical replug.
            deferredHIDControllers = deferredHIDControllers.filter {
                !SteamTritonManager.shared.ownsHIDDevice($0.value.device)
            }
        }
        for (id, pad) in Array(deferredHIDControllers) where livePads.contains(id) {
            deferredHIDControllers.removeValue(forKey: id)
            attachHID(pad)
        }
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
        let clicked = state.buttons & (StreamProtocol.STEAM_LEFT_TOUCHPAD_FLAG
            | StreamProtocol.STEAM_RIGHT_TOUCHPAD_FLAG) != 0
        inputCore.forwardDualTouchpad(slot: attached.slot, left: state.leftPad, right: state.rightPad,
                                      clicked: clicked)
    }

    func detachSteamTriton(_ device: SteamTritonDevice, sendFinal: Bool = true) {
        guard let attached = attachedTritonControllers.removeValue(forKey: device.id) else { return }
        streamControls?.controllerRemoved(slot: attached.slot)
        inputCore.releaseControllerTouches(slot: attached.slot)
        inputCore.withLock {
            inputCore.current[attached.slot] = nil
            inputCore.updateChord(slot: attached.slot, held: false, invalidate: true)
            inputCore.unregisterHID(slot: attached.slot)
        }
        resetControllerMouse(slot: attached.slot)
        device.setStateHandler(nil)
        ControllerMotion.shared.unregister(slot: attached.slot)
        ControllerBattery.shared.unregister(slot: attached.slot)
        ControllerHaptics.shared.unregisterHID(slot: attached.slot)
        SteamTritonManager.shared.unregister(slot: attached.slot)
        gamepadMask &= ~(UInt16(1) << attached.slot)
        if quitChordDwellSlot == attached.slot { cancelQuitChordDwell(reason: "Steam Triton detached") }
        if isReady && sendFinal { sendControllerRemoval(slot: attached.slot) }
        if sendFinal { attachDeferredControllers() }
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
