import Combine
import Darwin
import Foundation
import GameController

/// The gamepad SteamOS sees, created by the guest's fx-pad service as a uinput device (PadPort):
/// the identity and capabilities the real controller's kernel driver exposes, so SDL's GUID-based
/// mapping (bus, vendor, product, version) and Steam recognise it, plus FF_RUMBLE (Rumble):
/// - xbox360: drivers/input/joystick/xpad.c, XTYPE_XBOX360 (dpad as hat, triggers as axes);
/// - dualSense / dualShock4: hid-playstation / hid-sony for a USB pad (version 0x8111, face
///   buttons by position, digital L2/R2 besides ABS_Z/ABS_RZ) — SDL's
///   030000004c050000{e60c,cc09}000011810000 mappings; Steam shows PlayStation glyphs.
///   Touchpad, gyro, lightbar and adaptive triggers are HID features this evdev device lacks
///   (a DualSense passed through as itself has them: HIDPassthrough).
enum GuestPad: Equatable {
    case xbox360, dualSense, dualShock4

    var sony: Bool { self != .xbox360 }

    var title: String {
        switch self {
        case .xbox360: return String(localized: "Xbox 360 controller")
        case .dualSense: return "DualSense"
        case .dualShock4: return "DualShock 4"
        }
    }

    var logTitle: String {
        switch self {
        case .xbox360: return "Xbox 360 controller"
        case .dualSense: return "DualSense"
        case .dualShock4: return "DualShock 4"
        }
    }

    var identity: (name: String, bus: UInt16, vendor: UInt16, product: UInt16, version: UInt16) {
        switch self {
        case .xbox360: return ("Microsoft X-Box 360 pad", BUS.USB, 0x045e, 0x028e, 0x0114)
        case .dualSense: return ("Sony Interactive Entertainment DualSense Wireless Controller", BUS.USB, 0x054c, 0x0ce6, 0x8111)
        case .dualShock4: return ("Sony Interactive Entertainment Wireless Controller", BUS.USB, 0x054c, 0x09cc, 0x8111)
        }
    }

    /// Evdev key codes the device advertises. xpad: X/Y as BTN_X/BTN_Y. hid-playstation /
    /// hid-sony: the same codes by position (square BTN_WEST, triangle BTN_NORTH) plus digital
    /// L2/R2 next to the analog triggers.
    var buttonCodes: [UInt16] {
        let common = [BTN.SOUTH, BTN.EAST, BTN.NORTH, BTN.WEST, BTN.TL, BTN.TR,
                      BTN.SELECT, BTN.START, BTN.MODE, BTN.THUMBL, BTN.THUMBR]
        return sony ? common + [BTN.TL2, BTN.TR2] : common
    }

    /// Axes (the same for all three): sticks, analog triggers, the dpad as a hat.
    static let axes: [(code: UInt16, info: AbsAxis)] = {
        let stick = AbsAxis(min: -32768, max: 32767, fuzz: 16, flat: 128)
        let trigger = AbsAxis(min: 0, max: 255)
        let hat = AbsAxis(min: -1, max: 1)
        return [(ABS.X, stick), (ABS.Y, stick), (ABS.Z, trigger), (ABS.RX, stick), (ABS.RY, stick),
                (ABS.RZ, trigger), (ABS.HAT0X, hat), (ABS.HAT0Y, hat)]
    }()

    /// fx.pad `create <bus> <vendor> <product> <version> <keys> <axes> <name>`.
    var createLine: String {
        let id = identity
        let keys = buttonCodes.map(String.init).joined(separator: ",")
        let axes = GuestPad.axes.map { "\($0.code):\($0.info.min):\($0.info.max):\($0.info.fuzz):\($0.info.flat)" }
            .joined(separator: ",")
        return String(format: "create %04x %04x %04x %04x ", id.bus, id.vendor, id.product, id.version)
            + "\(keys) \(axes) \(id.name)"
    }

    /// Automatic: the same kind as the controller (its GameController profile).
    static func matching(_ c: GCController) -> GuestPad {
        switch c.extendedGamepad {
        case is GCDualSenseGamepad: return .dualSense
        case is GCDualShockGamepad: return .dualShock4
        default: return .xbox360
        }
    }
}

/// A player's virtio-console port (`fx.pad`, `fx.pad2`, …) to the guest's root service fx-pad
/// (`fx-progress-agent pad`, guest/progress-agent/src/pad.rs; fx-pad@ for the further players),
/// which owns that player's gamepad as a uinput device or, for a passed-through DualSense, a uhid
/// device:
///   host → guest  `create <bus> <vendor> <product> <version> <keys> <axes> <name>` (GuestPad),
///                 `hid-create <bus> <vendor> <product> <version> <country> <descriptor> <name>`
///                 (HIDPassthrough), `remove`, `ev <type>:<code>:<value> …` (one input frame),
///                 `hid-input <report>`, `hid-get-reply <id> <err> [<report>]`, `hid-set-reply <id> <err>`
///   guest → host  `hello` (the service started, without a pad), `caps hid` (it takes `hid-create`),
///                 `rumble <strong> <weak>` (0…65535), `hid-output <type> <report>`,
///                 `hid-get <id> <type> <rnum>`, `hid-set <id> <type> <report>`
/// Reports are hex, report ID first. Main thread only.
final class PadPort {
    static let name = "fx.pad"
    /// Player 1's is `fx.pad` (what guest layers with a single pad serve), the others' `fx.pad2`, ….
    static func name(player index: Int) -> String { index == 0 ? name : "\(name)\(index + 1)" }
    let name: String
    /// Handed to libkrun: guest → host data is written here.
    let guestOutputFd: Int32
    /// Handed to libkrun: host → guest data is read from here.
    let guestInputFd: Int32
    private let readFd: Int32
    private let writeFd: Int32
    /// Bytes the pipe has not taken yet, whole lines in order. Beyond `maxPending` (the guest
    /// stopped reading) everything waiting is dropped and lines start clean again.
    private var pending: [UInt8] = []
    /// One newest input per report ID: a state report must not replace a lizard key-up or
    /// wireless Disconnect. Ordered commands promote these reports before appending a barrier.
    private var latest: [UInt8: [UInt8]] = [:]
    private var latestOrder: [UInt8] = []
    private var latestBytes = 0
    private static let maxPending = 256 * 1024
    private var writable: DispatchSourceWrite?
    private var writableArmed = false
    private var reader: DispatchSourceRead?

    init(player index: Int = 0) throws {
        name = PadPort.name(player: index)
        var out: [Int32] = [0, 0], inp: [Int32] = [0, 0]
        guard pipe(&out) == 0, pipe(&inp) == 0 else { throw OptionError("pipe: \(String(cString: strerror(errno)))") }
        readFd = out[0]; guestOutputFd = out[1]
        guestInputFd = inp[0]; writeFd = inp[1]
        for fd in out + inp { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
        // Never block the main thread if the guest stops reading: unwritten bytes wait in
        // `pending` and go out when the pipe has room.
        _ = fcntl(writeFd, F_SETFL, fcntl(writeFd, F_GETFL) | O_NONBLOCK)
    }

    deinit {
        // Cancellation owns descriptors, so an in-flight handler cannot read/write a reused fd.
        if let reader { reader.cancel() } else { Darwin.close(readFd) }
        if let s = writable {
            s.setEventHandler {}
            // libdispatch must never release a suspended source.
            if !writableArmed { s.resume() }
            s.cancel()
        } else {
            Darwin.close(writeFd)
        }
        Darwin.close(guestOutputFd)
        Darwin.close(guestInputFd)
    }

    /// One host → guest line, after everything queued before it; false if it had to be dropped.
    @discardableResult
    func send(_ line: String) -> Bool {
        let bytes = Array((line + "\n").utf8)
        // A remove/create or feature reply is a barrier: older input belongs before it,
        // never after the next device has been created on the same port.
        promoteLatest()
        if pending.count + bytes.count > PadPort.maxPending {
            pending.removeAll()
            if bytes.count > PadPort.maxPending { return false }
            // A dropped partial line would merge with the next one: a newline ends it.
            pending.append(UInt8(ascii: "\n"))
        }
        pending += bytes
        flush()
        return true
    }

    /// Full-state input: replace only an unsent report with the same ID. Commands use send().
    @discardableResult
    func sendLatest(_ line: String, reportID: UInt8) -> Bool {
        let bytes = Array((line + "\n").utf8)
        if bytes.count > PadPort.maxPending { return false }
        if !pending.isEmpty {
            let previousSize = latest[reportID]?.count ?? 0
            guard pending.count + latestBytes - previousSize + bytes.count <= PadPort.maxPending else { return false }
            if latest.updateValue(bytes, forKey: reportID) != nil {
                latestOrder.removeAll { $0 == reportID }
            }
            latestOrder.append(reportID)
            latestBytes += bytes.count - previousSize
            return true
        }
        pending = bytes
        flush()
        return true
    }

    private func flush() {
        while true {
            while !pending.isEmpty {
                let n = pending.withUnsafeBytes { Darwin.write(writeFd, $0.baseAddress, $0.count) }
                if n > 0 {
                    pending.removeFirst(n)
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    armWritable(true)
                    return
                }
            }
            guard !latest.isEmpty else {
                armWritable(false)
                return
            }
            promoteLatest()
        }
    }

    private func promoteLatest() {
        guard !latest.isEmpty else { return }
        pending.reserveCapacity(pending.count + latestBytes)
        for id in latestOrder { pending.append(contentsOf: latest[id]!) }
        latest.removeAll(keepingCapacity: true)
        latestOrder.removeAll(keepingCapacity: true)
        latestBytes = 0
    }

    private func armWritable(_ on: Bool) {
        // Only create the write source when we need it armed. Creating it for `on: false`
        // left a never-resumed (suspended) source that crashed in deinit during selftest.
        if on, writable == nil {
            let s = DispatchSource.makeWriteSource(fileDescriptor: writeFd, queue: .main)
            s.setEventHandler { [weak self] in self?.flush() }
            let fd = writeFd
            s.setCancelHandler { Darwin.close(fd) }
            writable = s
        }
        guard on != writableArmed, let s = writable else { return }
        writableArmed = on
        if on { s.resume() } else { s.suspend() }
    }

    /// Nonblocking reader; cancellation closes its fd only after the last handler returns.
    func start(_ handler: @escaping (String) -> Void) {
        guard reader == nil else { return }
        _ = fcntl(readFd, F_SETFL, fcntl(readFd, F_GETFL) | O_NONBLOCK)
        let source = DispatchSource.makeReadSource(fileDescriptor: readFd,
                                                   queue: DispatchQueue(label: "steamac.\(name).read"))
        var splitter = LineSplitter()
        var buf = [UInt8](repeating: 0, count: 512)
        source.setEventHandler { [weak self, readFd] in
            while true {
                let n = Darwin.read(readFd, &buf, buf.count)
                if n < 0 && errno == EINTR { continue }
                if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) { return }
                if n <= 0 { self?.reader?.cancel(); return }
                buf.withUnsafeBytes { p in
                    splitter.feed(UnsafeRawBufferPointer(rebasing: p[0..<n])) { line in
                        let line = line.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !line.isEmpty { DispatchQueue.main.async { handler(line) } }
                    }
                }
            }
        }
        let fd = readFd
        source.setCancelHandler { Darwin.close(fd) }
        reader = source
        source.resume()
    }

    /// Settings selftest: busy input coalesces per ID, with ordered device/command barriers.
    static func coalesceSelfCheck() -> [String] {
        var failures: [String] = []
        var checks = 0
        func check(_ ok: Bool, _ name: String) {
            checks += 1
            if !ok { failures.append("PadPort coalesce: \(name)") }
        }
        do {
            let port = try PadPort(player: 3)
            port.pending = Array("parked-control\n".utf8)
            check(port.sendLatest("hid-input 4201", reportID: 0x42), "first report accepted while busy")
            check(port.sendLatest("hid-input 0100", reportID: 1), "lizard key-up accepted while busy")
            check(port.sendLatest("hid-input 4600", reportID: 0x46), "Disconnect accepted while busy")
            check(port.sendLatest("hid-input 4202", reportID: 0x42), "same-ID state replaced while busy")
            check(port.latest.count == 3, "independent report IDs retained")
            port.send("remove")
            port.send("hid-create NEW")
            _ = fcntl(port.guestInputFd, F_SETFL, fcntl(port.guestInputFd, F_GETFL) | O_NONBLOCK)
            var got = Data(), buf = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = Darwin.read(port.guestInputFd, &buf, buf.count)
                if n > 0 { got.append(contentsOf: buf[..<n]); continue }
                if n < 0 && errno == EINTR { continue }
                break
            }
            let lines = String(decoding: got, as: UTF8.self).split(separator: "\n").map(String.init)
            check(port.pending.isEmpty && port.latest.isEmpty, "flush drained pending and latest")
            check(lines == ["parked-control", "hid-input 0100", "hid-input 4600", "hid-input 4202",
                            "remove", "hid-create NEW"], "per-ID latest precedes remove/create in order")
        } catch {
            failures.append("PadPort coalesce: setup \(error)")
        }
        log("selftest-settings: PadPort coalesce: \(checks) checks, \(failures.isEmpty ? "PASS" : failures.joined(separator: "; "))")
        return failures
    }

}
