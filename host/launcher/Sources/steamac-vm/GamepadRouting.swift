import Combine
import Darwin
import Foundation
import GameController

/// HID routing policy, independent of GameController and IOKit for the settings selftest.
enum SteamControllerRouting {
    /// GameController names a Puck controller's publication "Steam Controller Puck".
    static func isPuckPublication(vendorName: String?, productCategory: String) -> Bool {
        productCategory == "Steam Controller" && vendorName == "Steam Controller Puck"
    }

    /// Suppress a publication only after its raw slot reserves a player. GC has no slot
    /// identity; pair in connection order, keeping a player's existing assignment if possible.
    static func puckHandoffs(devices: [UInt64], publications: [Int], players: [Int?], available: [Int],
                             previous: [UInt64: Int], selectedSingle: Int?,
                             newlyReady: Int? = nil) -> (raw: [UInt64: Int], suppressed: [Int]) {
        var raw: [UInt64: Int] = [:]
        var suppressed: [Int] = []
        // Retain eligible owners before a newly live slot can take their players.
        for (i, device) in devices.enumerated() {
            let publication = i < publications.count ? publications[i] : nil
            if let player = previous[device], available.contains(player),
               players[player] == nil || players[player] == publication {
                raw[device] = player
            }
        }
        for (i, device) in devices.enumerated() {
            let publication = i < publications.count ? publications[i] : nil
            func free(_ player: Int) -> Bool {
                available.contains(player) && !raw.values.contains(player)
            }
            if raw[device] == nil {
                let current = publication.flatMap { players.firstIndex(of: $0) }
                let selected = publication != nil && publication == selectedSingle && free(0)
                raw[device] = current.flatMap { free($0) ? $0 : nil } ?? (selected ? 0 : nil)
                    ?? available.first { players[$0] == nil && free($0) }
            }
            if let publication, raw[device] != nil {
                suppressed.append(publication)
            }
        }
        // Pad services can announce HID out of order at boot. Fill the newly ready lower
        // player once, but don't move sticky players on later disconnects/service restarts.
        if let player = newlyReady, available.contains(player), players[player] == nil,
           !raw.values.contains(player),
           let existing = raw.lazy.filter({ $0.value > player && previous[$0.key] == $0.value })
               .min(by: { $0.value < $1.value }) {
            raw[existing.key] = player
        }
        return (raw, suppressed)
    }

    /// BLE reservations stay sticky. Generic reservations stay sticky only while their player
    /// is free of GameController controllers and the guest can create HID devices there.
    static func rawPlayers(previous: [UInt64: Int], devices: [UInt64], available: [Int],
                           genericDevices: [UInt64] = [], hidCapable: [Int] = []) -> [UInt64: Int] {
        func accepts(_ id: UInt64, _ player: Int) -> Bool {
            available.contains(player) && (!genericDevices.contains(id) || hidCapable.contains(player))
        }
        var next = previous.filter { devices.contains($0.key) && accepts($0.key, $0.value) }
        for id in devices where next[id] == nil {
            if let player = available.first(where: { accepts(id, $0) && !next.values.contains($0) }) { next[id] = player }
        }
        return next
    }

    static func selfCheck() -> [String] {
        var failures: [String] = []
        var checks = 0
        func check(_ ok: Bool, _ name: String) {
            checks += 1
            if !ok { failures.append("Steam Controller routing: \(name)") }
        }
        let beforePublication = puckHandoffs(devices: [10], publications: [], players: [2], available: [0],
                                             previous: [:], selectedSingle: nil)
        check(beforePublication.raw.isEmpty, "HID-first Puck does not evict the only player before publication")
        let single = puckHandoffs(devices: [10], publications: [3], players: [2], available: [0],
                                  previous: beforePublication.raw, selectedSingle: 3)
        check(single.raw == [10: 0] && single.suppressed == [3], "selected late Puck takes the only player")
        let multiple = puckHandoffs(devices: [10], publications: [3], players: [2, nil, nil], available: [0, 1, 2],
                                    previous: [:], selectedSingle: nil)
        check(multiple.raw == [10: 1] && multiple.suppressed == [3], "late Puck takes the first free additional player")
        let blocked = puckHandoffs(devices: [10], publications: [3], players: [2], available: [0],
                                   previous: [:], selectedSingle: nil)
        check(blocked.raw.isEmpty && blocked.suppressed.isEmpty, "full player keeps the publication eligible")
        let legacy = puckHandoffs(devices: [10], publications: [3], players: [3], available: [],
                                  previous: [10: 0], selectedSingle: 3)
        check(legacy.raw.isEmpty && legacy.suppressed.isEmpty, "no HID-capable player keeps the ordinary pad")
        let occupied = puckHandoffs(devices: [10, 11], publications: [3, 5], players: [3, nil], available: [0, 1],
                                    previous: [:], selectedSingle: nil)
        check(occupied.raw == [10: 0, 11: 1] && occupied.suppressed == [3, 5],
              "two live slots reserve their stand-in's player and a free player")
        let quiet = puckHandoffs(devices: [10], publications: [3, 5], players: [nil, 5], available: [0, 1],
                                 previous: [:], selectedSingle: nil)
        check(quiet.raw == [10: 0] && quiet.suppressed == [3], "keep publications beyond live players")
        let unpaired = puckHandoffs(devices: [10, 11], publications: [], players: [nil, nil], available: [0, 1],
                                    previous: [10: 1], selectedSingle: nil)
        check(unpaired.raw == [10: 1, 11: 0] && unpaired.suppressed.isEmpty,
              "keep raw reservations without a GameController publication")
        let reactivated = puckHandoffs(devices: [10, 11], publications: [], players: [nil, nil], available: [0, 1],
                                       previous: [11: 0], selectedSingle: nil)
        check(reactivated.raw == [10: 1, 11: 0], "newly live Puck slot cannot displace an existing reservation")
        let early = puckHandoffs(devices: [10], publications: [3], players: [3, nil, nil], available: [2],
                                  previous: [:], selectedSingle: nil)
        check(early.raw == [10: 2], "Puck can use the first pad service to announce HID")
        let lower = puckHandoffs(devices: [10], publications: [3], players: [nil, nil, nil], available: [0, 2],
                                  previous: early.raw, selectedSingle: nil, newlyReady: 0)
        check(lower.raw == [10: 0] && lower.suppressed == [3], "Puck moves to newly HID-ready player 1 at boot")
        let lowerOccupied = puckHandoffs(devices: [10], publications: [3], players: [2, nil, nil], available: [0, 2],
                                          previous: early.raw, selectedSingle: nil, newlyReady: 0)
        check(lowerOccupied.raw == early.raw, "late HID capability does not displace another controller")
        check(isPuckPublication(vendorName: "Steam Controller Puck", productCategory: "Steam Controller"),
              "Puck publication recognized")
        check(!isPuckPublication(vendorName: "Steam Controller", productCategory: "Steam Controller"),
              "USB/BLE publication is not a Puck publication")
        let initial = rawPlayers(previous: [:], devices: [10], available: [1, 2, 3])
        check(initial == [10: 1], "BLE takes lowest free player")
        let sticky = rawPlayers(previous: initial, devices: [10], available: [0, 1, 2, 3])
        check(sticky == initial, "player 1 disconnect does not move BLE up")
        check(!availableControllerPlayer(1, rawPlayers: sticky), "new GameController cannot take raw HID player")
        check(availableControllerPlayer(0, rawPlayers: sticky), "new GameController may take lower free player")
        let disconnected = rawPlayers(previous: sticky, devices: [], available: [0, 1, 2, 3])
        check(disconnected.isEmpty, "BLE disconnect frees player")
        check(rawPlayers(previous: disconnected, devices: [11], available: [0, 1, 2, 3]) == [11: 0],
              "BLE reconnect takes lowest free player")
        check(rawPlayers(previous: sticky, devices: [10], available: []).isEmpty, "unusable players excluded")
        check(rawPlayers(previous: sticky, devices: [10, 20], available: [0, 1, 2, 3]) == [10: 1, 20: 0],
              "second BLE does not displace first")
        check(rawPlayers(previous: [:], devices: [10], available: []).isEmpty, "no free player")
        check(rawPlayers(previous: [:], devices: [10, 10, 20], available: [0, 1]) == [10: 0, 20: 1],
              "registry-ID duplicates never take two players")
        check(rawPlayers(previous: [10: 1, 20: 0], devices: [10], available: [0, 1]) == [10: 1],
              "generic disconnect frees only its player, BLE stays sticky")
        let standIn = usbStandIn(devices: [30], controllers: [2])
        check(standIn?.device == 30 && standIn?.controller == 2, "only the matching USB stand-in is selected")
        check(usbStandIn(devices: [], controllers: [2]) == nil, "BLE alone never suppresses a GC pad")
        check(usbStandIn(devices: [30], controllers: []) == nil, "USB without GC keeps its raw reservation")
        check(usbStandIn(devices: [30, 31], controllers: [2]) == nil, "ambiguous HID identities keep GC")
        check(usbStandIn(devices: [30], controllers: [1, 2]) == nil, "ambiguous GC identities keep GC")
        check(isUSBStandIn(vendorName: "Steam Controller", productCategory: "Steam Controller"),
              "USB Steam Controller publication recognized")
        check(!isUSBStandIn(vendorName: "Steam Controller Puck", productCategory: "Steam Controller"),
              "a Puck publication is not a USB stand-in")
        check(!isUSBStandIn(vendorName: "Xbox Wireless Controller", productCategory: "Xbox One"),
              "unrelated GC pads stay connected")
        check(usbHandoffPlayer(current: 2, reserved: nil, available: [0, 2]) == 2,
              "USB HID takes the stand-in's player rather than lowest free player")
        check(usbHandoffPlayer(current: nil, reserved: 2, available: [0, 2]) == 2,
              "late GC publication preserves HID's player")
        check(usbHandoffPlayer(current: 2, reserved: nil, available: [0]) == nil,
              "no suppression without a usable HID-capable stand-in player")
        log("selftest-settings: Steam Controller routing: \(checks) checks, \(failures.isEmpty ? "PASS" : failures.joined(separator: "; "))")
        return failures
    }

    static func availableControllerPlayer(_ index: Int, rawPlayers: [UInt64: Int], genericDevices: [UInt64] = []) -> Bool {
        !rawPlayers.contains { $0.value == index && !genericDevices.contains($0.key) }
    }

    /// GameController exposes no HID registry identity. Pair only one USB 1302 with one
    /// non-Puck Steam Controller publication; BLE/Puck and ambiguous setups cannot claim it.
    static func usbStandIn(devices: [UInt64], controllers: [Int]) -> (device: UInt64, controller: Int)? {
        guard devices.count == 1, controllers.count == 1 else { return nil }
        return (devices[0], controllers[0])
    }

    static func isUSBStandIn(vendorName: String?, productCategory: String) -> Bool {
        productCategory == "Steam Controller" && vendorName != "Steam Controller Puck"
    }

    static func usbHandoffPlayer(current: Int?, reserved: Int?, available: [Int]) -> Int? {
        if let current { return available.contains(current) ? current : nil }
        if let reserved, available.contains(reserved) { return reserved }
        return available.first
    }
}

/// A suppressed GameController stand-in (Puck publication, USB 1302) while the VM is paused: the
/// same physical buttons that wake through PadSlot's Xbox mapping, but no guest pad; only a down
/// edge is forwarded, not sticks, D-pad, triggers or releases.
enum StandInWake {
    static func observe(_ pad: GCExtendedGamepad, onPress: (() -> Void)?) {
        let handler: GCControllerButtonValueChangedHandler? = onPress.map { wake in
            { _, _, pressed in if pressed { wake() } }
        }
        pad.buttonHome?.preferredSystemGestureState = .disabled
        pad.buttonOptions?.preferredSystemGestureState = .disabled
        pad.buttonMenu.preferredSystemGestureState = .disabled
        for button in [pad.buttonA, pad.buttonB, pad.buttonX, pad.buttonY, pad.leftShoulder, pad.rightShoulder,
                       pad.buttonHome, pad.buttonOptions, pad.buttonMenu, pad.leftThumbstickButton, pad.rightThumbstickButton] {
            button?.pressedChangedHandler = handler
        }
    }
}

/// Generic Desktop HID policy, without IOKit or live GameController state.
enum GenericHIDRouting {
    static let usages = [4, 5] // Joystick and Game Pad; Multi-axis (8), e.g. SpaceMouse, is excluded.

    static func enabled(automatic: Bool, virtualPad: Bool) -> Bool {
        automatic && virtualPad
    }

    static func accepts(usagePage: Int, usage: Int, knownController: Bool) -> Bool {
        usagePage == 1 && usages.contains(usage) && !knownController
    }

    static let publicationGrace: TimeInterval = 2
    enum Ownership: Equatable { case held, generic, gameController }

    /// There is no public GCController -> IOHIDDevice link. Require advertised HID support
    /// AND an actually published controller with an exact, case/whitespace-normalized name:
    /// vendorName or productCategory equals product, manufacturer, or "manufacturer product".
    /// Do not use substrings or VID-only guesses (unrelated controllers can coexist).
    static func matchesController(product: String?, manufacturer: String?, vendorName: String?, productCategory: String) -> Bool {
        func normalized(_ value: String?) -> String {
            (value ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
        }
        let product = normalized(product), manufacturer = normalized(manufacturer)
        let names = [product, manufacturer, [manufacturer, product].filter { !$0.isEmpty }.joined(separator: " ")]
        return [normalized(vendorName), normalized(productCategory)].contains { name in
            !name.isEmpty && names.contains(name)
        }
    }

    /// GameController publishes asynchronously. Hold supported devices without opening them
    /// for two seconds, then permit generic HID unless a matching controller really exists.
    /// The same decision applies on later GC connect/disconnect (including after acceptance).
    static func ownership(supported: Bool, matchingController: Bool, elapsed: TimeInterval) -> Ownership {
        guard supported else { return .generic }
        if matchingController { return .gameController }
        return elapsed < publicationGrace ? .held : .generic
    }

    static func reportID(numbered: Bool, firstByte: UInt8) -> UInt8 {
        numbered ? firstByte : 0
    }

    static func productName(_ name: String?, fallback: String) -> String {
        guard let name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return fallback }
        return name
    }

    static func selfCheck() -> [String] {
        var failures: [String] = []
        var checks = 0
        func check(_ ok: Bool, _ name: String) {
            checks += 1
            if !ok { failures.append("Generic HID routing: \(name)") }
        }
        func accepts(_ page: Int, _ usage: Int, known: Bool = false) -> Bool {
            Self.accepts(usagePage: page, usage: usage, knownController: known)
        }
        check(accepts(1, 5), "DJI / Spektrum gamepad")
        check(accepts(1, 4), "joystick")
        check(!accepts(1, 8), "not multi-axis / SpaceMouse")
        for usage in [1, 2, 6, 7] { check(!accepts(1, usage), "not pointer/mouse/keyboard/keypad \(usage)") }
        check(!accepts(0x0d, 5), "not digitizer/trackpad")
        check(!accepts(0xff00, 5), "not vendor-defined/internal collection")
        check(!accepts(1, 5, known: true), "DualSense/Valve use their existing path")
        check(ownership(supported: true, matchingController: false, elapsed: 0) == .held, "supported HID waits for publication")
        check(ownership(supported: true, matchingController: false, elapsed: 1.999) == .held, "full publication grace")
        check(ownership(supported: true, matchingController: false, elapsed: 2) == .generic, "support alone does not claim HID")
        check(ownership(supported: true, matchingController: true, elapsed: 1) == .gameController, "publication during grace claims HID")
        check(ownership(supported: true, matchingController: true, elapsed: 3) == .gameController, "late publication claims HID")
        check(ownership(supported: true, matchingController: false, elapsed: 3) == .generic, "GC disappearance re-offers HID")
        check(ownership(supported: false, matchingController: true, elapsed: 0) == .generic, "name alone never claims unsupported HID")
        func matches(_ vendor: String?, _ category: String = "", product: String? = "C5", manufacturer: String? = "DJI") -> Bool {
            matchesController(product: product, manufacturer: manufacturer, vendorName: vendor, productCategory: category)
        }
        check(matches(" c5\n"), "product match ignores case and surrounding whitespace")
        check(matches(" dJi "), "manufacturer matches vendorName")
        check(matches(" DJI \n C5 "), "combined name collapses internal whitespace")
        check(matches(nil, " c5 "), "productCategory can identify a published controller")
        check(!matches("C50"), "no product substring match")
        check(!matches("DJI Other"), "manufacturer prefix alone does not match")
        check(!matches(nil, "", product: nil, manufacturer: " \n"), "missing/blank names do not match")
        check(!matches("Xbox Wireless Controller", "Xbox One"), "unrelated published controller does not claim DJI")
        check(enabled(automatic: true, virtualPad: true), "Automatic permits generic HID")
        check(!enabled(automatic: true, virtualPad: false), "Virtual controller off excludes generic matching")
        check(!enabled(automatic: false, virtualPad: true), "explicit pad kinds exclude generic matching")
        check(reportID(numbered: false, firstByte: 0x81) == 0, "unnumbered payload is not a report ID")
        check(reportID(numbered: true, firstByte: 0x81) == 0x81, "numbered output preserves report ID")
        check(productName(nil, fallback: "HID 2ca3:1020") == "HID 2ca3:1020", "missing product name")
        check(productName("", fallback: "HID 2ca3:1020") == "HID 2ca3:1020", "empty product name")
        check(productName(" \n", fallback: "HID 2ca3:1020") == "HID 2ca3:1020", "blank product name")
        check(productName("C5", fallback: "HID 2ca3:1020") == "C5", "preserve actual product name")
        let initial: [UInt64: Int] = [10: 0]
        let generic: [UInt64] = [10]
        check(SteamControllerRouting.availableControllerPlayer(0, rawPlayers: initial, genericDevices: generic),
              "generic yields player 1 to a newly connected GameController")
        check(!SteamControllerRouting.availableControllerPlayer(0, rawPlayers: initial),
              "BLE Steam Controller still blocks new GameController on its sticky player")
        func routed(previous: [UInt64: Int], available: [Int], capable: [Int], devices: [UInt64] = [10]) -> [UInt64: Int] {
            SteamControllerRouting.rawPlayers(previous: previous, devices: devices, available: available,
                                               genericDevices: generic, hidCapable: capable)
        }
        check(routed(previous: initial, available: [1, 2, 3], capable: [0, 1, 2, 3]) == [10: 1],
              "generic moves to lowest free player after GameController takes player 1")
        check(routed(previous: initial, available: [], capable: [0]).isEmpty,
              "single-player generic releases reservation when GameController connects")
        check(routed(previous: [10: 1], available: [0, 1, 2], capable: [0, 1, 2]) == [10: 1],
              "generic remains sticky when a lower player becomes free")
        check(routed(previous: initial, available: [0, 1], capable: []).isEmpty,
              "old guest without caps hid gets no generic reservation")
        check(routed(previous: initial, available: [0, 1, 2], capable: [2]) == [10: 2],
              "generic skips players whose service lacks HID support")
        check(routed(previous: [10: 0, 20: 1], available: [1, 2], capable: [1, 2], devices: [10, 20]) == [10: 2, 20: 1],
              "generic moves without displacing a sticky BLE Steam Controller")
        check(routed(previous: [10: 2], available: [0, 1, 2], capable: [0, 1, 2], devices: []).isEmpty,
              "generic disconnect frees its reservation")
        log("selftest-settings: generic HID routing: \(checks) checks, \(failures.isEmpty ? "PASS" : failures.joined(separator: "; "))")
        return failures
    }
}
