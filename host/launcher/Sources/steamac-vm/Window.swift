import Combine
import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import QuartzCore

final class WindowController: NSObject, NSWindowDelegate {
    let window: NSWindow
    let view: VMView
    let inputs: VMInputs?
    let mouseMode: MouseMode
    private let baseTitle: String
    var onCloseRequest: (() -> Void)?
    /// Ctrl+Cmd+S while the VM window has the keyboard (the menu's Suspend).
    var onSuspendRequest: (() -> Void)?
    /// Cmd+, while the VM window has the keyboard (keys otherwise all go to the guest).
    var onOpenSettings: (() -> Void)?
    /// Launcher settings (live values: overlay, follow window size, mouse auto-capture).
    let settings: LauncherSettings
    var subscriptions: [AnyCancellable] = []
    /// FX boot/shutdown overlay, layered over the Metal view.
    let overlay: OverlayView
    /// "Still working" card shown when the guest GPU goes idle (StallMonitor), above the overlay.
    let stallView: StallIndicatorView
    /// Short notices near the bottom: a game closed (Report…), low memory at a game start.
    let noticeView: NoticeCardView
    var stall: StallMonitor?
    /// "Compiling shaders…" card in the upper left (ShaderCompileMonitor), above the GPU-idle card.
    let compileView: StallIndicatorView
    var compiles: ShaderCompileMonitor?
    /// Compact boot / shutdown progress while the full overlay is not up before `ready`, and the
    /// no-picture guard's report after it (bottom centre, above the GPU-idle card).
    let pill: ProgressPillView
    var noPicture: NoPictureGuard?
    var noPictureReport: NoPictureGuard.Report?
    /// "Game paused" (GamePause confirmed a frozen game), above everything else.
    let pauseView: PauseOverlayView
    /// App id shown as paused (nil = not paused).
    private(set) var pausedGame: Int?
    /// "SteamOS is sleeping" (the guest went to sleep, SuspendController paused the VM).
    let sleepView: PauseOverlayView
    /// The guest sleeps: nothing reaches it; the first click, key or controller button wakes it.
    private(set) var guestAsleep = false
    /// A click / key while the guest sleeps (argument: what it was, for the log).
    var onWakeRequest: ((String) -> Void)?
    /// "Resuming…" chip after a suspend, until the guest's next frame.
    let resumeChip: ResumeChipView
    /// Buttons whose press was swallowed (it resumed a paused game or woke the guest): their
    /// release is too.
    var swallowedButtons = Set<UInt16>()
    /// Same for keys (macOS key codes) that woke the guest.
    var swallowedKeys = Set<UInt16>()
    var progress: BootProgress?
    /// The boot / shutdown overlay is collapsed into the pill (click / key, menu, 15 min); a new
    /// shutdown, the pill or the menu expands it again.
    var overlayCollapsed = false
    /// Collapsed by View → Show Boot Progress or the 15-minute timeout: download-type stages do
    /// not re-expand it (a click / key collapse is undone when one starts).
    var collapseIsSticky = false

    var pressedKeys = Set<UInt16>()
    var tabletButtons = Set<UInt16>()
    var mouseButtons = Set<UInt16>()
    var lastAbs: (Int32, Int32) = (-1, -1)
    var captured = false
    /// The Mac cursor is hidden over the picture (updateHostCursor); one NSCursor.hide while set.
    var hostCursorHidden = false
    /// Last reported presentation state; log changes, not every mouse motion / wmtr present.
    var lastCursorPresentation: (captured: Bool, covered: Bool, hidden: Bool, overlay: Bool)?
    var relRemainder = (0.0, 0.0)
    // Captured relative motion is summed and sent at most every relInterval: high-rate mice (3-6k
    // events/s measured on a swipe) flood Wine's raw input under FEX and stall the game's frames.
    var relPending: (Int32, Int32) = (0, 0)
    var relLastSent: CFTimeInterval = 0
    var relFlushScheduled = false
    static let relInterval: CFTimeInterval = 0.004
    /// Auto mode: where the guest cursor is (guest pixels); nil = unknown, re-anchor first.
    var guestCursor: (Int, Int)?
    /// Last position in the game's X window coordinates, including when its X cursor is blank.
    var gameCursorReport: GuestCursorReport?
    var lastPointerMotion = Date.distantPast
    /// The surface gamescope moves the cursor on, in its pixels, as the agent reports it with
    /// each focus line (nil = not reported: the display).
    var guestSurface: (Int, Int)?
    /// What the guest says has focus (progress agent `focus …`); Steam until told otherwise.
    var guestFocus: GuestFocus = .steam

    /// Window-title hint for a few seconds, then back to the regular status.
    var statusFlashWork: DispatchWorkItem?
    var wheelHiRemainder = (0.0, 0.0)   // (vertical, horizontal) in 1/120 notch units
    var wheelLoAccum: (Int32, Int32) = (0, 0)
    var scanoutSize: (Int, Int)
    /// Guest display should become (width, height) px: the window's content size in points times
    /// `pixelScale`.
    var onGuestSizeRequest: ((Int, Int) -> Void)?
    private var requestedGuestSize: (Int, Int)
    private var preStreamGuestSize: (Int, Int)
    private var guestResizeWork: DispatchWorkItem?
    private var inFullScreenTransition = false
    static let minGuestSize = NSSize(width: Geometry.minGuestWidth, height: Geometry.minGuestHeight)
    /// Guest pixels per window point for this session (Settings > Display > Retina resolution:
    /// the screen's backing scale at boot, else 1).
    let pixelScale: Double
    /// Settle time after the last size change before the guest is asked to switch modes.
    static let guestResizeDebounce: TimeInterval = 0.25

    /// `width` x `height`: initial content size in points; the guest display is that times `pixelScale`.
    init(title: String, width: Int, height: Int, pixelScale: Double = 1, renderer: Renderer, inputs: VMInputs?,
         mouseMode: MouseMode) {
        self.inputs = inputs
        self.mouseMode = mouseMode
        self.baseTitle = title
        self.pixelScale = pixelScale
        let guest = WindowController.guestSize(points: CGSize(width: width, height: height), scale: pixelScale)
        self.scanoutSize = guest
        self.requestedGuestSize = guest
        self.preStreamGuestSize = guest
        let rect = NSRect(x: 0, y: 0, width: width, height: height)
        let screen = WindowController.targetScreen()
        window = NSWindow(contentRect: rect, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false, screen: screen)
        view = VMView(frame: rect, renderer: renderer, contentPixelSize: CGSize(width: guest.0, height: guest.1))
        overlay = OverlayView(frame: rect)
        stallView = StallIndicatorView(frame: rect)
        compileView = StallIndicatorView(frame: rect, placement: .topLeft)
        noticeView = NoticeCardView(frame: rect)
        pill = ProgressPillView(frame: rect)
        pauseView = PauseOverlayView(frame: rect)
        sleepView = PauseOverlayView(frame: rect, style: .sleeping)
        resumeChip = ResumeChipView(frame: rect)
        settings = LauncherSettings.shared
        super.init()
        window.title = title
        window.contentView = view
        window.delegate = self
        window.collectionBehavior = [.fullScreenPrimary, .managed]
        window.acceptsMouseMovedEvents = true
        window.isReleasedWhenClosed = false
        window.backgroundColor = .black
        window.contentMinSize = WindowController.minGuestSize
        fitToScreen(width: width, height: height)
        window.center()
        view.controller = self
        overlay.frame = view.bounds
        view.addSubview(overlay)
        stallView.frame = view.bounds
        view.addSubview(stallView)
        compileView.frame = view.bounds
        view.addSubview(compileView)
        noticeView.frame = view.bounds
        view.addSubview(noticeView)
        pill.frame = view.bounds
        view.addSubview(pill)
        pill.onClick = { [weak self] in self?.expandPill() }
        pill.clickable = { [weak self] in self.map { $0.bootOrShutdown && !$0.captured } ?? false }
        overlay.onVisibilityChange = { [weak self] _ in
            self?.updateStallGate()
            self?.updatePill()
        }
        stallView.onVisibilityChange = { [weak self] in self?.refreshHostCursor() }
        noticeView.onVisibilityChange = { [weak self] in self?.refreshHostCursor() }
        pauseView.frame = view.bounds
        view.addSubview(pauseView)
        sleepView.frame = view.bounds
        view.addSubview(sleepView)
        resumeChip.frame = view.bounds
        view.addSubview(resumeChip)
        updateTitle()
        // @Published fires before the change: evaluate on the next main-queue turn.
        subscriptions.append(settings.$followWindowSize.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] on in
            log("display: follow window size \(on ? "on" : "off")")
            if on { self?.scheduleGuestResize() }
        })
        subscriptions.append(settings.$showOverlay.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] on in
            guard let self, self.progress?.isShrinking != true else { return }
            if !on { self.overlay.hide() }
            else if self.bootOrShutdown, !self.overlayCollapsed { self.overlay.show() }
        })
        subscriptions.append(settings.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in
            guard let self else { return }
            if self.captured && self.mouseMode == .auto && !self.clickCaptures { self.releasePointer() }
            self.updateTitle()
        })
        // Only injected when enabled at boot; hiding an injected HUD cannot unload its handlers.
        applyMetalHUD(settings.metalHUD)
        subscriptions.append(settings.$metalHUD.dropFirst().removeDuplicates().receive(on: DispatchQueue.main).sink { [weak self] on in
            self?.applyMetalHUD(on)
        })
        applySuperResolution(settings.superResolution)
        subscriptions.append(settings.$superResolution.dropFirst().removeDuplicates().receive(on: DispatchQueue.main).sink { [weak self] on in
            self?.applySuperResolution(on)
        })
    }

    func show() {
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(self.view)
        NSApp.activate()
    }

    /// The screen the window opens on: the one under the mouse pointer, else the main screen.
    static func targetScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
    }

    /// Initial content size: the requested size in points (Retina: 2x2 physical pixels each), shrunk
    /// to fit the screen's visible area below the title bar. Also the basis of the default EDID size.
    static func initialContentSize(width: Int, height: Int, screen: NSScreen?) -> NSSize {
        var size = NSSize(width: width, height: height)
        if let vf = screen?.visibleFrame {
            let chrome = NSWindow.frameRect(forContentRect: NSRect(origin: .zero, size: size),
                                            styleMask: [.titled, .closable, .miniaturizable, .resizable]).height - size.height
            let s = min(1, vf.width / size.width, (vf.height - chrome) / size.height)
            size = NSSize(width: (size.width * s).rounded(.down), height: (size.height * s).rounded(.down))
        }
        return size
    }

    private func fitToScreen(width: Int, height: Int) {
        window.setContentSize(WindowController.initialContentSize(width: width, height: height,
                                                                  screen: window.screen ?? NSScreen.main))
    }

    /// The guest switched its scanout size. The window does not follow (the guest follows the
    /// window); frames of any size are scaled to fit, so old-size frames bridge the switch.
    func scanoutResized(width: Int, height: Int) {
        view.contentPixelSize = CGSize(width: width, height: height)
        scanoutSize = (width, height)
        view.redraw()
        refreshHostCursor()   // the black bars moved
    }

    /// Largest window content size (even, >= the 800x500 minimum) that fits the visible frame of
    /// the screen the VM window opens on (the one under the pointer), below the title bar.
    static func fitToScreenSize() -> (Int, Int) { ScreenMetrics.current().fitContentSize() }

    /// Guest size for the current window: content size in points times `pixelScale`.
    func guestSizeForWindow() -> (Int, Int) {
        WindowController.guestSize(points: view.bounds.size, scale: pixelScale)
    }

    /// Guest display size for a content size in points at `scale` guest pixels per point: rounded
    /// down to even, at least `minGuestSize`, at most VM.maxDisplaySide per side (a scale above 1
    /// is lowered, keeping the aspect, until the longer side fits).
    static func guestSize(points: CGSize, scale: Double) -> (Int, Int) {
        Geometry.guestSize(width: Double(points.width), height: Double(points.height), scale: scale)
    }

    /// Set while the VM is paused (suspended, guest asleep): window size changes (leaving full
    /// screen before the window hides, resizes while it sleeps) do not resize the guest until it
    /// runs again.
    var holdGuestSize = false {
        didSet {
            if oldValue && !holdGuestSize {
                if restoreStreamDisplay { endStreamDisplay() } else { scheduleGuestResize() }
            }
        }
    }
    /// Separate from the suspend hold: ending a stream must not release a paused VM's hold.
    private var streamHoldsGuestSize = false
    private var restoreStreamDisplay = false

    func beginStreamDisplay(width: Int, height: Int) {
        if !streamHoldsGuestSize && !restoreStreamDisplay { preStreamGuestSize = requestedGuestSize }
        streamHoldsGuestSize = true
        restoreStreamDisplay = false
        guestResizeWork?.cancel()
        requestedGuestSize = (width, height)
        onGuestSizeRequest?(width, height)
    }

    func endStreamDisplay() {
        guard streamHoldsGuestSize || restoreStreamDisplay else { return }
        streamHoldsGuestSize = false
        restoreStreamDisplay = holdGuestSize
        guard !holdGuestSize else { return }
        let size = settings.followWindowSize ? guestSizeForWindow() : preStreamGuestSize
        requestedGuestSize = size
        onGuestSizeRequest?(size.0, size.1)
    }
    /// One-shot: the window has left full screen.
    var onDidExitFullScreen: (() -> Void)?

    /// Debounced: never during a live drag or a fullscreen transition (the last frame is scaled
    /// meanwhile); fires once the size has been stable for `guestResizeDebounce`.
    private func scheduleGuestResize() {
        guestResizeWork?.cancel()
        guard settings.followWindowSize else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.window.inLiveResize, !self.inFullScreenTransition,
                  !self.holdGuestSize, !self.streamHoldsGuestSize else { return }
            let size = self.guestSizeForWindow()
            guard size != self.requestedGuestSize else { return }
            self.requestedGuestSize = size
            self.onGuestSizeRequest?(size.0, size.1)
        }
        guestResizeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + WindowController.guestResizeDebounce, execute: work)
    }

    func windowDidEndLiveResize(_ notification: Notification) { scheduleGuestResize() }

    /// Programmatic / zoom-button resizes (no live resize session).
    func windowDidResize(_ notification: Notification) {
        if !window.inLiveResize && !inFullScreenTransition { scheduleGuestResize() }
        refreshHostCursor()
    }

    func windowWillEnterFullScreen(_ notification: Notification) { inFullScreenTransition = true }
    func windowWillExitFullScreen(_ notification: Notification) { inFullScreenTransition = true }
    func windowDidEnterFullScreen(_ notification: Notification) {
        inFullScreenTransition = false
        scheduleGuestResize()
        refreshHostCursor()
    }
    func windowDidExitFullScreen(_ notification: Notification) {
        inFullScreenTransition = false
        scheduleGuestResize()
        refreshHostCursor()
        if let done = onDidExitFullScreen {
            onDidExitFullScreen = nil
            done()
        }
    }
    func windowDidFailToEnterFullScreen(_ window: NSWindow) { inFullScreenTransition = false }
    func windowDidFailToExitFullScreen(_ window: NSWindow) { inFullScreenTransition = false }

    func setStatus(_ status: String?) {
        let title = status.map { String(localized: "\(baseTitle) — \($0)", comment: "Window title: app name and current status") } ?? baseTitle
        if window.title != title { window.title = title }
    }

    /// Before `ready` and during shutdown / reboot the title mirrors the progress
    /// ("Downloading Steam update 70%", "Starting Steam…", "Shutting down…").
    func updateTitle() {
        if guestAsleep {
            setStatus(String(localized: "sleeping — click to wake"))
        } else if pausedGame != nil {
            setStatus(String(localized: "paused", comment: "Window status: the game is paused"))
        } else if let s = progress.flatMap({ WindowController.progressStatus($0.state) }) {
            setStatus(captured ? String(localized: "\(s) — mouse captured, Ctrl+Option releases") : s)
        } else if captured {
            setStatus(String(localized: "mouse captured — Ctrl+Option releases"))
        } else if inputs != nil && clickCaptures {
            setStatus(String(localized: "click to capture the mouse"))
        } else {
            setStatus(nil)
        }
    }

    /// Window-title status for a boot / shutdown progress state; nil once Steam is ready.
    static func progressStatus(_ s: ProgressState) -> String? {
        let ellipsized = s.title.hasSuffix("…") || s.title.hasSuffix(".") ? s.title : s.title + "…"
        switch s.phase {
        case .running: return nil
        case .shutdown: return ellipsized
        case .boot:
            guard !s.indeterminate, s.fraction > 0 else { return ellipsized }
            let t = s.title.hasSuffix("…") ? String(s.title.dropLast()) : s.title
            return String(localized: "\(t) \(Int((s.fraction * 100).rounded(.down)))%")
        }
    }

    /// GamePause: the guest confirmed `appid` frozen (nil: running again). The card stays off
    /// while the boot/shutdown overlay is up or the guest sleeps.
    func gamePaused(_ appid: Int?) {
        pausedGame = appid
        if let appid, !overlay.shown, !guestAsleep {
            pauseView.show(gameName: settings.gameName(appid))
        } else {
            pauseView.hide()
        }
        updateTitle()
        updateNoPictureGate()
        refreshHostCursor()
    }

    /// SuspendController: the guest went to sleep (VM paused) / woke up. "Game paused" gives way
    /// to "SteamOS is sleeping" (GamePause freezes the game again after the wake if it still should).
    func guestSleeping(_ asleep: Bool) {
        guestAsleep = asleep
        if asleep {
            pauseView.hide(animated: false)
            sleepView.show(gameName: nil)
        } else {
            sleepView.hide()
        }
        refreshHostCursor()
        updateTitle()
        updateNoPictureGate()
    }

    /// First click / key while the guest sleeps: wake it (the event itself is swallowed).
    func wakeGuest(_ what: String) {
        log("input: \(what) wakes SteamOS (not sent to the guest)")
        onWakeRequest?(what)
    }
}

extension ScreenMetrics {
    /// The screen under the pointer (the one the VM window opens on), else the main screen.
    static func current() -> ScreenMetrics {
        guard let screen = WindowController.targetScreen() else { return .fallback }
        let style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable]
        let chrome = NSWindow.frameRect(forContentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
                                        styleMask: style).height - 100
        return ScreenMetrics(visibleWidth: Double(screen.visibleFrame.width),
                             visibleHeight: Double(screen.visibleFrame.height),
                             backingScaleFactor: Double(screen.backingScaleFactor),
                             titleBarHeight: Double(chrome))
    }
}
