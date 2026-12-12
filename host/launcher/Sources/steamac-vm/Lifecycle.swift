import AppKit
import CKrun
import Darwin
import Foundation

/// Graceful shutdown policy shared by window close, menu, signals and the console escape; window
/// close / menu Suspend / Dock click / Quit while suspended (SuspendController).
final class Lifecycle: NSObject, NSApplicationDelegate {
    /// Restored on our own exit() paths (libkrun's _exit skips atexit; the supervisor restores then).
    nonisolated(unsafe) static var console: Console?
    var vm: VM?
    var progress: BootProgress?
    weak var window: WindowController?
    var settingsWindow: SettingsWindowController?
    var settingsContext: SettingsContext?
    var suspender: SuspendController?
    /// Opens Report a Problem over the VM window.
    var gameProfiles: GameProfileController?
    var report: (() -> Void)?
    private var requestedAt: Date?
    /// SteamOS can take ~2 min to stop (systemd stop-job timeouts) before libkrun exits.
    static let gracePeriod: TimeInterval = 180

    private var shrinkingHome: Bool { progress?.isShrinking == true }

    private func requireShrinkFinished() -> Bool {
        guard shrinkingHome else { return true }
        log("shrink-disk: shutdown, restart and updates are unavailable until the disk is ready")
        window?.setStatus(String(localized: "Wait until the disk shrink is finished."))
        return false
    }

    /// Force quit: no relaunch even if a restart was pending; the status tells the supervisor the
    /// user asked for it (CrashReporting.forceQuitStatus).
    private func forceQuit() -> Never {
        log("force quit")
        if let dir = Supervisor.runDir { try? FileManager.default.removeItem(atPath: Supervisor.rebootMarker(dir)) }
        exit(CrashReporting.forceQuitStatus)
    }

    func requestShutdown(force: Bool = false) {
        guard requireShrinkFinished() else { return }
        CrashReporting.noteUserExit()
        if let at = requestedAt {
            // A terminal ^C reaches both the supervisor and us; its forwarded copy is not a second request.
            if !force && Date().timeIntervalSince(at) < 1 { return }
            forceQuit()
        }
        if force { forceQuit() }
        requestedAt = Date()
        // A paused guest cannot see the power key: let it run (window back, shutdown overlay). One
        // that slept finishes its sleep job first (logind ignores the key while that runs).
        suspender?.resume(origin: "shutdown")
        let pressPowerKey = { [weak self] in
            guard let vm = self?.vm, vm.requestShutdown() else {
                log("no guest power key available; exiting")
                exit(0)
            }
            log("power key sent to guest; repeat the request to force quit")
        }
        progress?.hostRequestedShutdown()
        window?.setStatus(String(localized: "shutting down… (close again to force quit)"))
        startGraceTimer()
        if let suspender { suspender.whenAwake(pressPowerKey) } else { pressPowerKey() }
    }

    /// The supervisor is gone (killed; gvproxy went with it): shut the guest down cleanly. Never a
    /// force quit: exiting cuts a shutdown already under way short (the guest's disk), so that one
    /// just continues.
    func supervisorExited() {
        guard requestedAt == nil else {
            log("launcher supervisor exited; the guest's shutdown continues")
            return
        }
        log("launcher supervisor exited; shutting the guest down")
        requestShutdown()
    }

    /// Sparkle's Install and Relaunch (SparkleUpdates): SteamOS powers off as with Shut Down
    /// (power key, grace period, never a force quit); Sparkle installs once the launcher is gone.
    /// A shutdown or restart already under way serves (a restart became the update's relaunch).
    func shutdownForUpdate() {
        guard requireShrinkFinished() else { return }
        if requestedAt != nil { log("update: SteamOS is already shutting down"); return }
        if let progress, case .shutdown = progress.state.phase { log("update: SteamOS is already shutting down"); return }
        requestShutdown()
    }

    /// "Restart VM" (menu / Settings): power the guest off cleanly, then the supervisor boots it
    /// again with the current settings.
    func requestRestart() {
        guard requireShrinkFinished() else { return }
        CrashReporting.noteUserExit()
        guard requestedAt == nil, let vm, let progress else { return }
        requestedAt = Date()
        suspender?.resume(origin: "restart")
        progress.hostRequestedRestart()   // onRebootIntent writes the supervisor's reboot marker
        settingsContext?.restartRequested = true
        window?.setStatus(String(localized: "restarting… (close to force quit)"))
        startGraceTimer()
        let pressPowerKey = {
            guard vm.requestShutdown() else {
                log("no guest power key available; restarting the VM process")
                exit(0)
            }
            log("restart: power key sent to guest; the VM starts again once it is off")
        }
        if let suspender { suspender.whenAwake(pressPowerKey) } else { pressPowerKey() }
    }

    private func startGraceTimer() {
        DispatchQueue.main.asyncAfter(deadline: .now() + Lifecycle.gracePeriod) {
            log("guest did not power off within \(Int(Lifecycle.gracePeriod)) s; forcing exit")
            exit(1)
        }
    }

    /// Window close button / Cmd+W: Settings > General "When closing the window" (also while
    /// SteamOS sleeps: Suspend hides the window, Shut Down wakes it to power off). Closing again
    /// while SteamOS shuts down force-quits (requestShutdown).
    func windowCloseRequested() {
        if requestedAt == nil, LauncherSettings.shared.closeAction == .suspend, suspend(origin: "window close") { return }
        requestShutdown()
    }

    /// The VM may be paused (suspend, guest sleep): not while SteamOS shuts down or restarts (it
    /// must run to finish).
    var canPause: Bool {
        !shrinkingHome && requestedAt == nil && (progress.map { if case .shutdown = $0.state.phase { return false } else { return true } } ?? true)
    }

    @discardableResult
    func suspend(origin: String) -> Bool {
        guard canPause, let suspender else { return false }
        return suspender.suspend(origin: origin)
    }

    /// Dock icon click / opening the app again: resume a suspended VM (its window comes back
    /// with it), wake a sleeping one (AppKit's default then brings a minimized window back).
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard let suspender, suspender.paused else { return true }
        let hidden = suspender.suspended
        suspender.resume(origin: "reopen: Dock icon or opening the app")
        return !hidden
    }

    /// Dock "Quit" / Cmd+Q / logout: shut the guest down instead of killing it. While suspended
    /// a user's Quit asks first (the suspended state is lost; SuspendController.askQuit, answered
    /// later without a modal loop); logout / restart / shutdown of the Mac does not.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard requireShrinkFinished() else { return .terminateCancel }
        // Sparkle's installer asks the app to quit once the update is handed over; SteamOS's
        // shutdown for it is under way (shutdownForUpdate): another request would force-quit.
        if Lifecycle.quitByUpdater {
            log("update: quit request from Sparkle's installer: SteamOS's shutdown for the update is under way")
            return .terminateCancel
        }
        if requestedAt == nil, let suspender, suspender.suspended, !Lifecycle.quitBySystem {
            suspender.askQuit { [weak self] in self?.requestShutdown() }
            return .terminateCancel
        }
        requestShutdown()
        return .terminateCancel
    }

    private static var quitByUpdater: Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              let pid = event.attributeDescriptor(forKeyword: AEKeyword(keySenderPIDAttr))?.int32Value, pid > 0 else { return false }
        return SparkleUpdates.isUpdater(pid: pid)
    }

    /// The quit Apple event comes from a logout, restart or shutdown of the Mac.
    private static var quitBySystem: Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              let reason = event.attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason))?.enumCodeValue else { return false }
        return [kAELogOut, kAEReallyLogOut, kAEShowRestartDialog, kAEShowShutdownDialog, kAERestart, kAEShutDown]
            .map { OSType($0) }.contains(reason)
    }

    @objc func menuSuspend() {
        if let suspender, suspender.suspended { suspender.resume(origin: "menu") } else { suspend(origin: "menu") }
    }
    @objc func menuShutdown() { requestShutdown() }
    @objc func menuRestart() { requestRestart() }
    @objc func menuForceQuit() { requestShutdown(force: true) }
    @objc func menuFullscreen() { window?.window.toggleFullScreen(nil) }
    @objc func menuGrab() { window?.grabPointer() }
    @objc func menuOverlay() { window?.toggleOverlay() }
    @objc func menuMetalHUD() { window?.toggleMetalHUD() }
    @objc func menuSettings() { if requireShrinkFinished() { settingsWindow?.show() } }
    @objc func menuReport() { report?() }
    @objc func menuCheckForUpdates() { if requireShrinkFinished() { UpdateChecker.shared.menuAction() } }
}

extension Lifecycle: NSMenuItemValidation {
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if shrinkingHome, let action = item.action,
           [#selector(menuShutdown), #selector(menuRestart), #selector(menuForceQuit),
            #selector(menuSuspend), #selector(menuSettings), #selector(menuCheckForUpdates)].contains(action) {
            return false
        }
        if item.action == #selector(menuMetalHUD) {
            item.state = LauncherSettings.shared.metalHUD ? .on : .off
            // libMTLHud's own item (MainMenu.adoptHUDMenuItems): titled and ticked like the View menu item.
            if item.tag == MainMenu.adoptedHUDItemTag { item.title = String(localized: "Show Metal Performance HUD (Ctrl+Cmd+P)") }
            item.toolTip = MetalHUD.driver == .kosmickrisp ? MetalHUD.kosmicKrispNote : MetalHUD.restartNote
        }
        if item.action == #selector(menuCheckForUpdates) {
            item.title = UpdateChecker.shared.menuTitle
            item.badge = UpdateChecker.shared.available != nil
                ? NSMenuItemBadge(string: String(localized: "New", comment: "Badge on a menu item when an update is available"))
                : nil
        }
        if item.action == #selector(menuSuspend) {
            let suspended = suspender?.suspended ?? false
            item.title = suspended ? String(localized: "Resume", comment: "App menu: resume the suspended VM")
                                   : String(localized: "Suspend", comment: "App menu: freeze the VM in memory")
            return suspender != nil && requestedAt == nil
        }
        return true
    }
}
