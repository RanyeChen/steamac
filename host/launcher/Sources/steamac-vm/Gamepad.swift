import Combine
import Darwin
import Foundation
import GameController

/// Feeds the guest's gamepads (GuestPad over PadPort, one PadSlot per player) from the Mac's
/// GameController.framework controllers, or passes a DualSense (player 1) / Steam Controller
/// (any usable player) through as itself. Settings > Controller picks which controller is player
/// 1 (first connected by default), whether SteamOS gets a pad and what kind ("Appears in SteamOS
/// as"; Automatic = the controller's own kind), whether a DualSense is passed through, swaps A/B
/// and X/Y for Nintendo-style layouts and applies a radial stick deadzone, all while the VM runs.
///
/// Further controllers are players 2…`maxPads` ("Additional controllers"), each on a port of its
/// own (`fx.pad2`, …) once the guest's service of that port said `hello`: a guest layer without
/// those services keeps the one pad, driven as before. A player keeps their controller until it
/// disconnects (the others do not move up), and a reconnected controller takes the first free
/// player. Steam Controllers passed through as uhid devices keep their own raw reservations.
final class GamepadBridge {
    /// Players at most: one PadPort each.
    static let maxPads = 4
    /// The player (1…) each controller drives, for Settings > Controller (main thread; posts
    /// `.gamepadPlayersChanged` when it changes).
    nonisolated(unsafe) private(set) static var players: [ObjectIdentifier: Int] = [:]

    private let slots: [PadSlot]
    private let settings: LauncherSettings
    private let typeOverride: LauncherSettings.PadType?
    private let hid: HIDPassthrough
    /// BLE/USB, live Puck slots and generic HID devices share raw reservations.
    private var rawPlayers: [UInt64: Int] = [:]
    private var usbStandInDevice: UInt64?
    /// GameController publications whose HID device owns the player (Puck slots, USB stand-in).
    private var suppressedStandIns: [GCController] = []
    private var localPlayersBeforeStream: (controllers: [GCController?], raw: [UInt64: Int])?
    private var remotePads: [UInt16: RemotePad] = [:]
    private var remotePlayers: [UInt16: Int] = [:]
    private var remoteRumble: ((_ controller: UInt16, _ lowFrequency: UInt16, _ highFrequency: UInt16) -> Void)?
    private var observers: [NSObjectProtocol] = []
    private var subscriptions: [AnyCancellable] = []
    /// While the VM is paused (suspended, guest asleep): called before anything is sent, with
    /// whether a button went down; true = keep it from the guest (a press may wake it).
    var intercept: ((_ buttonPressed: Bool) -> Bool)? {
        didSet { for s in slots { s.intercept = intercept } }
    }
    /// Settings > Controller: Input Monitoring is required for a matched Steam Controller / composite HID device.
    var onInputMonitoringNeeded: ((Bool) -> Void)? {
        didSet {
            hid.onPermissionNeededChange = onInputMonitoringNeeded
            onInputMonitoringNeeded?(hid.needsInputMonitoring)
        }
    }

    /// Settings > Controller button: ask macOS again and reopen HID once granted.
    func requestInputMonitoring() {
        hid.requestInputMonitoring()
    }

    struct PadState: Equatable {
        var buttons: [UInt16: Bool] = [:]
        var axes: [UInt16: Int32] = [:]
    }

    struct RemotePad: Equatable {
        let number: UInt16
        var kind: GuestPad = .xbox360
        var capabilities: UInt16 = 3
        var supportedButtons: UInt32 = 0xffff
        var buttons: UInt32 = 0
        var leftTrigger: UInt8 = 0
        var rightTrigger: UInt8 = 0
        var leftX: Int16 = 0
        var leftY: Int16 = 0
        var rightX: Int16 = 0
        var rightY: Int16 = 0
    }

    /// Moonlight's controllers (by controller number). They take the first usable players ahead of
    /// the Mac's controllers and keep them while present (sticky). Removing the last remote pad
    /// restores pre-stream local players; newly connected controllers fill the remaining players.
    func setRemotePads(_ pads: [UInt16: RemotePad],
                       rumble: @escaping (_ controller: UInt16, _ lowFrequency: UInt16, _ highFrequency: UInt16) -> Void) {
        remoteRumble = rumble
        if !pads.isEmpty && localPlayersBeforeStream == nil { saveLocalPlayers() }
        let topologyChanged = remotePads.count != pads.count
            || pads.contains { remotePads[$0.key]?.kind != $0.value.kind }
        remotePads = pads
        if pads.isEmpty { restoreLocalPlayers(connected: GamepadBridge.connected) }
        if topologyChanged {
            assignControllers()
        } else {
            for (number, player) in remotePlayers { slots[player].setRemote(pads[number]) }
        }
    }

    func removeRemotePads() {
        remotePads.removeAll()
        restoreLocalPlayers(connected: GamepadBridge.connected)
        assignControllers()
        remoteRumble = nil
    }

    private func saveLocalPlayers() {
        localPlayersBeforeStream = (slots.map(\.controller), rawPlayers)
    }

    private func restoreLocalPlayers(connected: [GCController]) {
        guard let saved = localPlayersBeforeStream else { return }
        localPlayersBeforeStream = nil
        remotePlayers.removeAll()
        // Clear displaced owners before restoring: a controller has only one profile callback.
        for slot in slots { slot.setRemote(nil); slot.remoteRumble = nil }
        for slot in slots { slot.setController(nil) }
        rawPlayers = saved.raw
        for (i, controller) in saved.controllers.enumerated() where usable(i) {
            if let controller, connected.contains(where: { $0 === controller }) {
                slots[i].setController(controller)
            }
        }
        // assignControllers() filters disconnected HID reservations and fills free players with
        // controllers connected during the stream, without retaining their temporary player.
    }

    static func remoteRestorationSelfCheck() -> [String] {
        var failures: [String] = []
        do {
            let ports = try [PadPort(), PadPort(player: 1)]
            let bridge = GamepadBridge(ports: ports, settings: LauncherSettings.shared, typeOverride: nil)
            let original = GCController.withExtendedGamepad()
            let newcomer = GCController.withExtendedGamepad()
            bridge.slots[0].setController(original)
            bridge.rawPlayers = [10: 1]
            bridge.saveLocalPlayers()
            bridge.slots[0].setController(nil)
            bridge.slots[1].setController(original)
            bridge.rawPlayers = [10: 0, 20: 1]
            bridge.restoreLocalPlayers(connected: [original, newcomer])
            if bridge.slots[0].controller !== original || bridge.slots[1].controller != nil {
                failures.append("input: restore Mac controller to pre-stream player")
            }
            if bridge.rawPlayers != [10: 1] {
                failures.append("input: restore pre-stream raw HID reservations")
            }
            bridge.saveLocalPlayers()
            bridge.slots[0].setController(nil)
            bridge.slots[1].setController(newcomer)
            bridge.restoreLocalPlayers(connected: [newcomer])
            if bridge.slots.contains(where: { $0.controller != nil }) {
                failures.append("input: disconnected pre-stream controllers are not restored")
            }
            bridge.slots[0].setController(newcomer)
            bridge.restoreLocalPlayers(connected: [newcomer])
            if bridge.slots[0].controller !== newcomer {
                failures.append("input: no-stream restoration leaves local players unchanged")
            }
        } catch {
            failures.append("input: remote restoration test ports: \(error)")
        }
        return failures
    }

    static let axisCodes: [UInt16] = GuestPad.axes.map(\.code)

    /// `ports`: player 1's first (at least one).
    init(ports: [PadPort], settings: LauncherSettings, typeOverride: LauncherSettings.PadType?) {
        let hid = HIDPassthrough()
        self.hid = hid
        self.settings = settings
        self.typeOverride = typeOverride
        slots = ports.enumerated().map { i, port in
            PadSlot(index: i, port: port, settings: settings, typeOverride: typeOverride, hid: hid)
        }
    }

    /// Everything released, sticks centred.
    static func rest(_ pad: GuestPad) -> PadState {
        PadState(buttons: Dictionary(uniqueKeysWithValues: pad.buttonCodes.map { ($0, false) }),
                 axes: Dictionary(uniqueKeysWithValues: axisCodes.map { ($0, 0) }))
    }

    /// Settings identifier of a controller: "<vendorName>|<productCategory>".
    static func identifier(of c: GCController) -> String {
        "\(c.vendorName ?? "?")|\(c.productCategory)"
    }

    private func setStandInWake(_ controller: GCController, enabled: Bool) {
        guard let pad = controller.extendedGamepad else { return }
        StandInWake.observe(pad, onPress: enabled ? { [weak self] in _ = self?.intercept?(true) } : nil)
    }

    static func displayName(of c: GCController) -> String {
        let vendor = c.vendorName ?? String(localized: "Controller", comment: "Unnamed game controller")
        return vendor == c.productCategory ? vendor : "\(vendor) (\(c.productCategory))"
    }

    static func logDisplayName(of c: GCController) -> String {
        let vendor = c.vendorName ?? "Controller"
        return vendor == c.productCategory ? vendor : "\(vendor) (\(c.productCategory))"
    }

    /// Connection/report diagnostics only: a preferred disabled gesture is not a guarantee
    /// that macOS honors it (GCControllerElement); do not infer that a missing input was sent.
    static func homeDiagnostic(_ button: GCControllerButtonInput?) -> String {
        guard let button else { return "unavailable in GameController" }
        return "\(button.isPressed ? "pressed" : "released"), system-bound=\(button.isBoundToSystemGesture), "
            + "preferred-gesture=\(button.preferredSystemGestureState.rawValue)"
    }

    /// Extended gamepads in connection order.
    static var connected: [GCController] {
        GCController.controllers().filter { $0.extendedGamepad != nil }
    }

    /// Guest focus from `fx.progress`: Desktop Mode changes Puck-slot liveness (lizard reports).
    func setGuestFocus(_ focus: GuestFocus) {
        hid.desktopFocus = (focus == .desktop)
    }

    func start() {
        GCController.shouldMonitorBackgroundEvents = true
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] n in
            if let c = n.object as? GCController { log("gamepad connected: \(c.vendorName ?? "?") (\(c.productCategory))") }
            self?.hid.gameControllersChanged()
            self?.assignControllers()
        })
        observers.append(nc.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { [weak self] n in
            if let c = n.object as? GCController { log("gamepad disconnected: \(c.vendorName ?? "?")") }
            self?.hid.gameControllersChanged()
            self?.assignControllers()
        })
        observers.append(nc.addObserver(forName: .GCControllerDidBecomeCurrent, object: nil, queue: .main) { [weak self] _ in
            self?.assignControllers()
        })
        // @Published emits before the property changes: re-read on the next main-queue turn.
        for p in [settings.$controllerID.map { _ in () }.eraseToAnyPublisher(), settings.$additionalPads.map { _ in () }.eraseToAnyPublisher()] {
            subscriptions.append(p.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] in self?.assignControllers() })
        }
        for p in [settings.$padType.map { _ in () }.eraseToAnyPublisher(), settings.$virtualPad.map { _ in () }.eraseToAnyPublisher()] {
            subscriptions.append(p.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] _ in
                guard let self else { return }
                self.hid.matchSteamControllers = self.matchesValveControllers
                self.hid.matchGenericControllers = self.matchesGenericControllers
                self.assignControllers()
            })
        }
        for p in [settings.$virtualPad.map { _ in () }.eraseToAnyPublisher(), settings.$padType.map { _ in () }.eraseToAnyPublisher(),
                  settings.$dualSensePassthrough.map { _ in () }.eraseToAnyPublisher()] {
            subscriptions.append(p.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] in
                self?.reconcileAll()
            })
        }
        for p in [settings.$swapABXY.map { _ in () }.eraseToAnyPublisher(), settings.$stickDeadzone.map { _ in () }.eraseToAnyPublisher()] {
            subscriptions.append(p.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] in
                for s in self?.slots ?? [] { s.refresh() }
            })
        }
        for s in slots {
            s.onServiceChange = { [weak self, index = s.index] firstHIDReady in
                self?.assignControllers(newlyHIDReady: firstHIDReady ? index : nil)
            }
            s.start()
        }
        // The HID device could be another player's DualSense: none is passed through then.
        slots[0].passthroughAllowed = { [weak self] in
            !(self?.slots.dropFirst().contains { $0.controller?.extendedGamepad is GCDualSenseGamepad } ?? false)
        }
        // Each player's raw controller comes from its raw reservation.
        for s in slots {
            let playerIndex = s.index
            s.rawControllerDevice = { [weak self] in self?.assignedRawDevice(for: playerIndex) }
        }
        hid.matchSteamControllers = matchesValveControllers
        hid.matchGenericControllers = matchesGenericControllers
        hid.onChange = { [weak self] in
            self?.assignControllers()
        }
        // Give already-connected GameController controllers players before discovering raw HID.
        assignControllers()
        hid.start()
        GCController.startWirelessControllerDiscovery(completionHandler: nil)
        assignControllers()
    }

    /// The VM was paused (suspend, guest sleep) / runs again.
    func vmPaused(_ paused: Bool) {
        guard paused != hid.vmPaused else { return }
        for s in slots { s.vmPaused(paused) }
        for controller in suppressedStandIns { setStandInWake(controller, enabled: paused) }
        hid.vmPaused = paused
    }

    func guestStopping() {
        hid.stopGuest()
    }

    /// Player `i` can have a controller: player 1 always (before the guest runs too: a button
    /// wakes it), the others with "Additional controllers" on and their guest service up.
    private func usable(_ i: Int) -> Bool {
        i == 0 || (settings.additionalPads && slots[i].serviceReady)
    }

    /// Whether Valve's Steam Controllers are matched (and passed through as themselves).
    private var matchesValveControllers: Bool {
        let t = typeOverride ?? settings.padType
        return t == .auto || t == .steamController
    }

    private var matchesGenericControllers: Bool {
        GenericHIDRouting.enabled(automatic: (typeOverride ?? settings.padType) == .auto, virtualPad: settings.virtualPad)
    }

    /// Reconcile raw HID reservations only on topology/settings changes, never while querying a slot.
    private func updateRawPlayers() {
        // USB, BLE, live Puck slots and generic devices reserve players here; GameController
        // publications of live Puck slots were already taken out of the candidates.
        let hasUSBPublication = GamepadBridge.connected.contains {
            SteamControllerRouting.isUSBStandIn(vendorName: $0.vendorName, productCategory: $0.productCategory)
        }
        let devices = hid.devices.filter {
            if $0.generic { return matchesGenericControllers }
            guard matchesValveControllers, HIDPassthrough.isSteamController($0) else { return false }
            if $0.puckSlot != nil { return rawPlayers[$0.registryID] != nil && HIDPassthrough.isLiveSteamController($0) }
            if HIDPassthrough.isUSBSteamController($0), hasUSBPublication {
                return usbStandInDevice == $0.registryID
            }
            return true
        }.map(\.registryID)
        let available = slots.indices.filter { usable($0) && slots[$0].controller == nil && slots[$0].remote == nil }
        rawPlayers = SteamControllerRouting.rawPlayers(previous: rawPlayers, devices: devices, available: available,
            genericDevices: hid.devices.filter(\.generic).map(\.registryID),
            hidCapable: slots.indices.filter { slots[$0].hidCapable })
    }

    /// The HID device that owns player `index`: USB, BLE, a live Puck slot, or a generic device.
    private func assignedRawDevice(for index: Int) -> HIDPassthrough.Device? {
        guard usable(index), slots[index].remote == nil else { return nil }
        return hid.devices.first { rawPlayers[$0.registryID] == index }
    }

    /// Release then create across every slot so one Steam Controller moving between players never
    /// briefly exists twice in the guest, and the old slot cannot clear the new slot's handler.
    private func reconcileAll() {
        updateRawPlayers()
        for s in slots { s.releaseIfUnwanted() }
        for s in slots { s.reconcile() }
    }

    /// Give the players their controllers. One player: the controller chosen in Settings, else
    /// the first connected (the chosen one is not connected: fall back to it as well). Several:
    /// everybody keeps theirs while it is connected, the chosen one is player 1 when it is there,
    /// and free players get the remaining controllers in connection order.
    private func assignControllers(newlyHIDReady: Int? = nil) {
        let connected = GamepadBridge.connected
        var candidates = connected
        // Moonlight controllers come first: the remote player is the one using SteamOS during a
        // stream (with one usable player, a Mac controller waits until the stream ends).
        remotePlayers = remotePlayers.filter { remotePads[$0.key] != nil && usable($0.value) }
        for number in remotePads.keys.sorted() where remotePlayers[number] == nil {
            if let player = slots.indices.first(where: { usable($0) && !remotePlayers.values.contains($0) }) {
                remotePlayers[number] = player
            }
        }
        for slot in slots {
            let number = remotePlayers.first { $0.value == slot.index }?.key
            slot.setRemote(number.flatMap { remotePads[$0] })
            slot.remoteRumble = { [weak self] low, high in
                if let number { self?.remoteRumble?(number, low, high) }
            }
        }
        usbStandInDevice = nil
        var usbStandIn: GCController?
        let usbDevices = hid.devices.filter(HIDPassthrough.isUSBSteamController).map(\.registryID)
        let usbPublications = connected.indices.filter {
            SteamControllerRouting.isUSBStandIn(vendorName: connected[$0].vendorName,
                                                productCategory: connected[$0].productCategory)
        }
        if matchesValveControllers, settings.virtualPad,
           let match = SteamControllerRouting.usbStandIn(devices: usbDevices, controllers: usbPublications) {
            let standIn = connected[match.controller]
            let current = slots.first { $0.controller === standIn }?.index
            let available = slots.indices.filter { i in
                usable(i) && slots[i].hidCapable && slots[i].remote == nil
                    && (slots[i].controller == nil || slots[i].controller === standIn)
                    && !rawPlayers.contains { $0.key != match.device && $0.value == i }
            }
            if let player = SteamControllerRouting.usbHandoffPlayer(
                current: current, reserved: rawPlayers[match.device], available: available) {
                // Transfer the existing player before assigning other GC controllers. Only this
                // publication is removed, and only while its HID can actually own that player.
                for slot in slots where slot.controller === standIn { slot.setController(nil) }
                rawPlayers[match.device] = player
                usbStandInDevice = match.device
                usbStandIn = standIn
                candidates.removeAll { $0 === standIn }
            }
        }
        let singlePlayer = !slots.indices.dropFirst().contains(where: usable)
        let puckDevices = matchesValveControllers && settings.virtualPad
            ? hid.devices.filter { $0.puckSlot != nil && HIDPassthrough.isLiveSteamController($0) }.map(\.registryID) : []
        let puckPublications = connected.indices.filter {
            SteamControllerRouting.isPuckPublication(vendorName: connected[$0].vendorName,
                                                     productCategory: connected[$0].productCategory)
        }
        let occupants = slots.map { slot in connected.firstIndex { $0 === slot.controller } }
        let activeNonPuck = hid.devices.filter { $0.puckSlot == nil }.map(\.registryID)
        let availableForPuck = slots.indices.filter { i in
            usable(i) && slots[i].hidCapable && slots[i].remote == nil
                && !rawPlayers.contains { $0.value == i && activeNonPuck.contains($0.key) }
        }
        let handoffs = SteamControllerRouting.puckHandoffs(devices: puckDevices, publications: puckPublications,
            players: occupants, available: availableForPuck, previous: rawPlayers,
            selectedSingle: singlePlayer ? puckPublications.first { GamepadBridge.identifier(of: connected[$0]) == settings.controllerID } : nil,
            newlyReady: newlyHIDReady)
        let suppressed = handoffs.suppressed.map { connected[$0] } + (usbStandIn.map { [$0] } ?? [])
        if hid.vmPaused {
            for controller in suppressedStandIns where !suppressed.contains(where: { $0 === controller }) {
                setStandInWake(controller, enabled: false)
            }
        }
        for id in puckDevices { rawPlayers[id] = handoffs.raw[id] }
        for player in handoffs.raw.values { slots[player].setController(nil) }
        for controller in suppressed {
            for slot in slots where slot.controller === controller { slot.setController(nil) }
            candidates.removeAll { $0 === controller }
        }
        updateRawPlayers()
        let genericDevices = hid.devices.filter(\.generic).map(\.registryID)
        func available(_ index: Int) -> Bool {
            !remotePlayers.values.contains(index)
                && SteamControllerRouting.availableControllerPlayer(index, rawPlayers: rawPlayers, genericDevices: genericDevices)
        }
        let chosen = settings.controllerID.isEmpty ? nil
            : candidates.first { GamepadBridge.identifier(of: $0) == settings.controllerID }
        var next = [GCController?](repeating: nil, count: slots.count)
        if singlePlayer {
            if available(0) { next[0] = chosen ?? candidates.first }
        } else {
            for (i, s) in slots.enumerated() where usable(i) && available(i) {
                if let c = s.controller, candidates.contains(where: { $0 === c }) { next[i] = c }
            }
            // Two controllers of one model have the same identifier: player 1 keeps a matching one.
            if let chosen, available(0), next[0].map(GamepadBridge.identifier(of:)) != settings.controllerID {
                if let j = next.firstIndex(where: { $0 === chosen }) { next[j] = next[0] }
                next[0] = chosen
            }
            for i in slots.indices where usable(i) && available(i) && next[i] == nil {
                next[i] = candidates.first { c in !next.contains { $0 === c } }
            }
        }
        // A controller that changes players leaves the old one first (one input handler each).
        for (i, s) in slots.enumerated() where s.controller != nil && s.controller !== next[i]
            && next.contains(where: { $0 === s.controller }) {
            s.setController(nil)
        }
        for (i, s) in slots.enumerated() { s.setController(next[i]) }
        if hid.vmPaused {
            for controller in suppressed where !suppressedStandIns.contains(where: { $0 === controller }) {
                setStandInWake(controller, enabled: true)
            }
        }
        suppressedStandIns = suppressed
        // Preserve raw HID reservations while filling free players, then route every HID kind.
        reconcileAll()
        let players = Dictionary(uniqueKeysWithValues: slots.compactMap { s in s.controller.map { (ObjectIdentifier($0), s.index + 1) } })
        if players != GamepadBridge.players {
            GamepadBridge.players = players
            NotificationCenter.default.post(name: .gamepadPlayersChanged, object: nil)
        }
    }

    private static func axis(_ v: Float) -> Int32 {
        Int32((max(-1, min(1, v)) * 32767).rounded())
    }

    /// Radial deadzone `dz` (0..1), rescaled so the stick still reaches full deflection.
    static func deadzoned(_ x: Float, _ y: Float, _ dz: Float) -> (Float, Float) {
        guard dz > 0 else { return (x, y) }
        let m = (x * x + y * y).squareRoot()
        guard m > dz else { return (0, 0) }
        let scale = min(1, (m - dz) / (1 - dz)) / m
        return (x * scale, y * scale)
    }

    /// The guest pad's state for this controller state. GameController names the face buttons
    /// by position (A south, B east, X west, Y north), like the guest's codes for a Sony pad; xpad
    /// reports Xbox X (west) as BTN_X (= BTN_NORTH's code) and Y (north) as BTN_Y (= BTN_WEST's).
    static func read(_ p: GCExtendedGamepad, as pad: GuestPad, swapABXY: Bool, deadzone: Float) -> PadState {
        var s = PadState()
        let (south, east) = swapABXY ? (p.buttonB, p.buttonA) : (p.buttonA, p.buttonB)
        let (west, north) = swapABXY ? (p.buttonY, p.buttonX) : (p.buttonX, p.buttonY)
        s.buttons[BTN.SOUTH] = south.isPressed
        s.buttons[BTN.EAST] = east.isPressed
        if pad.sony {
            s.buttons[BTN.WEST] = west.isPressed
            s.buttons[BTN.NORTH] = north.isPressed
            s.buttons[BTN.TL2] = p.leftTrigger.isPressed
            s.buttons[BTN.TR2] = p.rightTrigger.isPressed
        } else {
            s.buttons[BTN.NORTH] = west.isPressed
            s.buttons[BTN.WEST] = north.isPressed
        }
        s.buttons[BTN.TL] = p.leftShoulder.isPressed
        s.buttons[BTN.TR] = p.rightShoulder.isPressed
        s.buttons[BTN.SELECT] = p.buttonOptions?.isPressed ?? false
        s.buttons[BTN.START] = p.buttonMenu.isPressed
        s.buttons[BTN.MODE] = p.buttonHome?.isPressed ?? false
        s.buttons[BTN.THUMBL] = p.leftThumbstickButton?.isPressed ?? false
        s.buttons[BTN.THUMBR] = p.rightThumbstickButton?.isPressed ?? false
        // xpad and hid-playstation report Y axes inverted relative to GameController (up = negative).
        let l = deadzoned(p.leftThumbstick.xAxis.value, p.leftThumbstick.yAxis.value, deadzone)
        let r = deadzoned(p.rightThumbstick.xAxis.value, p.rightThumbstick.yAxis.value, deadzone)
        s.axes[ABS.X] = axis(l.0)
        s.axes[ABS.Y] = -axis(l.1)
        s.axes[ABS.RX] = axis(r.0)
        s.axes[ABS.RY] = -axis(r.1)
        s.axes[ABS.Z] = Int32((max(0, min(1, p.leftTrigger.value)) * 255).rounded())
        s.axes[ABS.RZ] = Int32((max(0, min(1, p.rightTrigger.value)) * 255).rounded())
        let d = p.dpad
        s.axes[ABS.HAT0X] = d.left.isPressed ? -1 : (d.right.isPressed ? 1 : 0)
        s.axes[ABS.HAT0Y] = d.up.isPressed ? -1 : (d.down.isPressed ? 1 : 0)
        return s
    }

    static func read(_ p: RemotePad, as pad: GuestPad, swapABXY: Bool, deadzone: Float) -> PadState {
        var s = rest(pad)
        let flags = p.buttons & p.supportedButtons
        func down(_ bit: UInt32) -> Bool { flags & bit != 0 }
        s.buttons[BTN.SOUTH] = down(swapABXY ? 0x2000 : 0x1000)
        s.buttons[BTN.EAST] = down(swapABXY ? 0x1000 : 0x2000)
        s.buttons[pad.sony ? BTN.WEST : BTN.NORTH] = down(swapABXY ? 0x8000 : 0x4000)
        s.buttons[pad.sony ? BTN.NORTH : BTN.WEST] = down(swapABXY ? 0x4000 : 0x8000)
        for (code, bit): (UInt16, UInt32) in [(BTN.TL, 0x100), (BTN.TR, 0x200), (BTN.SELECT, 0x20),
                                            (BTN.START, 0x10), (BTN.MODE, 0x400),
                                            (BTN.THUMBL, 0x40), (BTN.THUMBR, 0x80)] {
            s.buttons[code] = down(bit)
        }
        if pad.sony {
            s.buttons[BTN.TL2] = p.leftTrigger > 0
            s.buttons[BTN.TR2] = p.rightTrigger > 0
        }
        let l = deadzoned(max(-1, Float(p.leftX) / 32767), max(-1, Float(p.leftY) / 32767), deadzone)
        let r = deadzoned(max(-1, Float(p.rightX) / 32767), max(-1, Float(p.rightY) / 32767), deadzone)
        s.axes[ABS.X] = axis(l.0); s.axes[ABS.Y] = -axis(l.1)
        s.axes[ABS.RX] = axis(r.0); s.axes[ABS.RY] = -axis(r.1)
        s.axes[ABS.Z] = Int32(p.leftTrigger); s.axes[ABS.RZ] = Int32(p.rightTrigger)
        s.axes[ABS.HAT0X] = down(4) ? -1 : (down(8) ? 1 : 0)
        s.axes[ABS.HAT0Y] = down(1) ? -1 : (down(2) ? 1 : 0)
        return s
    }

    /// --input-selftest: pads for players 1 and 2 even without controllers (player 2 if the guest
    /// serves its port), each presses/releases A and pushes the left stick right, then returns to
    /// rest.
    func injectTestSequence() {
        for s in slots.prefix(2) where s.index == 0 || s.serviceReady { s.injectTestSequence() }
    }

    /// Shared by `pad state` and the opt-in launcher-log attachment. Main thread only.
    func diagnosticLines() -> [String] {
        var lines = ["Controller settings: pad=\((typeOverride ?? settings.padType).rawValue), "
            + "virtual=\(settings.virtualPad), DualSense passthrough=\(settings.dualSensePassthrough), "
            + "stick deadzone=\(settings.stickDeadzone)% (uinput only)"]
        for s in slots where s.index == 0 || s.serviceReady || s.controller != nil { lines.append(s.stateLine) }
        let steam = hid.devices.filter(HIDPassthrough.isSteamController).count
        let generic = hid.devices.filter(\.generic).count
        lines.append("HID DualSenses \(hid.devices.count - steam - generic), Steam Controllers \(steam), generic controllers \(generic)")
        for d in hid.devices where d.generic {
            let player = rawPlayers[d.registryID].map { String($0 + 1) } ?? "none (no usable free player)"
            lines.append(String(format: "generic HID %04x:%04x", d.identity.vendor, d.identity.product)
                + " \(d.identity.name), registry \(d.registryID), player \(player)")
        }
        lines += hid.diagnosticLines()
        return lines
    }

    /// --control-fifo `pad on|off|test [<player>]`, `pad state` (DebugControl).
    func control(_ args: [String]) {
        let usage = "control: pad on|off|test [1…\(slots.count)] | state"
        guard let player = args.count > 1 ? Int(args[1]) : 1, slots.indices.contains(player - 1) else { log(usage); return }
        let slot = slots[player - 1]
        switch args.first {
        case "on", "off":
            slot.setTestPad(args.first == "on")
        case "test":
            slot.injectTestSequence()
        case "state":
            for line in diagnosticLines() { log("control: \(line)") }
        default:
            log(usage)
        }
    }
}

extension Notification.Name {
    /// GamepadBridge.players changed.
    static let gamepadPlayersChanged = Notification.Name("GamepadBridgePlayersChanged")
}
