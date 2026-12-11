import Combine
import Darwin
import Foundation
import GameController

/// One of the guest's gamepads: player `index` + 1, over its own PadPort. Fed from the
/// GameController.framework extended gamepad GamepadBridge gave it (Xbox, DualSense, DualShock,
/// MFi, ...), whose actuators play its rumble; a DualSense (player 1) or a Steam Controller (any
/// usable player) can instead be passed through as itself (HIDPassthrough): its raw reports both
/// ways, so SteamOS drives touchpad, motion sensors, lights, rumble and triggers itself. The
/// guest's pad comes and goes with the controller and changes kind with it. Main thread only.
final class PadSlot {
    let index: Int
    private let port: PadPort
    private let settings: LauncherSettings
    /// `--pad` for this run (wins over the setting).
    private let typeOverride: LauncherSettings.PadType?
    /// The Mac's supported raw HID controllers.
    private let hid: HIDPassthrough?
    private(set) var controller: GCController?
    private(set) var remote: GamepadBridge.RemotePad?
    var remoteRumble: ((_ lowFrequency: UInt16, _ highFrequency: UInt16) -> Void)?
    /// The uinput pad the guest has (created over the port), nil = none.
    private var guestPad: GuestPad?
    /// The controller the guest has as itself (a uhid device), nil = none.
    private var guestHID: HIDPassthrough.Device?
    /// What the guest last got (or, without a uinput pad, the controller's last state).
    private var state = GamepadBridge.PadState()
    /// The guest's service of this port said `hello`: it can create a pad.
    private(set) var serviceReady = false
    /// ... and `caps hid`: it can create a uhid device.
    private(set) var hidCapable = false
    /// --input-selftest, control `pad on`: a pad even without a controller.
    private var testPad = false
    private var paused = false
    private let rumble = Rumble()
    /// Input reports sent to the guest since the passed-through device was created.
    private var hidInputs = 0
    /// While the VM is paused (suspended, guest asleep): called before anything is sent, with
    /// whether a button went down; true = keep it from the guest (a press may wake it).
    var intercept: ((_ buttonPressed: Bool) -> Bool)?
    /// `hello` or `caps hid`; true only when this port first advertises HID capability.
    var onServiceChange: ((_ firstHIDReady: Bool) -> Void)?
    private var advertisedHID = false
    /// Whether a DualSense may be passed through now (GamepadBridge).
    var passthroughAllowed: () -> Bool = { true }
    /// The Steam Controller or generic HID assigned to this player by GamepadBridge.
    var rawControllerDevice: () -> HIDPassthrough.Device? = { nil }

    /// What the guest has (or should have) as its gamepad.
    private enum GuestDevice: Equatable {
        case pad(GuestPad)
        case hid(HIDPassthrough.Device)

        static func == (a: GuestDevice, b: GuestDevice) -> Bool {
            switch (a, b) {
            case let (.pad(x), .pad(y)): return x == y
            case let (.hid(x), .hid(y)): return x === y
            default: return false
            }
        }

        var title: String {
            switch self {
            case .pad(let p): return p.logTitle
            case .hid(let d): return "\(d.identity.name) (passed through)"
            }
        }
    }

    init(index: Int, port: PadPort, settings: LauncherSettings, typeOverride: LauncherSettings.PadType?, hid: HIDPassthrough?) {
        self.index = index
        self.port = port
        self.settings = settings
        self.typeOverride = typeOverride
        self.hid = hid
    }

    /// Log prefix: "gamepad" for player 1, "gamepad 2" ... for the others.
    private var tag: String { index == 0 ? "gamepad" : "gamepad \(index + 1)" }

    func start() {
        port.start { [weak self] line in self?.guestLine(line) }
    }

    /// The VM was paused (suspend, guest sleep) / runs again: no rumble or reports while nothing
    /// runs (a passed-through DualSense's next report carries its whole state again).
    func vmPaused(_ paused: Bool) {
        self.paused = paused
        rumble.paused = paused
        if paused && remote != nil { remoteRumble?(0, 0) }
    }

    func hidInput(_ report: UnsafeBufferPointer<UInt8>) {
        guard let device = guestHID, !paused, let first = report.first else { return }
        let reportID = GenericHIDRouting.reportID(numbered: device.numbered, firstByte: first)
        if port.sendLatest("hid-input " + HIDPassthrough.hex(report), reportID: reportID) {
            hidInputs += 1
            if hidInputs == 1 { log("\(tag): first input report to SteamOS: id 0x\(String(report[0], radix: 16)), \(report.count) bytes") }
        }
    }

    private func guestLine(_ line: String) {
        let w = line.split(separator: " ")
        if w == ["hello"] {
            // A (re)started service has no pad: create it again (`caps hid` follows a new one).
            log("\(tag): the guest's pad service is ready")
            serviceReady = true
            hidCapable = false
            if let d = guestHID { hid?.deactivate(d, owner: self) }
            guestPad = nil
            guestHID = nil
            rumble.set(strong: 0, weak: 0)
            onServiceChange?(false)
            reconcile()
        } else if w == ["caps", "hid"] {
            hidCapable = true
            let firstHIDReady = !advertisedHID
            advertisedHID = true
            onServiceChange?(firstHIDReady)
            reconcile()
        } else if w.count == 3, w[0] == "rumble", let strong = UInt16(w[1]), let weak = UInt16(w[2]) {
            if let remote {
                if !paused && remote.capabilities & 2 != 0 { remoteRumble?(strong, weak) }
            } else {
                rumble.set(strong: strong, weak: weak)
            }
        } else if w.count == 3, w[0] == "hid-output", let type = HIDPassthrough.ReportType(rawValue: String(w[1])),
                  let data = HIDPassthrough.unhex(w[2]) {
            if let d = guestHID { hid?.setReport(d, type: type, data: data) }
        } else if w.count == 4, w[0] == "hid-get", let id = UInt32(w[1]),
                  let type = HIDPassthrough.ReportType(rawValue: String(w[2])), let rnum = UInt8(w[3]) {
            // The guest's driver waits (up to 5 s) for an answer: always give one.
            guard let d = guestHID, let hid else { port.send("hid-get-reply \(id) \(ENODEV)"); return }
            hid.getReport(d, type: type, id: rnum) { [weak self, tag] r in
                switch r {
                case .success(let data): self?.port.send("hid-get-reply \(id) 0 \(HIDPassthrough.hex(data))")
                case .failure(let e):
                    log("\(tag): \(type.rawValue) report \(rnum) for SteamOS: \(HIDPassthrough.describe(e.code))")
                    self?.port.send("hid-get-reply \(id) \(EIO)")
                }
            }
        } else if w.count == 4, w[0] == "hid-set", let id = UInt32(w[1]),
                  let type = HIDPassthrough.ReportType(rawValue: String(w[2])), let data = HIDPassthrough.unhex(w[3]) {
            guard let d = guestHID, let hid else { port.send("hid-set-reply \(id) \(ENODEV)"); return }
            hid.setReport(d, type: type, data: data) { [weak self] r in
                self?.port.send("hid-set-reply \(id) \(r == kIOReturnSuccess ? 0 : EIO)")
            }
        } else {
            log("\(tag): unknown line \"\(line)\" on \(port.name)")
        }
    }

    /// The controller that drives this player's pad from now on (nil: none).
    func setController(_ next: GCController?) {
        if next === controller { return }
        controller?.extendedGamepad?.valueChangedHandler = nil
        controller?.extendedGamepad?.buttonHome?.pressedChangedHandler = nil
        controller = next
        rumble.attach(next)
        if let c = next, let pad = c.extendedGamepad {
            log("\(tag) active: \(GamepadBridge.logDisplayName(of: c))")
            // Keep the Home/PS button for the guest (Steam button) instead of macOS.
            pad.buttonHome?.preferredSystemGestureState = .disabled
            pad.buttonOptions?.preferredSystemGestureState = .disabled
            pad.buttonMenu.preferredSystemGestureState = .disabled
            // STEAMAC-4Y: distinguish a missing/consumed Home input from a profile callback
            // or guest delivery problem. The reported pad is a DualShock 4, not passthrough.
            log("\(tag): Home/PS \(GamepadBridge.homeDiagnostic(pad.buttonHome))")
            pad.buttonHome?.pressedChangedHandler = { [weak self] button, _, pressed in
                guard let self else { return }
                log("\(self.tag): Home/PS button callback \(pressed ? "pressed" : "released"), "
                    + GamepadBridge.homeDiagnostic(button))
            }
            pad.valueChangedHandler = { [weak self] pad, element in
                guard let self else { return }
                if element === pad.buttonHome {
                    log("\(self.tag): Home/PS profile callback, \(GamepadBridge.homeDiagnostic(pad.buttonHome)); "
                        + self.stateLine)
                }
                self.update(from: pad)
            }
        } else {
            log("\(tag): none connected")
        }
        // GamepadBridge.reconcileAll() after every assignment creates/releases pads: doing it
        // here per slot would briefly put one Steam Controller on two players while it moves.
        if let pad = guestPad {
            // Same pad, another controller: release what the previous one held.
            apply(GamepadBridge.rest(pad))
            refresh()
        }
    }

    func setRemote(_ next: GamepadBridge.RemotePad?) {
        let changed = remote?.number != next?.number || remote?.kind != next?.kind
        if changed, let pad = guestPad { apply(GamepadBridge.rest(pad)) }
        remote = next
        refresh()
    }

    /// What the guest should have: nothing without a controller or with "Virtual controller"
    /// off; the DualSense itself while it drives a DualSense pad and "Pass the DualSense through"
    /// is on (and the guest's service takes uhid devices); else a uinput pad of the kind from
    /// "Appears in SteamOS as" (`--pad`), Automatic = the controller's.
    private func wanted() -> (device: GuestDevice, why: String)? {
        guard settings.virtualPad else { return nil }
        if let remote { return (.pad(remote.kind), "Moonlight controller \(remote.number + 1)") }
        let type = typeOverride ?? settings.padType
        // A Steam Controller goes through in Automatic / Steam Controller; a generic HID that
        // GameController does not publish goes through in Automatic only. USB, BLE, live Puck
        // slots and generic devices reserve free players (`rawPlayers`).
        if hidCapable, let d = rawControllerDevice(),
           type == .auto || (type == .steamController && !d.generic) {
            return (.hid(d), type == .auto ? "automatic, \(d.generic ? "generic HID controller" : "Steam Controller")" : (typeOverride == nil ? "setting" : "--pad"))
        }
        guard controller != nil || testPad else { return nil }
        let pad: GuestPad, why: String
        switch type {
        case .steamController: (pad, why) = (.xbox360, "no Steam Controller, another controller")
        case .xbox360: (pad, why) = (.xbox360, typeOverride == nil ? "setting" : "--pad")
        case .dualSense: (pad, why) = (.dualSense, typeOverride == nil ? "setting" : "--pad")
        case .dualShock4: (pad, why) = (.dualShock4, typeOverride == nil ? "setting" : "--pad")
        case .auto:
            guard let c = controller else { return (.pad(.xbox360), "automatic, no controller") }
            (pad, why) = (GuestPad.matching(c), "automatic, like \(GamepadBridge.logDisplayName(of: c))")
        }
        // GameController does not say which HID device a controller is: with several DualSenses
        // connected, the first one found is passed through, and none once two players have one
        // (`passthroughAllowed`: the device could be the other player's).
        if index == 0, pad == .dualSense, settings.dualSensePassthrough, hidCapable, passthroughAllowed(),
           controller?.extendedGamepad is GCDualSenseGamepad, let d = hid?.devices.first(where: { !$0.generic && !HIDPassthrough.isSteamController($0) }) {
            return (.hid(d), why)
        }
        return (.pad(pad), why)
    }

    private var current: GuestDevice? {
        guestHID.map { .hid($0) } ?? guestPad.map { .pad($0) }
    }

    /// Release the guest's current pad/device when it is no longer what `wanted()` asks for.
    /// GamepadBridge runs this on every slot before `reconcile()` so a Steam Controller moving to
    /// a lower player is removed once before the new slot creates it (no two uhid copies).
    func releaseIfUnwanted() {
        guard serviceReady else { return }
        let want = wanted()
        guard want?.device != current else { return }
        if let old = current {
            port.send("remove")
            log("\(tag): removed the \(old.title) from SteamOS")
        }
        if let d = guestHID { hid?.deactivate(d, owner: self) }
        guestPad = nil
        guestHID = nil
        rumble.set(strong: 0, weak: 0)
    }

    /// Create the guest's pad to match `wanted()` (call `releaseIfUnwanted()` first when several
    /// slots may shuffle one HID device between them).
    func reconcile() {
        guard serviceReady else { return }
        let want = wanted()
        guard want?.device != current else { return }
        releaseIfUnwanted()
        guard let want else { return }
        switch want.device {
        case .pad(let pad):
            guard port.send(pad.createLine) else {
                log("\(tag): cannot write to \(port.name)")
                return
            }
            guestPad = pad
            log("\(tag): SteamOS sees a \(pad.logTitle) (\(want.why))")
            // The new device is at rest; send the controller's current state.
            state = GamepadBridge.rest(pad)
            refresh()
        case .hid(let d):
            guard port.send(d.identity.createLine) else {
                log("\(tag): cannot write to \(port.name)")
                return
            }
            guestHID = d
            hidInputs = 0
            hid?.activate(d, owner: self) { [weak self] report in self?.hidInput(report) }
            log("\(tag): SteamOS sees the \(d.identity.name) itself, passed through (\(want.why))")
        }
    }

    /// Swap / deadzone changed, new pad: resend the current state with the current mapping.
    func refresh() {
        if let remote {
            apply(GamepadBridge.read(remote, as: guestPad ?? remote.kind, swapABXY: settings.swapABXY,
                                     deadzone: Float(settings.stickDeadzone) / 100))
        } else if let pad = controller?.extendedGamepad {
            update(from: pad)
        }
    }

    private func update(from pad: GCExtendedGamepad) {
        apply(GamepadBridge.read(pad, as: guestPad ?? .xbox360, swapABXY: settings.swapABXY,
                                 deadzone: Float(settings.stickDeadzone) / 100))
    }

    private func apply(_ next: GamepadBridge.PadState) {
        let pressed = next.buttons.contains { $0.value && state.buttons[$0.key] != true }
        if let intercept, intercept(pressed) {
            // Nothing is queued for the paused guest; `state` stays what the guest last got, so
            // the first change after the wake sends the difference (a tapped wake button: none).
            return
        }
        guard let pad = guestPad else {
            state = next
            return
        }
        var events: [String] = []
        for c in pad.buttonCodes where next.buttons[c] != state.buttons[c] {
            events.append("\(EV.KEY):\(c):\(next.buttons[c] == true ? 1 : 0)")
        }
        for a in GamepadBridge.axisCodes where next.axes[a] != state.axes[a] {
            events.append("\(EV.ABS):\(a):\(next.axes[a] ?? 0)")
        }
        let homeChanged = next.buttons[BTN.MODE] != state.buttons[BTN.MODE]
        state = next
        if !events.isEmpty {
            let accepted = port.send("ev " + events.joined(separator: " "))
            if homeChanged {
                log("\(tag): Home/PS \(next.buttons[BTN.MODE] == true ? "pressed" : "released") "
                    + (accepted ? "queued for SteamOS" : "dropped before pad port"))
            }
        }
    }

    /// A pad even without a controller (--input-selftest, control `pad on`) / only with one again.
    func setTestPad(_ on: Bool) {
        testPad = on
        reconcile()
    }

    /// --input-selftest: a pad even without a controller, press/release A and push the left stick
    /// right, then return to rest.
    func injectTestSequence() {
        setTestPad(true)
        guard guestPad != nil else {
            log("input selftest: no guest pad (the guest's \(port.name) service has not said hello)")
            return
        }
        var s = state
        s.buttons[BTN.SOUTH] = true
        s.axes[ABS.X] = 32767
        apply(s)
        s.buttons[BTN.SOUTH] = false
        s.axes[ABS.X] = 0
        apply(s)
    }

    /// control `pad state`: the guest pad, its service, the controller and the last rumble.
    var stateLine: String {
        "pad \(index == 0 ? "" : "\(index + 1) ")\(current?.title ?? "none"), service \(serviceReady ? "ready" : "not ready")\(hidCapable ? " (hid)" : ""), "
            + "controller \(controller.map(GamepadBridge.logDisplayName(of:)) ?? "none"), rumble \(rumble.level.strong) \(rumble.level.weak)"
            + ", Home/PS \(GamepadBridge.homeDiagnostic(controller?.extendedGamepad?.buttonHome))"
            + ", hid inputs \(hidInputs)"
    }
}
