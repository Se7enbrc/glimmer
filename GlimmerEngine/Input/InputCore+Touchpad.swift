// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: 2026 ugfugl.io

import Foundation

/// One tracked finger contact on a controller touchpad.
package struct ControllerTouchpadFinger {
    package init(touchpadIndex: UInt8 = 0) { self.touchpadIndex = touchpadIndex }
    package var touchpadIndex: UInt8
    package var active = false
    package var pointerId: UInt32 = 0
    package var x: Float = 0   // last sent, host-space [0,1]
    package var y: Float = 0
    package var pressure: Float = 0
}

/// Normalized host-space ([0, 1], top-left origin) contact for one trackpad on a dual-touchpad controller.
package struct DualTouchpadContact: Equatable, Sendable {
    package var touching: Bool
    package var x: Float
    package var y: Float
    package var pressure: Float

    package init(touching: Bool = false, x: Float = 0.5, y: Float = 0.5, pressure: Float = 0) {
        self.touching = touching
        self.x = x
        self.y = y
        self.pressure = pressure
    }
}

/// Per-slot touchpad finger state (primary + secondary contact).
package struct ControllerTouchpadState {
    package init() {}
    package var primary = ControllerTouchpadFinger(touchpadIndex: 0)
    package var secondary = ControllerTouchpadFinger(touchpadIndex: 0)
}

extension InputCore {
    package func forwardTouchpad(slot: UInt8, primary: (x: Float, y: Float), secondary: (x: Float, y: Float),
                                 clicked: Bool = false, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.lock(); defer { lock.unlock() }
        guard snapshot.ready, snapshot.focused, snapshot.controllersAnnounced,
              !chordSlots.contains(slot), flushReleases(), flushControllerArrivals() else { return }
        if controllerMouseStates[slot]?.isMouse == true {
            forwardTouchpadMouse(slot: slot, primary: primary, secondary: secondary, clicked: clicked, now: now)
            return
        }
        var state = touchpadStates[slot] ?? ControllerTouchpadState()
        updateFinger(&state.primary, position: primary, slot: slot)
        updateFinger(&state.secondary, position: secondary, slot: slot)
        touchpadStates[slot] = state
    }

    /// Forward independent left (index 0) and right (index 1) trackpad contacts for dual-touchpad controllers.
    package func forwardDualTouchpad(slot: UInt8, left: DualTouchpadContact, right: DualTouchpadContact,
                                     clicked: Bool = false, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.lock(); defer { lock.unlock() }
        forwardDualTouchpadLocked(slot: slot, left: left, right: right, clicked: clicked, now: now)
    }

    package func forwardDualTouchpadLocked(slot: UInt8, left: DualTouchpadContact, right: DualTouchpadContact,
                                           clicked: Bool = false, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard snapshot.ready, snapshot.focused, snapshot.controllersAnnounced,
              !chordSlots.contains(slot), flushReleases(), flushControllerArrivals() else { return }
        if usesTouchpadMouseFallback(slot: slot) {
            controllerMouseStates[slot] = controllerMouseStates[slot] ?? ControllerMouseState()
            forwardDualTouchpadMouse(slot: slot, left: left, right: right, clicked: clicked, now: now)
            return
        }
        if controllerMouseStates[slot]?.isMouse == true {
            forwardDualTouchpadMouse(slot: slot, left: left, right: right, clicked: clicked, now: now)
            return
        }
        var state = touchpadStates[slot] ?? ControllerTouchpadState()
        state.primary.touchpadIndex = 0
        state.secondary.touchpadIndex = 1
        updateContact(&state.primary, contact: left, slot: slot)
        updateContact(&state.secondary, contact: right, slot: slot)
        touchpadStates[slot] = state
    }

    package func usesTouchpadMouseFallback(slot: UInt8) -> Bool {
        hidRegistrations[slot]?.disablesMouseMode == true && backend?.supportsControllerModel != true
    }

    package func releaseControllerTouches(slot: UInt8? = nil) {
        lock.lock(); defer { lock.unlock() }
        for key in Array(touchpadStates.keys) where slot == nil || slot == key {
            guard var state = touchpadStates.removeValue(forKey: key) else { continue }
            endFinger(&state.primary, slot: key)
            endFinger(&state.secondary, slot: key)
        }
    }

    private func updateFinger(_ finger: inout ControllerTouchpadFinger,
                              position: (x: Float, y: Float), slot: UInt8) {
        let (rawX, rawY) = position
        let touching = rawX != 0 || rawY != 0
        // GameController: x ∈ [-1,1] left→right, y ∈ [-1,1] bottom→top.
        // Host touch space: [0,1] with a top-left origin, so flip Y.
        let contact = DualTouchpadContact(touching: touching, x: (rawX + 1) / 2, y: (1 - rawY) / 2,
                                          pressure: touching ? 1.0 : 0)
        updateContact(&finger, contact: contact, slot: slot)
    }

    private func updateContact(_ finger: inout ControllerTouchpadFinger,
                               contact: DualTouchpadContact, slot: UInt8) {
        let nx = min(max(contact.x, 0), 1)
        let ny = min(max(contact.y, 0), 1)
        let pressure = min(max(contact.pressure, 0), 1)

        if contact.touching, !finger.active {
            guard flushReleases() else { return }
            let pointerId = nextTouchPointerId
            let rc = backend?.sendControllerTouch(
                num: slot, eventType: UInt8(StreamProtocol.LI_TOUCH_EVENT_DOWN),
                touchpadIndex: finger.touchpadIndex, pointerId: pointerId,
                x: nx, y: ny, pressure: pressure) ?? -2
            record("LiSendControllerTouchEvent2(down)", rc)
            guard rc == 0 else { return }
            finger.active = true
            finger.pointerId = pointerId
            nextTouchPointerId &+= 1
            if nextTouchPointerId == 0 { nextTouchPointerId = 1 }
            finger.x = nx; finger.y = ny; finger.pressure = pressure
        } else if contact.touching, finger.active {
            guard flushReleases() else { return }
            if nx != finger.x || ny != finger.y || pressure != finger.pressure {
                let rc = backend?.sendControllerTouch(
                    num: slot, eventType: UInt8(StreamProtocol.LI_TOUCH_EVENT_MOVE),
                    touchpadIndex: finger.touchpadIndex, pointerId: finger.pointerId,
                    x: nx, y: ny, pressure: pressure) ?? -2
                record("LiSendControllerTouchEvent2(move)", rc)
                if rc == 0 { finger.x = nx; finger.y = ny; finger.pressure = pressure }
            }
        } else if !contact.touching, finger.active {
            endFinger(&finger, slot: slot)
        }
    }

    private func endFinger(_ finger: inout ControllerTouchpadFinger, slot: UInt8) {
        guard finger.active else { return }
        pendingTouchReleases.append((slot, finger))
        finger.active = false
        _ = flushTouchReleases()
    }

    package func flushTouchReleases() -> Bool {
        guard snapshot.ready else { return pendingTouchReleases.isEmpty }
        while let release = pendingTouchReleases.first {
            let finger = release.finger
            let result = backend?.sendControllerTouch(
                num: release.slot, eventType: UInt8(StreamProtocol.LI_TOUCH_EVENT_UP),
                touchpadIndex: finger.touchpadIndex, pointerId: finger.pointerId,
                x: finger.x, y: finger.y, pressure: 0) ?? -2
            record("LiSendControllerTouchEvent2(up)", result)
            guard result == 0 else { return false }
            pendingTouchReleases.removeFirst()
        }
        return true
    }
}
