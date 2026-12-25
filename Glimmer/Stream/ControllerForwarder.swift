// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: 2026 ugfugl.io

//
//  ControllerForwarder.swift
//
//  GameController framework integration: wireless discovery, slot allocation,
//  arrival announcements, the GCController → moonlight type/flag derivation, and
//  the install/heal of the per-frame value-changed handlers.
//
//  Originally inline in InputForwarder.swift; split out so the C-bridge core
//  (mouse/keyboard capture lifecycle) and the gamepad path live in separate
//  files. Stored state (`attachedControllers`, `gamepadMask`,
//  `connectObserver`, `disconnectObserver`) lives on `InputForwarder` proper
//  so the extension has somewhere to put per-instance bookkeeping. Methods
//  in this file rely on default `internal` access to those stored properties.
//
//  Split further by topic, for the same length reason: the per-frame state push
//  those handlers run (and the button bitmask it builds) in
//  ControllerForwarder+StatePush.swift, the touchpad surface → host touch events
//  in ControllerForwarder+Touchpad.swift, the quit chord + its hold-to-quit
//  dwell in ControllerForwarder+QuitChord.swift.
//

import GlimmerEngine
import AppKit
import GameController

extension InputForwarder {

    // MARK: - Per-controller state

    /// What an arrival tells the PC about a pad: LI_CTYPE_*, button flags, LI_CCAP_* bits.
    typealias ControllerArrival = GlimmerEngine.ControllerArrival

    struct AttachedController {
        let slot: UInt8           // 0..15, used as `controllerNumber`
        let arrival: ControllerArrival
        weak var controller: GCController?
        let priorPlayerIndex: GCControllerPlayerIndex
        let priorInputQueue: DispatchQueue?
        let priorHandlerQueue: DispatchQueue
        let priorOptionsGesture: GCControllerElement.SystemGestureState?
        let priorMenuGesture: GCControllerElement.SystemGestureState?
        let priorHomeGesture: GCControllerElement.SystemGestureState?
        /// True if this is a DualSense and we `retain()`ed the raw-HID reader
        /// for it (so detach can `release()` it).
        let retainedHID: Bool

        func restoreSystemState() {
            guard let controller else { return }
            controller.playerIndex = priorPlayerIndex
            controller.input.unmapped?.elementValueDidChangeHandler = nil
            ControllerButtonRoutes.set(controller, nil)
            controller.input.unmapped?.queue = priorInputQueue
            controller.handlerQueue = priorHandlerQueue
            if let priorOptionsGesture {
                controller.extendedGamepad?.buttonOptions?.preferredSystemGestureState = priorOptionsGesture
            }
            if let priorMenuGesture {
                controller.extendedGamepad?.buttonMenu.preferredSystemGestureState = priorMenuGesture
            }
            if let priorHomeGesture {
                controller.physicalInputProfile.buttons[GCInputButtonHome]?
                    .preferredSystemGestureState = priorHomeGesture
            }
        }
    }

    // MARK: - Lifecycle

    func setupGamepadObservers() {
        dualSenseRouting.syncControllers()
        setupHIDGamepads()
        setupSteamTriton()
        // Notification (and the GCController it carries) are non-Sendable,
        // so we cannot capture them across a MainActor hop directly. The
        // closures we hand to NotificationCenter are `@Sendable`, and the
        // compiler treats their body as task-isolated even though we asked
        // for delivery on `queue: .main`. The pragmatic, safe pattern:
        // observer body runs on main queue (we pinned it), so we can
        // assume MainActor and look the controller up via the framework's
        // own `GCController.controllers()` registry - which IS the source
        // of truth and is documented as main-thread-only access.
        connectObserver = NotificationCenter.default.addObserver(
            forName: .GCControllerDidConnect, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // Newly-connected controller is the last one in the registry
                // we haven't yet attached. Walk and pick up any unknowns -
                // this also recovers from a missed observer fire.
                for controller in GCController.controllers()
                where self.attachedControllers[ObjectIdentifier(controller)] == nil {
                    self.attach(gamepad: controller)
                }
            }
        }
        disconnectObserver = NotificationCenter.default.addObserver(
            forName: .GCControllerDidDisconnect, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // Remove any tracked controllers no longer in the registry.
                let live = Set(GCController.controllers().map(ObjectIdentifier.init))
                for id in self.deferredGameControllers.keys where !live.contains(id) {
                    self.deferredGameControllers.removeValue(forKey: id)
                }
                for id in self.attachedControllers.keys where !live.contains(id) {
                    if let state = self.attachedControllers[id], let pad = state.controller {
                        self.detach(gamepad: pad)
                    } else {
                        // Controller already deallocated; just clear bookkeeping.
                        if let state = self.attachedControllers.removeValue(forKey: id) {
                            self.inputCore.removeController(id: id)
                            self.nintendoControllerTypes[state.slot] = nil
                            self.resetControllerMouse(slot: state.slot)
                            self.releaseControllerTouches(slot: state.slot)
                            self.dualSenseRouting.syncControllers()
                            self.dualSenseRouting.unregister(slot: state.slot)
                            if state.retainedHID { DualSenseHID.shared.release() }
                            self.gamepadMask &= ~(UInt16(1) << state.slot)
                            if self.isReady { self.sendControllerRemoval(slot: state.slot) }
                            // The pad object (and its motors) died with the
                            // deallocation - still release the haptics,
                            // motion and battery slots so a future attach
                            // starts clean.
                            ControllerHaptics.shared.unregister(slot: state.slot)
                            ControllerMotion.shared.unregister(slot: state.slot)
                            ControllerBattery.shared.unregister(slot: state.slot)
                        }
                    }
                }
            }
        }
        GCController.startWirelessControllerDiscovery {}

        // Attach controllers ALREADY connected when the stream wires up.
        // GCControllerDidConnect does NOT replay for pads connected before we
        // start observing, so without this an already-paired controller is
        // never attached → never forwarded (the stream sees no controller at
        // all). The connect observer above only covers pads that arrive later.
        for controller in GCController.controllers()
        where attachedControllers[ObjectIdentifier(controller)] == nil {
            attach(gamepad: controller)
        }
    }

    func attach(gamepad: GCController) {
        let id = ObjectIdentifier(gamepad)
        if shouldDeferGameController(gamepad) {
            deferredGameControllers[id] = gamepad
            Diag.notice("Skipping GameController attach for Steam Triton (\(gamepad.vendorName ?? "Steam"))",
                        "Controller")
            return
        }
        deferredGameControllers.removeValue(forKey: id)
        dualSenseRouting.syncControllers()
        // Lowest free slot 0..15, Sunshine's 16-pad limit (MAX_GAMEPADS). A 17th pad is REFUSED: slot 0 would
        // double-map it, two handlers interleaving full states into one controllerNumber and a haptics
        // register tearing down the legitimate pad's engines.
        guard let slot = inputCore.reserveControllerSlot() else {
            Diag.notice("controller attach refused: all 16 slots occupied "
                + "(\(gamepad.vendorName ?? "Unknown"))", "Controller")
            // Keep it deferred so the next detach retries instead of losing the pad.
            deferredGameControllers[id] = gamepad
            return
        }
        publishInputSnapshot()
        registerNintendoController(slot: slot, type: NintendoControllerType.identify(gamepad),
                                   bottomSymbol: gamepad.extendedGamepad?.buttonA.sfSymbolsName ?? "unavailable")
        let priorPlayerIndex = gamepad.playerIndex
        let priorOptionsGesture = gamepad.extendedGamepad?.buttonOptions?.preferredSystemGestureState
        let priorMenuGesture = gamepad.extendedGamepad?.buttonMenu.preferredSystemGestureState
        let priorHomeGesture = gamepad.physicalInputProfile.buttons[GCInputButtonHome]?.preferredSystemGestureState

        // Light the controller's player-number LEDs to match its slot - the one
        // native touch the pad was missing. GameController owns this on macOS (it
        // drives the DualSense's player dots, the Xbox quadrant, etc.), so we use
        // the official playerIndex rather than poking raw-HID LED bytes and
        // fighting gamecontrollerd. Only indices 1-4 exist; a 5th+ pad (slot >= 4,
        // Sunshine-only territory) stays unset and keeps the system default.
        gamepad.playerIndex = GCControllerPlayerIndex(rawValue: Int(slot)) ?? .indexUnset

        // Keep the PC's emulated layout independent of the optional controls this pad exposes.
        let kind = controllerType(for: gamepad)
        var caps = UInt16(StreamProtocol.LI_CCAP_ANALOG_TRIGGERS)
        // ControllerHaptics plays rumble through `haptics` alone, so a pad without it
        // gets none; trigger rumble also needs both trigger localities.
        if let localities = gamepad.haptics?.supportedLocalities {
            caps |= UInt16(StreamProtocol.LI_CCAP_RUMBLE)
            if localities.contains(.leftTrigger), localities.contains(.rightTrigger) {
                caps |= UInt16(StreamProtocol.LI_CCAP_TRIGGER_RUMBLE)
            }
        }
        // Motion caps come from the sampler's per-sensor probe (accel/gyro
        // gated separately), which also maps the slot for the host's 0x5501
        // enable. Registration alone starts no sensors.
        caps |= ControllerMotion.shared.register(slot: slot, controller: gamepad,
                                                 inputEnabled: forwardsControllerEvents)
        // Battery likewise: the monitor's probe returns the bit only when the
        // pad exposes a GCDeviceBattery, and maps the slot for the ~30s
        // report cadence. Registration alone sends nothing.
        caps |= ControllerBattery.shared.register(slot: slot, controller: gamepad)
        if gamepad.light != nil {
            caps |= UInt16(StreamProtocol.LI_CCAP_RGB_LED)
        }
        // DualSense / DualShock expose a touchpad surface + click through
        // GameController. Advertise LI_CCAP_TOUCHPAD so the host knows it can
        // expect LiSendControllerTouchEvent2 fingers from this slot. (One
        // physical touchpad tracking two fingers - NOT LI_CCAP_DUAL_TOUCHPAD,
        // which is for controllers with two separate pads.)
        if let ex = gamepad.extendedGamepad, touchpadElements(of: ex) != nil {
            caps |= UInt16(StreamProtocol.LI_CCAP_TOUCHPAD)
        }

        // Gesture-bound Create/Share holds otherwise wait for macOS before reaching the quit chord.
        if let create = gamepad.extendedGamepad?.buttonOptions, create.isBoundToSystemGesture {
            Diag.info("controller \(slot): Create/Share was bound to a macOS system gesture - "
                + "disabled so the press reaches the stream", "Controller")
        }

        // DualSense + the user opted in: start the raw-HID side-channel so the
        // Options / Create / Mute buttons GameController hides become available
        // (see DualSenseHID). Gated on the opt-in so the Input Monitoring
        // prompt never fires unless the feature is on.
        let isDualSense = gamepad.extendedGamepad is GCDualSenseGamepad
        let useHID = isDualSense && DualSenseHID.isEnabled
        // OBSERVABILITY: a DualSense with raw-HID OFF can't read its Create/Mute
        // centre buttons, so a quit chord that needs them silently never fires
        // (the diagnosed regression - invisible because the open state only logged
        // at INFO). Surface it once, plainly, so the fix is obvious.
        if isDualSense, !useHID, !Self.warnedQuitChordNeedsRawHID,
           Self.needsRawHIDCenterButtons(chord: controllerQuitChordProvider(),
                                         custom: customControllerChordProvider()) {
            Self.warnedQuitChordNeedsRawHID = true
            Diag.notice("Quit chord needs DualSense centre buttons (Create/Mute) that require "
                + "raw-HID, but raw-HID controller support is OFF - the chord will NOT fire on "
                + "this DualSense. Enable 'Extra DualSense buttons' in Settings → Input (and grant Input "
                + "Monitoring), or pick a chord that uses GameController-native buttons.",
                "Controller")
        }
        if useHID {
            // Retain the raw-HID reader (Options/Create/Mute centre buttons +
            // battery). The onChange handler that turns a centre-button edge into
            // a host push is installed by installInputHandlers(for:) below - one
            // place installs BOTH the GameController and raw-HID handlers so a
            // focus-regain resync can re-install (heal) them together.
            DualSenseHID.shared.retain()
        }

        // Build supportedButtonFlags by checking which inputs the controller
        // actually exposes. This is the same logic moonlight-qt uses to give
        // the host a hint about what kind of virtual controller to emulate.
        let buttons = supportedButtonMask(for: gamepad, forwardsMute: useHID)

        let state = AttachedController(
            slot: slot, arrival: ControllerArrival(type: kind, supportedButtons: buttons, caps: caps),
            controller: gamepad, priorPlayerIndex: priorPlayerIndex,
            priorInputQueue: gamepad.input.unmapped?.queue, priorHandlerQueue: gamepad.handlerQueue,
            priorOptionsGesture: priorOptionsGesture, priorMenuGesture: priorMenuGesture,
            priorHomeGesture: priorHomeGesture, retainedHID: useHID
        )
        attachedControllers[ObjectIdentifier(gamepad)] = state
        dualSenseRouting.register(slot: slot, controller: ObjectIdentifier(gamepad))

        // Make the slot addressable by the PC's rumble and light bar events. Registration
        // alone never spins a motor, and a pad without haptics simply drops rumble.
        ControllerHaptics.shared.register(slot: slot, controller: gamepad)

        // Controller metadata is non-sensitive; build the detail once and log
        // it .public rather than annotating every interpolation inline.
        let detail = "Gamepad attached: \(gamepad.vendorName ?? "Unknown") "
            + "slot=\(slot) mask=0x\(String(gamepadMask, radix: 16)) caps=0x\(String(caps, radix: 16))"
        log.info("\(detail, privacy: .public)")
        // The Diag line carries type/caps/buttons hex too: the os_log copy
        // above is volatile (unified log), so until these reached the durable
        // session file, a postmortem could not PROVE which caps went out -
        // e.g. Xbox 0x47 (trigger rumble probed) vs 0x43. Cost an
        // investigation once; never again.
        Diag.info("controller attached: \(gamepad.vendorName ?? "Unknown") (slot \(slot)"
            + "\(useHID ? ", raw-HID" : "")) type=0x\(String(kind, radix: 16)) "
            + "caps=0x\(String(caps, radix: 16)) buttons=0x\(String(buttons, radix: 16))",
            "Controller")

        // Arrival must precede installing callbacks now that capture can run concurrently with attach.
        if isReady { sendArrival(slot: slot, state.arrival) }
        installInputHandlers(for: state)
    }

    func detach(gamepad: GCController) {
        deferredGameControllers.removeValue(forKey: ObjectIdentifier(gamepad))
        controllerLayouts?.release(gamepad)
        guard let state = attachedControllers.removeValue(forKey: ObjectIdentifier(gamepad)) else { return }
        streamControls?.controllerRemoved(slot: state.slot)
        inputCore.removeController(id: ObjectIdentifier(gamepad))
        gamepad.extendedGamepad?.valueChangedHandler = nil
        state.restoreSystemState()
        nintendoControllerTypes[state.slot] = nil
        resetControllerMouse(slot: state.slot)
        dualSenseRouting.disconnectController(ObjectIdentifier(gamepad))
        dualSenseRouting.unregister(slot: state.slot)
        gamepadMask &= ~(UInt16(1) << state.slot)
        releaseControllerTouches(slot: state.slot)
        // Stop this pad's rumble engines AND motion sampling: a disconnect
        // mid-rumble must never leave motors buzzing, mid-gyro must not strand
        // the host on a stale rotation (the sampler sends the gyro null).
        // Battery is plain bookkeeping - the detach event retires the pad.
        ControllerHaptics.shared.unregister(slot: state.slot)
        ControllerMotion.shared.unregister(slot: state.slot)
        ControllerBattery.shared.unregister(slot: state.slot)
        if state.retainedHID {
            DualSenseHID.shared.release()
        }
        // If this pad armed the in-flight quit-chord dwell, the hold can no
        // longer complete - cancel rather than let the timer re-read a
        // disconnected profile.
        if quitChordDwellSlot == state.slot { cancelQuitChordDwell(reason: "arming pad detached") }
        let remainingMask = String(gamepadMask, radix: 16)
        log.info("Gamepad detached: slot=\(state.slot) remaining mask=0x\(remainingMask, privacy: .public)")
        // DETACH-CONTEXT breadcrumb (NOTICE - a detach is rare and is exactly
        // the postmortem anchor the file sink must keep): last-input and
        // last-rumble ages auto-classify the disconnect cause that previously
        // took a three-file join - idle auto-sleep reads minutes/minutes (input
        // tens of minutes idle, rumble frozen), a mid-rumble radio drop reads
        // seconds/sub-second (rumble active at detach). Ages are process-global
        // session stamps (any pad + kbd/mouse for input), the same sources the
        // telemetry rows carry.
        let counters = TelemetryCounters.shared
        let inputAge = counters.timeSinceLastInputMs().map { String(Int($0)) } ?? "none"
        let rumbleAge = counters.rumbleActivity.ageMs().map { String(Int($0)) } ?? "none"
        Diag.notice("controller detached (slot \(state.slot)): "
            + "last_input_age_ms=\(inputAge) last_rumble_age_ms=\(rumbleAge) "
            + "rumble_events_total=\(counters.rumbleEventTotal.value)", "Controller")

        if isReady { sendControllerRemoval(slot: state.slot) }
        if !SteamTritonManager.shared.hasConnectedDevices { attachDeferredControllers() }
    }

    /// Session-teardown twin of `detach(gamepad:)`, called from
    /// `InputForwarder.detach()`. detach(gamepad:) balances per-controller
    /// acquisitions for pads that physically disconnect MID-session, but its
    /// trigger - the GCControllerDidDisconnect observer - dies with this
    /// forwarder, so session teardown is the LAST place those can ever be
    /// released for pads still connected when the stream ends. Without this
    /// walk (the measured leak): the DualSenseHID retain from attach() was
    /// never balanced, so the IOHIDManager stayed open and scheduled on the
    /// MAIN run loop decoding every BT input report for the rest of the
    /// process with no stream up (one extra stranded retain per session),
    /// Input Monitoring stayed engaged app-wide, and - because the live raw
    /// reader keeps the pad in enhanced-report mode - GCController.battery
    /// read nil, so the NEXT session's battery probe silently declined and
    /// LI_CCAP_BATTERY_STATE stopped being advertised. The Battery/Motion/
    /// Haptics registries are process singletons with the same session-
    /// scoped-unregister mismatch: stale Pad slots kept the shared 30s
    /// battery poll timer firing no-op wakeups until app quit. Mirrors
    /// detach(gamepad:) minus the host-facing detach event - StreamSession
    /// .stop() runs this after stopConnection(), so there is no live
    /// connection to tell.
    func releaseAttachedControllers() {
        controllerLayouts?.stop()
        controllerLayouts = nil
        // A pad connecting while stop waits on the PC must not retake the HID
        // retain and haptics, motion, or battery slots this walk releases.
        removeGamepadObservers()
        resetControllerMouse()
        releaseHIDControllers()
        releaseSteamTriton()
        deferredHIDControllers.removeAll()
        deferredGameControllers.removeAll()
        for state in attachedControllers.values {
            if let controller = state.controller { inputCore.removeController(id: ObjectIdentifier(controller)) }
            state.controller?.extendedGamepad?.valueChangedHandler = nil
            state.restoreSystemState()
            dualSenseRouting.unregister(slot: state.slot)
            ControllerHaptics.shared.unregister(slot: state.slot)
            ControllerMotion.shared.unregister(slot: state.slot)
            ControllerBattery.shared.unregister(slot: state.slot)
            if state.retainedHID {
                DualSenseHID.shared.onInput = nil
                DualSenseHID.shared.release()
            }
        }
        attachedControllers.removeAll()
        nintendoControllerTypes.removeAll()
        touchpadStates.removeAll()
        gamepadMask = 0
        announcedControllers.removeAll()
    }

    func removeGamepadObservers() {
        let center = NotificationCenter.default
        if let observer = connectObserver { center.removeObserver(observer); connectObserver = nil }
        if let observer = disconnectObserver { center.removeObserver(observer); disconnectObserver = nil }
        if let observer = nintendoLayoutObserver { center.removeObserver(observer); nintendoLayoutObserver = nil }
    }

    func sendArrival(slot: UInt8, _ arrival: ControllerArrival) {
        guard flushPendingReleases() else { return }
        let rc = inputCore.announceController(slot: slot, arrival: arrival)
        // Durable per-session witness of what the PC was told; record() only
        // reaches os_log. Arrivals replay once per pad per stream, so bounded.
        Diag.info("controller \(slot) arrival sent: "
            + "caps=0x\(String(arrival.caps, radix: 16)) rc=\(rc)", "Controller")
        // The battery baseline rides right behind the arrival, which also
        // re-arms the uplink at every stream start.
        ControllerBattery.shared.announce(slot: slot, backend: backend)
    }

    /// An empty event with the slot's bit cleared, which Sunshine takes as the pad leaving.
    func sendControllerRemoval(slot: UInt8) {
        inputCore.lock.lock(); defer { inputCore.lock.unlock() }
        inputCore.retireController(slot: slot)
        flushPendingReleases()
    }

    /// Every stream start: retire each slot the PC may still hold whose pad left or changed,
    /// then replay each arrival and re-push held state, which the arrival's fallback event zeroed.
    /// Removals go first so the first arrival's flush carries them ahead of any new pad.
    func announceControllers() {
        var current: [UInt8: ControllerArrival] = [:]
        for state in attachedControllers.values { current[state.slot] = state.arrival }
        for state in attachedHIDControllers.values { current[state.slot] = state.arrival }
        for state in attachedTritonControllers.values { current[state.slot] = state.arrival }
        for slot in Self.staleControllerSlots(announced: announcedControllers, current: current) {
            sendControllerRemoval(slot: slot)
            announcedControllers[slot] = nil
        }
        for state in attachedControllers.values { sendArrival(slot: state.slot, state.arrival) }
        for state in attachedHIDControllers.values { sendArrival(slot: state.slot, state.arrival) }
        for state in attachedTritonControllers.values { sendArrival(slot: state.slot, state.arrival) }
        resyncControllers()
    }

    /// Announced slots whose pad is gone or no longer matches. Sunshine keeps a paired
    /// client's pads across a reconnect and ignores an arrival for a slot it holds.
    static func staleControllerSlots(announced: [UInt8: ControllerArrival],
                                     current: [UInt8: ControllerArrival]) -> [UInt8] {
        InputCore.staleControllerSlots(announced: announced, current: current)
    }

    // MARK: - GCController -> moonlight type/flag derivation

    func controllerType(for gamepad: GCController) -> UInt8 {
        guard let pad = gamepad.extendedGamepad else {
            return ControllerDescriptor.Kind.identify(productCategory: gamepad.productCategory).rawValue
        }
        let profile: ControllerDescriptor.Kind = pad is GCXboxGamepad ? .xbox
            : pad is GCDualSenseGamepad || pad is GCDualShockGamepad ? .playStation : .unknown
        let symbols = [pad.buttonA, pad.buttonB, pad.buttonX, pad.buttonY].map(\.unmappedSfSymbolsName)
        return ControllerDescriptor.Kind.identify(productCategory: gamepad.productCategory,
                                                   profile: profile, faceSymbols: symbols).rawValue
    }

    /// `forwardsMute`: a DualSense whose raw-HID reader is live, so its Mute reaches the PC.
    func supportedButtonMask(for gamepad: GCController, forwardsMute: Bool) -> UInt32 {
        guard let ex = gamepad.extendedGamepad else { return 0 }
        var b: Int32 = 0
        // Always-present face/shoulder/dpad/menu on extended gamepads.
        b |= StreamProtocol.A_FLAG | StreamProtocol.B_FLAG | StreamProtocol.X_FLAG | StreamProtocol.Y_FLAG
        b |= StreamProtocol.UP_FLAG | StreamProtocol.DOWN_FLAG | StreamProtocol.LEFT_FLAG | StreamProtocol.RIGHT_FLAG
        b |= StreamProtocol.LB_FLAG | StreamProtocol.RB_FLAG
        b |= StreamProtocol.PLAY_FLAG // buttonMenu is non-optional on GCExtendedGamepad
        if ex.leftThumbstickButton  != nil { b |= StreamProtocol.LS_CLK_FLAG }
        if ex.rightThumbstickButton != nil { b |= StreamProtocol.RS_CLK_FLAG }
        if ex.buttonOptions != nil { b |= StreamProtocol.BACK_FLAG }
        if ex.buttonHome    != nil { b |= StreamProtocol.SPECIAL_FLAG }
        if touchpadElements(of: ex) != nil { b |= StreamProtocol.TOUCHPAD_FLAG }
        // Xbox Share (a GCXboxGamepad probe) and DualSense Mute both ride MISC_FLAG,
        // the spare button moonlight-qt maps Share to (see pressedButtonFlags).
        if xboxShareButton(of: ex) != nil || forwardsMute { b |= StreamProtocol.MISC_FLAG }
        return UInt32(bitPattern: b)
    }

    /// The DualSense / DualShock touchpad surfaces + click button for a
    /// gamepad profile, or nil if it has no touchpad. Both PlayStation
    /// profiles (`GCDualSenseGamepad`, `GCDualShockGamepad`) are concrete
    /// subclasses of `GCExtendedGamepad`, so a downcast on the profile we
    /// already hold is the cleanest probe. `touchpadPrimary`/`touchpadSecondary`
    /// are the two finger contacts on the single physical pad.
    nonisolated func touchpadElements(of ex: GCExtendedGamepad)
        -> (primary: GCControllerDirectionPad, secondary: GCControllerDirectionPad, button: GCControllerButtonInput)? {
        if let ds = ex as? GCDualSenseGamepad {
            return (ds.touchpadPrimary, ds.touchpadSecondary, ds.touchpadButton)
        }
        if let ds4 = ex as? GCDualShockGamepad {
            return (ds4.touchpadPrimary, ds4.touchpadSecondary, ds4.touchpadButton)
        }
        return nil
    }

    /// The Xbox Series Share/Capture button for a gamepad profile, or nil if it
    /// has none. Like the touchpad probe, a downcast on the profile we already
    /// hold: only `GCXboxGamepad` exposes `buttonShare`, and only on macOS 12+,
    /// so older SDKs / other pads return nil.
    nonisolated func xboxShareButton(of ex: GCExtendedGamepad) -> GCControllerButtonInput? {
        guard #available(macOS 12.0, *), let xb = ex as? GCXboxGamepad else { return nil }
        return xb.buttonShare
    }

    // MARK: - Input handler install / heal

    /// Reassert ownership of GameController state and raw-HID centre-button updates.
    /// Layout recording runs only while stream input ownership is suspended.
    func installInputHandlers(for state: AttachedController) {
        guard !ControllerLayoutEditing.active, let gamepad = state.controller else { return }
        gamepad.input.unmapped?.elementValueDidChangeHandler = nil
        ControllerButtonRoutes.set(gamepad, nil)
        controllerLayouts?.release(gamepad)
        let slot = state.slot
        let routesHID = state.retainedHID
        publishInputSnapshot()
        let id = ObjectIdentifier(gamepad)
        let token: UUID
        if let pad = gamepad.extendedGamepad {
            token = inputCore.registerController(id: id, slot: slot, buttons: pressedButtonFlags(pad: pad),
                                         analog: Self.controllerAnalog(pad))
        } else { return }
        dualSenseRouting.registerInputToken(token, controller: id)
        gamepad.extendedGamepad?.valueChangedHandler = nil
        gamepad.handlerQueue = controllerCaptureQueue
        // Reassert on main whenever handlers heal, before capture can run.
        // macOS 27 honors Home suppression only with “Defer to app”; system settings still win.
        gamepad.extendedGamepad?.buttonOptions?.preferredSystemGestureState = .disabled
        gamepad.extendedGamepad?.buttonMenu.preferredSystemGestureState = .disabled
        gamepad.physicalInputProfile.buttons[GCInputButtonHome]?.preferredSystemGestureState = .disabled
        // GameController invokes this on its capture queue; nested sampling closures must not inherit MainActor.
        gamepad.extendedGamepad?.valueChangedHandler = { @Sendable [weak self, inputCore] pad, _ in
            InputTimingContext.begin(source: .controller, timestamp: pad.lastEventTimestamp)
            defer { InputTimingContext.end() }
            guard let self else { return }
            if routesHID { DualSenseRouting.shared.gc(pad: pad) }
            let buttons = self.pressedButtonFlags(pad: pad)
            let surface = self.touchpadElements(of: pad).map {
                ControllerTouchpadSample(primaryX: $0.primary.xAxis.value, primaryY: $0.primary.yAxis.value,
                    secondaryX: $0.secondary.xAxis.value, secondaryY: $0.secondary.yAxis.value,
                    clicked: $0.button.isPressed)
            }
            inputCore.acceptController(id: id, token: token, buttons: buttons,
                                        axes: ((pad.leftTrigger.value, pad.rightTrigger.value),
                                            (pad.leftThumbstick.xAxis.value, pad.leftThumbstick.yAxis.value),
                                            (pad.rightThumbstick.xAxis.value, pad.rightThumbstick.yAxis.value)),
                                        chordButtons: Self.controllerChordButtons(pad, buttons: buttons),
                                        touchpad: surface, capturedAt: ProcessInfo.processInfo.systemUptime)
        }
        // Centre-button edges reuse the bound pad's captured GC axes, without resubmitting touches.
        // Raw shoulders also recheck the chord when GameController withholds a gesture-bound frame.
        if state.retainedHID {
            DualSenseHID.shared.onInput = { [inputCore] device, capturedAt in
                inputCore.receiveCenterButtons(device: device, capturedAt: capturedAt)
            }
        }
        installMappedController(state, token: token)
    }

    // MARK: - Focus resync

    /// Re-send every attached controller's current state to the host. Called
    /// when the stream window regains key focus, so a stick held across a focus
    /// loss snaps back to live state immediately. (The overlay battery read
    /// that used to live here moved to ControllerBattery.swift, with the
    /// host-facing battery uplink.)
    func resyncControllers() {
        guard !ControllerLayoutEditing.active, streamControls == nil else { return }
        controllerOwnershipSuspended = false
        publishInputSnapshot()
        guard forwardsControllerEvents else { return }
        for state in attachedControllers.values {
            // Reassert stream ownership before restoring held state after a focus change.
            installInputHandlers(for: state)
            ControllerMotion.shared.setInputEnabled(
                controllerMouseStates[state.slot]?.isMouse != true, slot: state.slot)
            guard let pad = state.controller?.extendedGamepad else { continue }
            sendGamepadUpdate(pad: pad, slot: state.slot)
        }
        for state in attachedHIDControllers.values { pushHID(state.device) }
        for state in attachedTritonControllers.values { pushSteamTriton(state.device) }
    }

    // (matchesControllerQuitChord and the shared heldControllerButtons reader
    // live in ControllerForwarder+QuitChord.swift; sendGamepadUpdate /
    // sendCenterButtonUpdate - the handlers installed above - in
    // ControllerForwarder+StatePush.swift, and forwardTouchpad in
    // ControllerForwarder+Touchpad.swift - the topic split.)
}
