import Combine
import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import QuartzCore

extension WindowController: NSMenuItemValidation {
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(toggleGameAutoCapture(_:)):
            if let id = focusedGame {
                item.title = String(localized: "Capture Mouse in This Game (\(gameLabel(id)))")
                item.state = settings.autoCapture(for: id) ? .on : .off
                return mouseMode == .auto
            }
            item.title = String(localized: "Capture Mouse in This Game")
            item.state = .off
            return false
        case #selector(toggleGlobalAutoCapture(_:)):
            item.state = settings.globalAutoCapture ? .on : .off
            return mouseMode == .auto
        default:
            return inputs != nil
        }
    }
}

extension WindowController {

    /// The mouse is captured (relative mode, cursor hidden).
    var pointerCaptured: Bool { captured }

    func grabPointer() {
        guard inputs != nil, !captured else { return }
        releaseButtons()
        captured = true
        relRemainder = (0, 0)
        relPending = (0, 0)
        CGAssociateMouseAndMouseCursorPosition(0)
        NSCursor.hide()
        refreshHostCursor()
        log("input: mouse captured")
        updateTitle()
        window.invalidateCursorRects(for: pill)
    }

    func releasePointer() {
        guard captured else { return }
        releaseButtons()
        captured = false
        CGAssociateMouseAndMouseCursorPosition(1)
        NSCursor.unhide()
        lastAbs = (-1, -1)
        guestCursor = nil
        log("input: mouse released")
        updateTitle()
        window.invalidateCursorRects(for: pill)
        refreshHostCursor()
    }

    private func releaseButtons() {
        flushRelative()
        for b in tabletButtons { inputs?.tablet.send([(EV.KEY, b, 0)]) }
        for b in mouseButtons { inputs?.mouse.send([(EV.KEY, b, 0)]) }
        tabletButtons.removeAll()
        mouseButtons.removeAll()
    }

    func releaseAll() {
        for k in pressedKeys { sendKey(k, false) }
        pressedKeys.removeAll()
        releasePointer()
        releaseButtons()
        setHostCursorHidden(false)
        reportCursorPresentation(covered: guestCursorCovered(at: window.mouseLocationOutsideOfEventStream), hidden: false)
        guestCursor = nil
    }

    /// gamescope draws the SteamOS cursor into scanout; auto mode hides the Mac cursor to avoid
    /// duplicates. On DXMT the opaque wmtr picture covers scanout, so VMView draws the game's
    /// XFixes cursor above it, using the guest's visibility, shape and position. Never infer a
    /// replacement Mac arrow from layer coverage: the game may intentionally hide its cursor.
    /// Report both coverage and overlay visibility to distinguish those cases.
    /// Exclusions below keep the cursor over launcher UI, bars and other windows.
    private func updateHostCursor(_ e: NSEvent) { updateHostCursor(at: e.locationInWindow) }

    /// Pure policy, also checked by --selftest-pointer. Captured hiding is owned by grabPointer.
    static func hostCursorShouldBeHidden(mouseMode: MouseMode, captured: Bool) -> Bool {
        captured || mouseMode == .auto
    }

    /// `point` is in the scanout layer's coordinates. Detect scanout occlusion, not guest cursor
    /// visibility: only wmtr's opaque Metal sublayers replace scanout, not ordinary launcher layers.
    static func guestCursorCovered(at point: CGPoint, in picture: CAMetalLayer) -> Bool {
        for case let layer as CAMetalLayer in picture.sublayers ?? [] {
            if !layer.isHidden && layer.isOpaque && layer.opacity == 1,
               layer.contains(layer.convert(point, from: picture)) { return true }
        }
        return false
    }

    func guestCursorCovered(at location: NSPoint) -> Bool {
        Self.guestCursorCovered(at: view.convert(location, from: nil), in: view.metalLayer)
    }

    /// `location` in window coordinates. Also hidden only while this is the key window: a
    /// non-key window gets no mouseMoved, and releaseAll showed the cursor when key was lost.
    private func updateHostCursor(at location: NSPoint) {
        let covered = guestCursorCovered(at: location)
        guard !captured else {
            reportCursorPresentation(covered: covered, hidden: true)
            return
        }
        var hide = Self.hostCursorShouldBeHidden(mouseMode: mouseMode, captured: captured)
            && !bootOrShutdown && !overlay.shown && !pauseView.shown && !guestAsleep
            && window.isKeyWindow && inPicture(at: location)
        if hide, let sup = view.superview {
            hide = view.hitTest(sup.convert(location, from: nil)) === view
        }
        // Last (a WindowServer query): the topmost window under the pointer is this one.
        if hide {
            hide = NSWindow.windowNumber(at: window.convertPoint(toScreen: location), belowWindowWithWindowNumber: 0) == window.windowNumber
        }
        setHostCursorHidden(hide)
        reportCursorPresentation(covered: covered, hidden: hide)
    }

    private func reportCursorPresentation(covered: Bool, hidden: Bool) {
        let overlay = view.cursorOverlayVisible
        guard lastCursorPresentation?.captured != captured || lastCursorPresentation?.covered != covered
                || lastCursorPresentation?.hidden != hidden || lastCursorPresentation?.overlay != overlay else { return }
        lastCursorPresentation = (captured, covered, hidden, overlay)
        log("input: cursor presentation mode=\(mouseMode.rawValue) captured=\(captured) scanout-cursor-covered=\(covered) host-hidden=\(hidden) overlay-visible=\(overlay) focus=\(guestFocus) overlay={\(view.cursorOverlayDiagnostic)}")
    }

    /// What decides the cursor changed without the mouse moving: the progress phase, the pause
    /// card, sleep, the pill, the overlay or the stall card and its "Report…" link coming or
    /// going, the window becoming key or changing size, the scanout or the focused surface
    /// changing (the picture's rectangle), a wmtr layer attaching/hiding/detaching, a capture ending.
    /// Decided from where the pointer is now.
    func refreshHostCursor() {
        updateHostCursor(at: window.mouseLocationOutsideOfEventStream)
    }

    private func setHostCursorHidden(_ hide: Bool) {
        guard hide != hostCursorHidden else { return }
        hostCursorHidden = hide
        if hide { NSCursor.hide() } else { NSCursor.unhide() }
    }

    func pointerExited() {
        if !captured {
            setHostCursorHidden(false)
            reportCursorPresentation(covered: guestCursorCovered(at: window.mouseLocationOutsideOfEventStream), hidden: false)
        }
    }

    private func button(for e: NSEvent) -> UInt16 {
        switch e.type {
        case .leftMouseDown, .leftMouseUp: return BTN.LEFT
        case .rightMouseDown, .rightMouseUp: return BTN.RIGHT
        default:
            switch e.buttonNumber {
            case 2: return BTN.MIDDLE
            case 3: return BTN.SIDE
            default: return BTN.EXTRA
            }
        }
    }

    private func inPicture(_ e: NSEvent) -> Bool { inPicture(at: e.locationInWindow) }

    /// `location` in window coordinates.
    private func inPicture(at location: NSPoint) -> Bool {
        (usesTablet ? view.fitRect : pointerMap.surfaceRect).contains(view.convert(location, from: nil))
    }

    /// Host pointer position in pixels of the focused surface, clamped to it.
    private func guestPoint(_ e: NSEvent) -> (Int, Int) {
        pointerMap.surfacePoint(view.convert(e.locationInWindow, from: nil))
    }

    private func moveTablet(_ e: NSEvent) {
        guard let inputs else { return }
        let (ux, uy) = view.unitPoint(for: e)
        let x = Int32((ux * Double(InputDevices.absMax)).rounded())
        let y = Int32((uy * Double(InputDevices.absMax)).rounded())
        guard (x, y) != lastAbs else { return }
        lastAbs = (x, y)
        inputs.tablet.send([(EV.ABS, ABS.X, x), (EV.ABS, ABS.Y, y)])
    }

    /// Starting point for the next emulated move, or nil to anchor with a jump. A game's blank
    /// X cursor may mean mouse-look or a self-drawn cursor. In either case use its actual position
    /// if known, rather than jumping to a corner or assuming it is under the Mac pointer.
    func guestCursorStart(current: (Int, Int)?, idle: TimeInterval) -> (Int, Int)? {
        if let current, idle <= Self.reanchorAfterIdle { return current }
        guard view.cursorTracking, let report = gameCursorReport, report.appid == focusedGame else { return nil }
        let (w, h) = pointerMap.surface
        let x = min(max(0, report.x), report.width) * w / report.width
        let y = min(max(0, report.y), report.height) * h / report.height
        return (min(x, w - 1), min(y, h - 1))
    }

    /// Auto mode: steer the guest cursor onto the host pointer with relative motion.
    private func moveEmulated(_ e: NSEvent) {
        guard let inputs else { return }
        let target = guestPoint(e)
        let now = Date()
        if let start = guestCursorStart(current: guestCursor, idle: now.timeIntervalSince(lastPointerMotion)) {
            guestCursor = start
        } else {
            let (sw, sh) = pointerMap.surface
            let far = -Int32(4 * (max(sw, scanoutSize.0) + max(sh, scanoutSize.1)))
            inputs.mouse.send([(EV.REL, REL.X, far), (EV.REL, REL.Y, far)])
            guestCursor = (0, 0)
        }
        lastPointerMotion = now
        let (cx, cy) = guestCursor!
        let dx = Int32(target.0 - cx), dy = Int32(target.1 - cy)
        guard dx != 0 || dy != 0 else { return }
        var ev: [(UInt16, UInt16, Int32)] = []
        if dx != 0 { ev.append((EV.REL, REL.X, dx)) }
        if dy != 0 { ev.append((EV.REL, REL.Y, dy)) }
        inputs.mouse.send(ev)
        guestCursor = target
    }

    /// Captured: raw relative motion, one count per host point (also with Retina resolution: games
    /// keep their mouse sensitivity; no acceleration in gamescope).
    func moveRelative(dx: Double, dy: Double) {
        guard inputs != nil else { return }
        let fx = dx + relRemainder.0
        let fy = dy + relRemainder.1
        let ix = Int32(fx.rounded(.towardZero)), iy = Int32(fy.rounded(.towardZero))
        relRemainder = (fx - Double(ix), fy - Double(iy))
        relPending = (relPending.0 &+ ix, relPending.1 &+ iy)
        let wait = relLastSent + Self.relInterval - CACurrentMediaTime()
        if wait <= 0 { flushRelative(); return }
        guard !relFlushScheduled else { return }
        relFlushScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            self?.relFlushScheduled = false
            self?.flushRelative()
        }
    }

    /// Send the summed captured motion now (before buttons and wheel, so clicks land where aimed).
    func flushRelative() {
        guard let inputs, relPending != (0, 0) else { return }
        var ev: [(UInt16, UInt16, Int32)] = []
        if relPending.0 != 0 { ev.append((EV.REL, REL.X, relPending.0)) }
        if relPending.1 != 0 { ev.append((EV.REL, REL.Y, relPending.1)) }
        relPending = (0, 0)
        relLastSent = CACurrentMediaTime()
        inputs.mouse.send(ev)
    }

    func pointerMoved(_ e: NSEvent) {
        updateHostCursor(e)
        if pauseView.shown || guestAsleep { return }   // nothing reaches a frozen game / sleeping guest
        if captured {
            moveRelative(dx: Double(e.deltaX), dy: Double(e.deltaY))
        } else if inPicture(e) || NSEvent.pressedMouseButtons != 0 {
            if usesTablet { moveTablet(e) } else { moveEmulated(e) }
        } else {
            guestCursor = nil   // left the picture: re-anchor on the way back in
        }
    }

    func pointerButton(_ e: NSEvent, down: Bool) {
        guard let inputs else { return }
        let b = button(for: e)
        // "Game paused": the click resumes (activates the app → GamePause thaws); it must not
        // also click into the game. Its release is swallowed too.
        if down && pauseView.shown {
            swallowedButtons.insert(b)
            log("input: click resumes the paused game (not sent to the guest)")
            NSApp.activate()
            return
        }
        if down && guestAsleep {
            swallowedButtons.insert(b)
            wakeGuest("click")
            return
        }
        if !down && swallowedButtons.remove(b) != nil { return }
        if down { userInput("click") }
        if captured {
            flushRelative()
            if down ? mouseButtons.insert(b).inserted : mouseButtons.remove(b) != nil {
                inputs.mouse.send([(EV.KEY, b, down ? 1 : 0)])
            }
            return
        }
        if down {
            guard inPicture(e) else { return }
            if clickCaptures {
                grabPointer()   // the capturing click itself is not forwarded
                return
            }
        }
        // The tablet only advertises LEFT/RIGHT/MIDDLE (see InputDevices); other buttons and the
        // auto mode use the relative mouse.
        if usesTablet && InputDevices.tabletButtons.contains(b) {
            if down {
                moveTablet(e)
                if tabletButtons.insert(b).inserted { inputs.tablet.send([(EV.KEY, b, 1)]) }
            } else if tabletButtons.remove(b) != nil {
                inputs.tablet.send([(EV.KEY, b, 0)])
            }
            return
        }
        if down {
            if !usesTablet { moveEmulated(e) }
            if mouseButtons.insert(b).inserted { inputs.mouse.send([(EV.KEY, b, 1)]) }
        } else if mouseButtons.remove(b) != nil {
            inputs.mouse.send([(EV.KEY, b, 0)])
        }
    }

    func scroll(_ e: NSEvent) {
        guard inputs != nil, !pauseView.shown, !guestAsleep else { return }
        if !captured {
            guard inPicture(e) else { return }
            if usesTablet { moveTablet(e) } else { moveEmulated(e) }
        }
        // 120 = one wheel notch. Precise (trackpad) deltas are points: ~30 pt per notch.
        let scale = e.hasPreciseScrollingDeltas ? 4.0 : 120.0
        sendWheel(hiResY: Double(e.scrollingDeltaY) * scale, hiResX: -Double(e.scrollingDeltaX) * scale)
    }

    /// Wheel motion in 1/120-notch units (positive y = up, positive x = right), emitted as
    /// REL_*_HI_RES plus whole REL_WHEEL/REL_HWHEEL notches.
    func sendWheel(hiResY: Double, hiResX: Double) {
        guard let inputs else { return }
        flushRelative()
        let vy = hiResY + wheelHiRemainder.0
        let vx = hiResX + wheelHiRemainder.1
        let hy = Int32(vy.rounded(.towardZero)), hx = Int32(vx.rounded(.towardZero))
        wheelHiRemainder = (vy - Double(hy), vx - Double(hx))
        wheelLoAccum.0 += hy
        wheelLoAccum.1 += hx
        let ly = wheelLoAccum.0 / 120, lx = wheelLoAccum.1 / 120
        wheelLoAccum.0 -= ly * 120
        wheelLoAccum.1 -= lx * 120
        var ev: [(UInt16, UInt16, Int32)] = []
        if hy != 0 { ev.append((EV.REL, REL.WHEEL_HI_RES, hy)) }
        if hx != 0 { ev.append((EV.REL, REL.HWHEEL_HI_RES, hx)) }
        if ly != 0 { ev.append((EV.REL, REL.WHEEL, ly)) }
        if lx != 0 { ev.append((EV.REL, REL.HWHEEL, lx)) }
        (!captured && usesTablet ? inputs.tablet : inputs.mouse).send(ev)
    }
}
