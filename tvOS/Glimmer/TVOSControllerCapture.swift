// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: 2026 ugfugl.io

import GameController
import GlimmerEngine
import Synchronization

@MainActor
final class TVOSControllerCapture {
    struct Calls {
        let register: (ControllerDescriptor) -> ControllerRegistration?
        let unregister: (ControllerRegistration) -> Void
        let submit: @Sendable (ControllerRegistration, ControllerInputSample, TimeInterval) -> Void
        let focus: (Bool) -> Void
    }

    private struct Attached {
        let controller: GCController
        let registration: ControllerRegistration
        let priorQueue: DispatchQueue
        let priorExtendedHandler: GCExtendedGamepadValueChangedHandler?
        let priorMicroHandler: GCMicroGamepadValueChangedHandler?
        let gestures: [(GCControllerButtonInput, GCControllerElement.SystemGestureState)]
    }

    private final class Delivery: Sendable {
        let registrations = Mutex<[ControllerRegistration: UUID]>([:])
    }

    private let captureQueue = DispatchQueue(label: "io.ugfugl.Glimmer.tvos.controller-capture", qos: .userInteractive)
    private let delivery = Delivery()
    private let calls: Calls
    private let center: NotificationCenter
    private let readControllers: () -> [GCController]
    private let clock: () -> TimeInterval
    private var observations: [NSObjectProtocol] = []
    private var attached: [ObjectIdentifier: Attached] = [:]
    private var generation: UInt64 = 0
    private var focused = false
    private var stopped = false
    private var connectionChanged: (@MainActor (Bool) -> Void)?

    convenience init(input: StreamInput,
                     readControllers: @escaping () -> [GCController] = { GCController.controllers() }) {
        self.init(calls: Calls(register: input.registerController, unregister: input.unregisterController,
                               submit: input.submitController, focus: { input.setFocused($0) }),
                  readControllers: readControllers)
    }

    init(calls: Calls, center: NotificationCenter = .default,
         readControllers: @escaping () -> [GCController] = { GCController.controllers() },
         clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.calls = calls
        self.center = center
        self.readControllers = readControllers
        self.clock = clock
    }

    isolated deinit { stop() }

    func start() {
        guard !stopped, observations.isEmpty else { return }
        generation &+= 1
        let attempt = generation
        for name in [Notification.Name.GCControllerDidConnect, .GCControllerDidDisconnect] {
            observations.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.generation == attempt, !self.stopped else { return }
                    self.refresh()
                }
            })
        }
        refresh()
    }

    func refresh() {
        guard !stopped, !observations.isEmpty else { return }
        let wasConnected = !attached.isEmpty
        let controllers = readControllers()
        let live = Set(controllers.map(ObjectIdentifier.init))
        for id in attached.keys where !live.contains(id) { detach(id) }
        for controller in controllers where attached[ObjectIdentifier(controller)] == nil { attach(controller) }
        if wasConnected != !attached.isEmpty { connectionChanged?(!attached.isEmpty) }
    }

    func observeConnections(_ changed: @escaping @MainActor (Bool) -> Void) {
        guard !stopped else { changed(false); return }
        connectionChanged = changed
        changed(!attached.isEmpty)
    }

    func setFocused(_ focused: Bool) {
        guard !stopped, self.focused != focused else { return }
        if focused {
            refresh()
            guard !stopped else { return }
            // These are fresh reads while unfocused, so shared latches include controls held in the UI.
            for entry in attached.values { submitCurrent(entry) }
            calls.focus(true)
            self.focused = true
            for entry in attached.values { install(entry) }
        } else {
            delivery.registrations.withLock { $0.removeAll() }
            calls.focus(false)
            self.focused = false
            for entry in attached.values { restore(entry) }
        }
    }

    func stop() {
        guard !stopped else { return }
        delivery.registrations.withLock { $0.removeAll() }
        // Releasing input here is the background guarantee: held controls never ride into the next app.
        calls.focus(false)
        focused = false
        stopped = true
        generation &+= 1
        for observation in observations { center.removeObserver(observation) }
        observations.removeAll()
        for id in Array(attached.keys) { detach(id) }
        connectionChanged?(false)
        connectionChanged = nil
    }

    private func attach(_ controller: GCController) {
        guard controller.extendedGamepad != nil || controller.microGamepad != nil else { return }
        let descriptor = Self.descriptor(controller)
        guard let registration = calls.register(descriptor) else { return }
        let entry = Attached(controller: controller, registration: registration, priorQueue: controller.handlerQueue,
                             priorExtendedHandler: controller.extendedGamepad?.valueChangedHandler,
                             priorMicroHandler: controller.microGamepad?.valueChangedHandler,
                             gestures: [controller.extendedGamepad?.buttonMenu, controller.extendedGamepad?.buttonHome]
                                 .compactMap { $0 }.map { ($0, $0.preferredSystemGestureState) })
        attached[ObjectIdentifier(controller)] = entry
        if focused {
            // A newly attached pad may hold controls without delivering another native change.
            submitCurrent(entry)
            install(entry)
        }
    }

    private func submitCurrent(_ entry: Attached) {
        if let pad = entry.controller.extendedGamepad {
            calls.submit(entry.registration, Self.sample(pad), clock())
        } else if let pad = entry.controller.microGamepad {
            calls.submit(entry.registration, Self.sample(pad), clock())
        }
    }

    private func install(_ entry: Attached) {
        for (button, _) in entry.gestures { button.preferredSystemGestureState = .disabled }
        let registration = entry.registration
        let epoch = UUID()
        let submit = calls.submit
        delivery.registrations.withLock { $0[registration] = epoch }
        entry.controller.handlerQueue = captureQueue
        if let pad = entry.controller.extendedGamepad {
            pad.valueChangedHandler = nil
            pad.valueChangedHandler = { @Sendable [delivery] pad, _ in
                // Hold validity through submission so focus loss and detach finish after any in-flight sample.
                delivery.registrations.withLock { registrations in
                    guard registrations[registration] == epoch else { return }
                    submit(registration, Self.sample(pad), ProcessInfo.processInfo.systemUptime)
                }
            }
            return
        }
        if let pad = entry.controller.microGamepad {
            pad.valueChangedHandler = nil
            pad.valueChangedHandler = { @Sendable [delivery] pad, _ in
                delivery.registrations.withLock { registrations in
                    guard registrations[registration] == epoch else { return }
                    submit(registration, Self.sample(pad), ProcessInfo.processInfo.systemUptime)
                }
            }
        }
    }

    private func restore(_ entry: Attached) {
        _ = delivery.registrations.withLock { $0.removeValue(forKey: entry.registration) }
        entry.controller.extendedGamepad?.valueChangedHandler = entry.priorExtendedHandler
        entry.controller.microGamepad?.valueChangedHandler = entry.priorMicroHandler
        entry.controller.handlerQueue = entry.priorQueue
        for (button, state) in entry.gestures { button.preferredSystemGestureState = state }
    }

    private func detach(_ id: ObjectIdentifier) {
        guard let entry = attached.removeValue(forKey: id) else { return }
        restore(entry)
        calls.unregister(entry.registration)
    }
}
