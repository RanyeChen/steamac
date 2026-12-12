import Combine
import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import QuartzCore

extension WindowController {

    /// Boot / shutdown progress always stays on screen until `ready`: the full overlay, or the
    /// compact pill once the user clicked / pressed a key in the window (or after 15 minutes, or
    /// with Settings > General's overlay off). Clicking the pill or View > Show Boot Progress
    /// expands it again; a shutdown / reboot starts with the full overlay again. Provisioning and
    /// the Steam client download / install keep the full overlay up (`keepOverlayStages`).
    func attach(progress: BootProgress) {
        self.progress = progress
        overlay.update(progress.state)
        let previous = progress.onChange
        progress.onChange = { [weak self] s in previous?(s); self?.progressChanged(s) }
        let previousFocus = progress.onFocus
        progress.onFocus = { [weak self] f in previousFocus?(f); self?.guestFocusChanged(f) }
        progress.onFocusSurface = { [weak self] s in self?.guestSurfaceChanged(s) }
        let previousCursor = progress.onCursorVisible
        progress.onCursorVisible = { [weak self] v in previousCursor?(v); self?.view.guestCursorVisibility(v) }
        let previousCursorImage = progress.onCursorImage
        progress.onCursorImage = { [weak self] w, h, xhot, yhot, bgra in
            previousCursorImage?(w, h, xhot, yhot, bgra)
            self?.view.guestCursorImage(width: w, height: h, xhot: xhot, yhot: yhot, bgra: bgra)
        }
        let previousCursorPosition = progress.onCursorPosition
        progress.onCursorPosition = { [weak self] x, y, w, h in
            previousCursorPosition?(x, y, w, h)
            self?.view.guestCursorPosition(x: x, y: y, windowWidth: w, windowHeight: h)
        }
        progress.onCursorReport = { [weak self] report in self?.gameCursorReport = report }
        let previousReady = progress.onReady
        progress.onReady = { [weak self] in previousReady?(); self?.overlay.hide(launch: true) }
        let previousShutdown = progress.onShutdown
        progress.onShutdown = { [weak self] reboot in
            previousShutdown?(reboot)
            guard let self else { return }
            self.overlayCollapsed = false
            self.collapseIsSticky = false
            if self.settings.showOverlay { self.overlay.show() }
            self.pauseView.hide(animated: false)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 15 * 60) { [weak self] in
            guard let self, let p = self.progress, p.state.phase == .boot, self.overlay.shown else { return }
            self.collapseOverlay("still booting after 15 min", sticky: true)
        }
        updatePill()
        updateTitle()
    }

    func progressChanged(_ s: ProgressState) {
        overlay.update(s)
        // Entering a download-type stage after a click / key collapsed the overlay: full overlay again.
        if s.phase == .boot, Self.keepOverlayStages.contains(s.stageId), overlayCollapsed, !collapseIsSticky,
           settings.showOverlay, !overlay.shown {
            overlayCollapsed = false
            log("overlay: expanded for \(s.stageId)")
            overlay.show()
        }
        updatePill()
        updateTitle()
        updateNoPictureGate()
    }

    /// Booting or shutting down (not `ready` yet, or no longer).
    var bootOrShutdown: Bool { progress.map { $0.state.phase != .running } ?? false }

    /// The pill shows the boot / shutdown progress whenever the full overlay is not up, else the
    /// no-picture guard's report (after `ready`); hidden (fading) otherwise.
    func updatePill() {
        let content: ProgressPillView.Content?
        if overlay.shown {
            content = nil
        } else if let p = progress?.state, p.phase != .running {
            content = ProgressPillView.Content(p)
        } else if let r = noPictureReport {
            content = ProgressPillView.Content(title: r.title, detail: r.detail, fraction: nil)
        } else {
            content = nil
        }
        if let content {
            pill.update(content)
            pill.show()
        } else {
            pill.hide()
        }
        refreshHostCursor()
    }

    /// Full overlay → pill (the progress stays on screen; input goes through). `sticky`: the menu
    /// or the timeout, which download-type stages respect until `ready`.
    private func collapseOverlay(_ why: String, sticky: Bool = false) {
        guard overlay.shown, progress?.isShrinking != true else { return }
        if bootOrShutdown {
            overlayCollapsed = true
            collapseIsSticky = sticky
            log("overlay: collapsed to pill (\(why))")
        }
        overlay.hide()
    }

    /// Click on the pill: back to the full overlay.
    func expandPill() {
        guard bootOrShutdown, !overlay.shown else { return }
        overlayCollapsed = false
        collapseIsSticky = false
        log("overlay: expanded from pill (click)")
        overlay.show()
    }

    /// Menu "Show Boot Progress": expand the pill / collapse the overlay (after `ready`: show / hide
    /// the overlay).
    func toggleOverlay() {
        if overlay.shown {
            collapseOverlay("menu", sticky: true)
        } else {
            if bootOrShutdown { log("overlay: expanded from pill (menu)") }
            overlayCollapsed = false
            collapseIsSticky = false
            overlay.show()
        }
    }

    /// Menu "Show Metal Performance HUD" / Ctrl+Cmd+P: flips the setting (persisted, Settings > Display).
    func toggleMetalHUD() {
        // Both callers are AppKit's main-thread menu/event dispatch, even though this
        // controller predates actor annotations.
        MainActor.assumeIsolated {
            guard settings.metalHUD || MetalHUD.confirmEnable(current: settings.metalHUD, nextDriver: settings.vulkanDriver) else { return }
            settings.metalHUD.toggle()
        }
    }

    func applyMetalHUD(_ on: Bool) {
        let shown = MetalHUD.visible(requested: on)
        view.metalHUD = shown
        CrashReporting.metalHUDChanged()
        log("display: Metal Performance HUD \(shown ? "on" : "off") (library \(MetalHUD.loaded ? "loaded" : "not loaded"))")
        if on && MetalHUD.driver == .kosmickrisp { log("display: \(MetalHUD.kosmicKrispNote)") }
        if on && !shown { log("display: enabling the Metal Performance HUD requires a VM restart") }
        view.redraw()   // the HUD changes with the next present; an idle guest sends none
    }

    func applySuperResolution(_ on: Bool) {
        view.renderer.superResolution = on
        log("display: MetalFX super resolution \(on ? "on" : "off")"
            + (on && !Renderer.superResolutionSupported ? " (not supported on this GPU)" : ""))
        view.redraw()   // an idle guest sends no new frame
    }

    /// The GPU-idle indicator follows `ready`, the overlay (never while it is up or the guest shuts
    /// down), game focus, the guest heartbeat and Settings > General.
    func attach(stall: StallMonitor) {
        self.stall = stall
        stall.enabled = settings.showStallIndicator
        stall.gameFocused = focusedGame != nil
        if let progress {
            let previous = progress.onChange
            progress.onChange = { [weak self] s in previous?(s); self?.updateStallGate() }
            let previousAlive = progress.onAlive
            progress.onAlive = { [weak stall] ms, load in previousAlive?(ms, load); stall?.alive(uptimeMs: ms, load: load) }
        }
        subscriptions.append(settings.$showStallIndicator.dropFirst().receive(on: DispatchQueue.main).sink { [weak stall] on in
            log("stall: indicator \(on ? "on" : "off")")
            stall?.enabled = on
        })
        updateStallGate()
        stall.start()
    }

    /// The shader-compile card follows `ready` and the overlay like the GPU-idle card, and
    /// Settings > Shaders; the owner sets the game / VM pauses.
    func attach(compiles: ShaderCompileMonitor) {
        self.compiles = compiles
        compiles.enabled = settings.showShaderCompiles
        compiles.includeBackground = settings.shaderCompilesBackground
        subscriptions.append(settings.$showShaderCompiles.dropFirst().receive(on: DispatchQueue.main).sink { [weak compiles] on in
            log("shaders: indicator \(on ? "on" : "off")")
            compiles?.enabled = on
        })
        subscriptions.append(settings.$shaderCompilesBackground.dropFirst().receive(on: DispatchQueue.main).sink { [weak compiles] on in
            log("shaders: indicator counts \(on ? "every compile" : "what the screen waits for")")
            compiles?.includeBackground = on
        })
        updateStallGate()
        compiles.start()
    }

    func updateStallGate() {
        let suppressed = overlay.shown || bootOrShutdown
        stall?.suppressed = suppressed
        compiles?.suppressed = suppressed
    }

    /// "Waiting for SteamOS to draw…" in the pill after `ready` (never during game focus, sleep,
    /// a paused game or a paused VM; `vmPaused` is set by the owner).
    func attach(noPicture: NoPictureGuard) {
        self.noPicture = noPicture
        if let progress {
            let previousAlive = progress.onAlive
            progress.onAlive = { [weak noPicture] ms, load in previousAlive?(ms, load); noPicture?.alive() }
            noPicture.lastKnown = { [weak progress] in
                progress.flatMap { $0.state.phase == .running ? $0.state.detail : nil }
            }
        }
        noPicture.onChange = { [weak self] report in
            self?.noPictureReport = report
            self?.updatePill()
        }
        updateNoPictureGate()
        noPicture.start()
    }

    func updateNoPictureGate() {
        guard let noPicture else { return }
        noPicture.ready = progress.map { $0.state.phase == .running } ?? false
        noPicture.gameFocused = focusedGame != nil
        noPicture.gamePaused = pausedGame != nil
        noPicture.asleep = guestAsleep
    }

    /// The user interacted with the guest: a visible overlay gets out of the way (input still goes
    /// through); before `ready` the progress stays on screen as the pill. While the guest downloads
    /// or installs the Steam client or provisions a new disk the overlay stays up: the guest shows
    /// nothing to interact with then (View → Show Boot Progress still collapses it).
    func userInput(_ what: String) {
        guard overlay.shown else { return }
        if let p = progress?.state, p.phase == .boot, Self.keepOverlayStages.contains(p.stageId) { return }
        collapseOverlay(what)
    }

    /// Boot stages during which input does not collapse the overlay.
    private static let keepOverlayStages: Set<String> = ["provision", "steam-download", "steam-install"]

    /// Read back the next presented drawable; `composite` = drawable with the overlay, the
    /// GPU-idle indicator, the notice card, the progress pill, the "Game paused" / "SteamOS is sleeping" cards and
    /// the "Resuming…" chip on top, at 2x.
    func captureWindow(_ done: @escaping (_ drawable: CGImage?, _ composite: CGImage?) -> Void) {
        view.renderer.captureNextDraw = { [weak self] bytes, w, h in
            DispatchQueue.main.async {
                let drawable = PNG.image(bgra: bytes, width: w, height: h)
                guard let self else { return done(drawable, nil) }
                var composite = self.overlay.renderImage(scale: 2, under: drawable)
                composite = self.stallView.renderImage(scale: 2, under: composite)
                composite = self.compileView.renderImage(scale: 2, under: composite)
                composite = self.noticeView.renderLayerImage(scale: 2, under: composite)
                composite = self.pill.renderLayerImage(scale: 2, under: composite)
                for v in [self.pauseView, self.sleepView, self.resumeChip] as [NSView] {
                    composite = v.renderLayerImage(scale: 2, under: composite)
                }
                done(drawable, composite)
            }
        }
        view.redraw()
    }

    /// The window as the window server composites it, Metal HUD included (the HUD is not part of
    /// the drawable). CGWindowListCreateImage is unavailable in the macOS 15 SDK but still captures
    /// the process's own windows without Screen Recording permission; looked up at run time.
    func windowServerImage() -> CGImage? {
        typealias CreateImage = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { return nil }   // RTLD_DEFAULT
        let create = unsafeBitCast(sym, to: CreateImage.self)
        // kCGWindowListOptionIncludingWindow, kCGWindowImageBoundsIgnoreFraming
        return create(.null, 1 << 3, UInt32(window.windowNumber), 1 << 0)?.takeRetainedValue()
    }
}
