import Combine
import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import QuartzCore

extension WindowController {
    // MARK: NSWindowDelegate

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        onCloseRequest?()
        return false
    }

    func windowDidResignKey(_ notification: Notification) { releaseAll() }
    func windowDidBecomeKey(_ notification: Notification) { refreshHostCursor() }
    func windowDidMiniaturize(_ notification: Notification) { releaseAll() }

    // MARK: keyboard

    /// Returns true if the event was consumed (only while our window is key).
    func handleKeyEvent(_ e: NSEvent) -> Bool {
        guard e.type == .keyDown || e.type == .keyUp || e.type == .flagsChanged,
              e.window === window || (e.window == nil && window.isKeyWindow), window.isKeyWindow else { return false }
        return processKey(e)
    }

    /// Key/flags event -> host shortcut or guest evdev key.
    func processKey(_ e: NSEvent) -> Bool {
        let mods = e.modifierFlags.intersection(.deviceIndependentFlagsMask)

        switch e.type {
        case .keyDown:
            userInput("key")
            if mods.contains([.control, .command]) {
                switch Int(e.keyCode) {
                case kVK_ANSI_F: toggleFullScreen(); return true
                case kVK_ANSI_G:
                    if captured { releasePointer() } else { grabPointer() }
                    return true
                case kVK_ANSI_P: toggleMetalHUD(); return true
                case kVK_ANSI_S:
                    guard let onSuspendRequest else { break }
                    onSuspendRequest()
                    return true
                default: break
                }
            }
            if mods == .command && Int(e.keyCode) == kVK_ANSI_Comma, let onOpenSettings {
                releaseAll()
                onOpenSettings()
                return true
            }
            if e.isARepeat { return true }   // guest does autorepeat
            if guestAsleep {
                swallowedKeys.insert(e.keyCode)
                wakeGuest("key")
                return true
            }
            guard let code = Keymap.linuxKey(e.keyCode) else { return true }
            if pressedKeys.insert(code).inserted { sendKey(code, true) }
            return true
        case .keyUp:
            if swallowedKeys.remove(e.keyCode) != nil || guestAsleep { return true }
            guard let code = Keymap.linuxKey(e.keyCode) else { return true }
            if pressedKeys.remove(code) != nil { sendKey(code, false) }
            return true
        default: // flagsChanged
            if guestAsleep { return true }   // modifiers alone do not wake it
            if Int(e.keyCode) == kVK_CapsLock {
                // macOS reports the lock *state*; evdev wants a key press each time.
                sendKey(KEY.CAPSLOCK, true)
                sendKey(KEY.CAPSLOCK, false)
            } else if let mask = Keymap.modifierMask(e.keyCode), let code = Keymap.linuxKey(e.keyCode) {
                let down = (UInt(e.modifierFlags.rawValue) & mask) != 0
                if down, pressedKeys.insert(code).inserted { sendKey(code, true) }
                if !down, pressedKeys.remove(code) != nil { sendKey(code, false) }
            }
            if captured && mods.contains([.control, .option]) { releasePointer() }
            return true
        }
    }

    func sendKey(_ code: UInt16, _ down: Bool) {
        inputs?.keyboard.send([(EV.KEY, code, down ? 1 : 0)])
    }

    private func toggleFullScreen() {
        window.toggleFullScreen(nil)
    }

    // MARK: pointer
    //
    // gamescope (SteamOS gaming mode) ignores absolute pointer motion: wlserver only handles
    // wlr_pointer `motion` (relative), never `motion_absolute`, so a virtio tablet's ABS_X/ABS_Y
    // never moves its cursor. It applies relative motion *unaccelerated* (unaccel_dx/dy) in the
    // focused surface's pixels and clamps the cursor to that surface. So in `auto` mode the host
    // pointer is mirrored with exact relative deltas through the virtio mouse, after anchoring the
    // guest cursor at the top-left corner with one large negative delta whenever its position is
    // unknown (pointer entered the picture, idle, after a capture), mapped onto the focused
    // surface as gamescope shows it (PointerMap): the agent reports its size with every focus
    // line (`focus steam 1920x1200`: Steam's window when its Display > Resolution is not native;
    // Desktop Mode's Plasma window, `focus desktop <w>x<h>`). The absolute tablet is used only in
    // `tablet` mode.

    /// Idle time after which the guest cursor may have been moved by the guest (warps, a game's
    /// smaller surface clamping); the next motion re-anchors.
    static let reanchorAfterIdle: TimeInterval = 1.5

    var usesTablet: Bool {
        mouseMode == .tablet
    }

    /// Current host view -> guest cursor mapping (the picture as drawn, the current scanout, the
    /// focused surface).
    var pointerMap: PointerMap {
        PointerMap(picture: view.fitRect, display: scanoutSize, surface: guestSurface ?? scanoutSize)
    }

    func guestSurfaceChanged(_ s: (Int, Int)?) {
        guard s.map({ [$0.0, $0.1] }) != guestSurface.map({ [$0.0, $0.1] }) else { return }
        guestSurface = s
        log("input: guest pointer surface " + (s.map { "\($0.0)x\($0.1)" } ?? "= display"))
        guestCursor = nil
        gameCursorReport = nil
        refreshHostCursor()   // auto mode: the picture is this surface's rectangle
    }

    /// "Name (appid)" when the guest told us the game's name. IDs are interpolated as text: an
    /// Int would be grouped like a quantity ("1 091 500").
    func gameLabel(_ id: Int) -> String {
        settings.gameName(id).map { String(localized: "\($0) (\(String(id)))", comment: "Game name and Steam app ID") }
            ?? String(localized: "game \(String(id))")
    }

    var focusedGame: Int? {
        if case .game(let id) = guestFocus { return id } else { return nil }
    }

    /// A click in the picture captures the mouse instead of being forwarded.
    var clickCaptures: Bool {
        switch mouseMode {
        case .capture: return true
        case .tablet: return false
        case .auto: return focusedGame.map { settings.autoCapture(for: $0) } ?? false
        }
    }

    func guestFocusChanged(_ f: GuestFocus) {
        // The agent ended with the gamescope session: no heartbeats until the next session's agent.
        if f == .sessionEnded {
            stall?.heartbeatsEnded()
            noPicture?.heartbeatsEnded()
        }
        guard f != guestFocus else { return }
        guestFocus = f
        view.gameLayersVisible = focusedGame != nil
        stall?.gameFocused = focusedGame != nil
        updateNoPictureGate()
        log("input: guest focus \(f)")
        guestCursor = nil
        gameCursorReport = nil
        // Back in Steam / desktop (or a game without auto-capture): give the pointer back.
        if captured && mouseMode == .auto && !clickCaptures { releasePointer() }
        updateTitle()
        if let id = focusedGame, mouseMode == .auto {
            flashStatus(settings.autoCapture(for: id) ? String(localized: "click to capture the mouse (Ctrl+Option releases)")
                                                      : String(localized: "auto-capture off for \(gameLabel(id)) (Ctrl+Cmd+G captures)"))
        }
    }

    private func flashStatus(_ text: String) {
        statusFlashWork?.cancel()
        setStatus(text)
        let work = DispatchWorkItem { [weak self] in self?.updateTitle() }
        statusFlashWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: work)
    }

    // Mouse menu actions.
    @objc func toggleGameAutoCapture(_ sender: Any?) {
        guard let id = focusedGame else { return }
        let on = !settings.autoCapture(for: id)
        settings.setAutoCapture(on, for: id)
        if !on && captured { releasePointer() }
        updateTitle()
        flashStatus(on ? String(localized: "auto-capture on for \(gameLabel(id))")
                       : String(localized: "auto-capture off for \(gameLabel(id))"))
    }

    @objc func toggleGlobalAutoCapture(_ sender: Any?) {
        let on = !settings.globalAutoCapture
        settings.autoCaptureGames = on
        log("input: auto-capture in games \(on ? "on" : "off") (saved)"
            + (settings.autoCaptureOverride != nil ? "; --auto-capture still applies to this run" : ""))
        if captured && !clickCaptures { releasePointer() }
        updateTitle()
        flashStatus(settings.globalAutoCapture ? String(localized: "auto-capture in games on")
                                               : String(localized: "auto-capture in games off"))
    }

    @objc func toggleCaptureNow(_ sender: Any?) {
        if captured { releasePointer() } else { grabPointer() }
    }

    /// Adds the "Mouse" menu (validated against the current focus each time it opens).
    func installMouseMenu() {
        guard let main = NSApp.mainMenu else { return }
        let item = NSMenuItem()
        let menu = NSMenu(title: String(localized: "Mouse", comment: "Menu for mouse capture controls"))
        menu.autoenablesItems = true
        let entries: [(LocalizedStringResource, Selector)] = [
            ("Capture Mouse in This Game", #selector(toggleGameAutoCapture(_:))),
            ("Auto-Capture Mouse in Games", #selector(toggleGlobalAutoCapture(_:))),
            ("Capture / Release Mouse Now (Ctrl+Cmd+G)", #selector(toggleCaptureNow(_:))),
        ]
        for (title, action) in entries {
            let i = NSMenuItem(title: String(localized: title), action: action, keyEquivalent: "")
            i.target = self
            menu.addItem(i)
        }
        item.submenu = menu
        main.addItem(item)
    }
}
