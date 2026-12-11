import AppKit
import Combine
import CoreAudio
import GameController
import SwiftUI
// MARK: - Controller

/// Connected GameController gamepads, updated on connect/disconnect, and the player each one is
/// (GamepadBridge.players).
final class ControllerMonitor: ObservableObject {
    @Published private(set) var controllers: [GCController] = []
    @Published private(set) var players: [ObjectIdentifier: Int] = [:]
    private var observers: [NSObjectProtocol] = []

    init() {
        let nc = NotificationCenter.default
        for name in [Notification.Name.GCControllerDidConnect, .GCControllerDidDisconnect, .gamepadPlayersChanged] {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.reload() })
        }
        GCController.shouldMonitorBackgroundEvents = true
        GCController.startWirelessControllerDiscovery(completionHandler: nil)
        reload()
    }

    private func reload() {
        controllers = GamepadBridge.connected
        players = GamepadBridge.players
    }
}

struct ControllerTab: View {
    @EnvironmentObject var settings: LauncherSettings
    @EnvironmentObject var context: SettingsContext
    @StateObject private var monitor = ControllerMonitor()

    var body: some View {
        Form {
            Section {
                if context.showsInputMonitoringWarning {
                    VStack(alignment: .leading, spacing: 8) {
                        SizeWarning(text: String(localized: "This controller needs Input Monitoring to pass through as itself. Enable FX Steam Launcher in Mac System Settings › Privacy & Security › Input Monitoring. If access is already enabled but the controller is still unavailable, restart the launcher."))
                        Button(String(localized: "Mac Input Monitoring Settings…")) {
                            context.requestInputMonitoring?()
                            openInputMonitoringSettings()
                        }
                    }
                }
                Toggle(isOn: $settings.virtualPad) {
                    Label2(title: "Virtual controller",
                           detail: String(localized: "SteamOS gets a gamepad while a controller is connected."),
                           now: true, key: .virtualPad)
                }
                Picker(selection: $settings.padType) {
                    Text("Automatic").tag(LauncherSettings.PadType.auto)
                    Text("Xbox 360 controller").tag(LauncherSettings.PadType.xbox360)
                    Text("DualSense").tag(LauncherSettings.PadType.dualSense)
                    Text("DualShock 4").tag(LauncherSettings.PadType.dualShock4)
                    Text("Steam Controller").tag(LauncherSettings.PadType.steamController)
                } label: {
                    Label2(title: "Appears in SteamOS as",
                           detail: String(localized: "Button glyphs and layout in Steam. Automatic: the same kind as the controller that drives it (DualSense, DualShock 4, else Xbox 360); a Steam Controller goes to SteamOS as itself. Steam Controller: only a Steam Controller (Bluetooth or its Puck) is passed through as itself, with trackpads, gyro and back buttons; other controllers appear as Xbox 360. Buttons, sticks, triggers and rumble (no touchpad, gyro or lightbar unless a DualSense is passed through). Automatic also passes generic HID joysticks and gamepads unsupported by macOS through as themselves, on a free HID-capable player. They yield to GameController controllers; multi-axis devices are not matched. Turn off Virtual controller to disable this; configure their layout and calibration in SteamOS."),
                           now: true, key: .padType)
                }
                .disabled(!settings.virtualPad)
                Toggle(isOn: $settings.dualSensePassthrough) {
                    Label2(title: "Pass a DualSense through",
                           detail: String(localized: "When a DualSense appears as a DualSense, SteamOS gets the controller itself: touchpad, motion sensors, lightbar, mute button and its light, rumble and adaptive triggers, as on a Steam Deck. Swap and deadzone below do not apply to it."),
                           now: true)
                }
                .disabled(!settings.virtualPad)
                Picker(selection: $settings.controllerID) {
                    Text("First connected").tag("")
                    ForEach(monitor.controllers, id: \.self) { c in
                        Text(verbatim: GamepadBridge.displayName(of: c)).tag(GamepadBridge.identifier(of: c))
                    }
                    if !settings.controllerID.isEmpty,
                       !monitor.controllers.contains(where: { GamepadBridge.identifier(of: $0) == settings.controllerID }) {
                        Text("\(settings.controllerID.replacingOccurrences(of: "|", with: " · ")) (not connected)")
                            .tag(settings.controllerID)
                    }
                } label: {
                    Label2(title: "Controller that drives it", now: true)
                }
                Toggle(isOn: $settings.additionalPads) {
                    Label2(title: "Additional controllers",
                           detail: String(localized: "Further connected controllers are players 2 to 4 in SteamOS, each with a gamepad of its own, for local co-op. A player keeps their controller until it disconnects. Off: only one controller is used."),
                           now: true)
                }
                .disabled(!settings.virtualPad)
                Toggle(isOn: $settings.swapABXY) {
                    Label2(title: "Swap A/B and X/Y", detail: String(localized: "For Nintendo-style button layouts."), now: true)
                }
                VStack(alignment: .leading) {
                    HStack {
                        Label2(title: "Stick deadzone", now: true)
                        Spacer()
                        Text(verbatim: "\(settings.stickDeadzone) %").monospacedDigit().foregroundStyle(.secondary)
                    }
                    Slider(value: Binding(get: { Double(settings.stickDeadzone) },
                                          set: { settings.stickDeadzone = Int($0.rounded()) }), in: 0...30, step: 1)
                }
            }
            Section {
                if monitor.controllers.isEmpty {
                    Text("No controller connected. Pair one in System Settings › Bluetooth or plug it in via USB.")
                        .foregroundStyle(.secondary)
                }
                ForEach(monitor.controllers, id: \.self) { c in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(verbatim: GamepadBridge.displayName(of: c)).font(.headline)
                            if context.vmHasPad, let player = monitor.players[ObjectIdentifier(c)] {
                                Text("Player \(player)").font(.caption)
                                    .padding(.horizontal, 6).padding(.vertical, 1)
                                    .background(Capsule().fill(Color.accentColor.opacity(0.2)))
                            }
                            Spacer()
                            if let b = c.battery {
                                Text(verbatim: "\(Int(b.batteryLevel * 100)) %").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        if let pad = c.extendedGamepad { PadTestView(pad: pad) }
                    }
                    .padding(.vertical, 4)
                }
            } header: {
                HStack {
                    Text("Connected controllers — live input test")
                    Spacer()
                    Applies(now: true)
                }
            }
        }
    }
}

/// Live sticks / triggers / buttons of one controller (polled at display rate; does not take
/// the controller's value handler, which feeds the guest).
struct PadTestView: View {
    let pad: GCExtendedGamepad

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30)) { _ in
            HStack(alignment: .center, spacing: 18) {
                StickView(x: pad.leftThumbstick.xAxis.value, y: pad.leftThumbstick.yAxis.value,
                          pressed: pad.leftThumbstickButton?.isPressed ?? false, label: "L")
                VStack(spacing: 4) {
                    TriggerView(label: "LT", value: pad.leftTrigger.value)
                    TriggerView(label: "RT", value: pad.rightTrigger.value)
                }
                VStack(spacing: 4) {
                    HStack(spacing: 4) {
                        Dot("LB", pad.leftShoulder.isPressed); Dot("RB", pad.rightShoulder.isPressed)
                    }
                    HStack(spacing: 4) {
                        Dot("◀︎", pad.dpad.left.isPressed); Dot("▲", pad.dpad.up.isPressed)
                        Dot("▼", pad.dpad.down.isPressed); Dot("▶︎", pad.dpad.right.isPressed)
                    }
                    HStack(spacing: 4) {
                        Dot("View", pad.buttonOptions?.isPressed ?? false); Dot("Home", pad.buttonHome?.isPressed ?? false)
                        Dot("Menu", pad.buttonMenu.isPressed)
                    }
                }
                VStack(spacing: 2) {
                    Dot("Y", pad.buttonY.isPressed)
                    HStack(spacing: 2) { Dot("X", pad.buttonX.isPressed); Dot("B", pad.buttonB.isPressed) }
                    Dot("A", pad.buttonA.isPressed)
                }
                StickView(x: pad.rightThumbstick.xAxis.value, y: pad.rightThumbstick.yAxis.value,
                          pressed: pad.rightThumbstickButton?.isPressed ?? false, label: "R")
            }
            .frame(maxWidth: .infinity)
        }
    }
}

/// Controller test labels are the controls' printed names/glyphs (LT, A, ▲, Menu): not translated.
struct StickView: View {
    let x: Float, y: Float, pressed: Bool, label: String
    var body: some View {
        ZStack {
            Circle().stroke(Color.secondary.opacity(0.5), lineWidth: 1)
            Circle().fill(pressed ? Color.accentColor : Color.primary.opacity(0.75))
                .frame(width: 12, height: 12)
                .offset(x: CGFloat(x) * 20, y: CGFloat(-y) * 20)
            Text(verbatim: label).font(.system(size: 8)).foregroundStyle(.secondary).offset(y: 22)
        }
        .frame(width: 52, height: 52)
    }
}

struct TriggerView: View {
    let label: String, value: Float
    var body: some View {
        HStack(spacing: 4) {
            Text(verbatim: label).font(.caption2).frame(width: 18)
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.2))
                Capsule().fill(Color.accentColor).frame(width: 46 * CGFloat(max(0, min(1, value))))
            }
            .frame(width: 46, height: 6)
        }
    }
}

struct Dot: View {
    let label: String, on: Bool
    init(_ label: String, _ on: Bool) { self.label = label; self.on = on }
    var body: some View {
        Text(verbatim: label)
            .font(.system(size: 9, weight: .semibold))
            .frame(minWidth: 18, minHeight: 16)
            .padding(.horizontal, 2)
            .background(RoundedRectangle(cornerRadius: 4).fill(on ? Color.accentColor : Color.secondary.opacity(0.18)))
            .foregroundStyle(on ? Color.white : Color.primary)
    }
}
