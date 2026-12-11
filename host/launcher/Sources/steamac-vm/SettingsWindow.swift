import AppKit
import Combine
import CoreAudio
import GameController
import SwiftUI

/// What the Settings window needs from the running VM process (all optional: --selftest-settings
/// and the first-run sheet have no VM).
final class SettingsContext: ObservableObject {
    let settings: LauncherSettings
    /// Live audio controls; nil without a VM.
    let sound: SoundControl?
    /// Moonlight host; nil outside the windowed VM process.
    let streamHost: GameStreamHost?
    /// Graceful guest power-off + relaunch with the new settings; nil without a VM.
    var restart: (() -> Void)?
    /// Whether the running VM has the virtual gamepad / a sound device (next-start state).
    var vmHasPad: Bool
    var vmHasSound: Bool
    /// The running VM's main disk (nil without a VM).
    let diskPath: String?
    /// Reclaim sparse steamos.img space via guest fstrim (nil without a running VM).
    let compactDisk: DiskCompact?
    /// Opens Report a Problem over the Settings window (nil without a VM; set after the window exists).
    @Published var reportProblem: (() -> Void)?
    @Published var restartRequested = false
    /// HID could not open a Steam Controller / composite device: Settings > Controller shows a warning.
    @Published var needsInputMonitoring = false
    var showsInputMonitoringWarning: Bool {
        needsInputMonitoring && settings.virtualPad && (settings.padType == .auto || settings.padType == .steamController)
    }
    /// Asks macOS for Input Monitoring again (and the HID layer starts polling for a grant).
    var requestInputMonitoring: (() -> Void)?

    init(settings: LauncherSettings, sound: SoundControl?, restart: (() -> Void)?, vmHasPad: Bool, vmHasSound: Bool,
         diskPath: String? = nil, streamHost: GameStreamHost? = nil, compactDisk: DiskCompact? = nil) {
        self.settings = settings
        self.sound = sound
        self.streamHost = streamHost
        self.restart = restart
        self.vmHasPad = vmHasPad
        self.vmHasSound = vmHasSound
        self.diskPath = diskPath
        self.compactDisk = compactDisk
    }
}

/// Compaction runs while SteamOS is alive. Never enter an AppKit modal loop here: progress
/// heartbeats and StallMonitor polling both arrive on the main dispatch queue (STEAMAC-8).
final class DiskCompactAlert: NSObject {
    private static var standalone: [DiskCompactAlert] = []
    private let alert: NSAlert
    private let completion: (NSApplication.ModalResponse) -> Void

    private init(_ alert: NSAlert, completion: @escaping (NSApplication.ModalResponse) -> Void) {
        self.alert = alert
        self.completion = completion
    }

    static func present(_ alert: NSAlert, for parent: NSWindow?,
                        completion: @escaping (NSApplication.ModalResponse) -> Void = { _ in }) {
        let presenter = DiskCompactAlert(alert, completion: completion)
        if let parent, parent.isVisible {
            alert.beginSheetModal(for: parent) { response in
                presenter.alert.window.orderOut(nil)
                presenter.completion(response)
            }
        } else {
            // Match SuspendController's non-modal quit prompt when Settings was closed while
            // fstrim was running. Retain the presenter until its button dismisses the window.
            standalone.append(presenter)
            for button in alert.buttons {
                button.target = presenter
                button.action = #selector(buttonClicked)
            }
            alert.layout()
            (alert.window as? NSPanel)?.hidesOnDeactivate = false
            alert.window.center()
            alert.window.makeKeyAndOrderFront(nil)
        }
    }

    @objc private func buttonClicked(_ sender: NSButton) {
        guard let index = alert.buttons.firstIndex(of: sender) else { return }
        alert.window.orderOut(nil)
        Self.standalone.removeAll { $0 === self }
        completion(NSApplication.ModalResponse(rawValue: NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + index))
    }

    static func result(_ result: Result<DiskCompact.Outcome, OptionError>) -> NSAlert {
        let done = NSAlert()
        done.addButton(withTitle: String(localized: "OK"))
        switch result {
        case .success(let o):
            done.messageText = String(localized: "Disk space reclaimed")
            let reclaimed = o.reclaimed
            if reclaimed > 1 << 20 {
                done.informativeText = String(localized: "Allocated size went from \(DiskCompact.gb(o.beforeAllocated)) to \(DiskCompact.gb(o.afterAllocated)) (about \(DiskCompact.gb(UInt64(reclaimed))) less). APFS clones and snapshots may retain this space on the Mac.")
            } else {
                done.informativeText = String(localized: "SteamOS trimmed free blocks. Allocated size is still about \(DiskCompact.gb(o.afterAllocated)); little or nothing changed this time. The image may already be compact.")
            }
        case .failure(let error):
            done.messageText = String(localized: "Could not reclaim disk space")
            done.informativeText = error.localizedDescription
        }
        return done
    }
}

/// App menu "FX Steam Launcher → Settings…" (Cmd+,): toolbar-style tabs, one SwiftUI form each.
final class SettingsWindowController: NSObject, NSWindowDelegate {
    enum Tab: Int, CaseIterable {
        case general, display, mouse, controller, sound, streaming, games, shaders, advanced

        var name: String {
            switch self {
            case .general: return "general"
            case .display: return "display"
            case .mouse: return "mouse"
            case .controller: return "controller"
            case .sound: return "sound"
            case .streaming: return "streaming"
            case .games: return "games"
            case .shaders: return "shaders"
            case .advanced: return "advanced"
            }
        }

        var title: String {
            switch self {
            case .general: return String(localized: "General")
            case .display: return String(localized: "Display")
            case .mouse: return String(localized: "Mouse")
            case .controller: return String(localized: "Controller")
            case .sound: return String(localized: "Sound")
            case .streaming: return String(localized: "Streaming")
            case .games: return String(localized: "Games", comment: "Settings tab: game statistics")
            case .shaders: return String(localized: "Shaders", comment: "Settings tab: shader compilation and cache")
            case .advanced: return String(localized: "Advanced")
            }
        }

        var symbol: String {
            switch self {
            case .general: return "gearshape"
            case .display: return "display"
            case .mouse: return "computermouse"
            case .controller: return "gamecontroller"
            case .sound: return "speaker.wave.2"
            case .streaming: return "antenna.radiowaves.left.and.right"
            case .games: return "chart.bar.xaxis"
            case .shaders: return "square.stack.3d.up"
            case .advanced: return "slider.horizontal.3"
            }
        }

        /// Fixed content height per tab (grouped forms scroll beyond it).
        var height: CGFloat {
            switch self {
            case .general: return 830
            case .display: return 600
            case .mouse: return 470
            case .controller: return 620
            case .sound: return 440
            case .streaming: return 560
            case .games: return 620
            case .shaders: return 780
            case .advanced: return 720
            }
        }
    }

    /// Nine tabs with their Russian titles ("Дополнительно") fit the toolbar without its overflow menu
    static let width: CGFloat = 690
    let window: NSWindow
    private let tabs: SettingsTabController
    let context: SettingsContext
    private var subscriptions: [AnyCancellable] = []

    init(context: SettingsContext) {
        self.context = context
        tabs = SettingsTabController()
        tabs.tabStyle = .toolbar
        for tab in Tab.allCases {
            let root = SettingsTabRoot(tab: tab).environmentObject(context).environmentObject(context.settings)
            let host = NSHostingController(rootView: AnyView(root))
            host.sizingOptions = []
            host.view.frame = NSRect(x: 0, y: 0, width: SettingsWindowController.width, height: tab.height)
            host.title = tab.title
            let item = NSTabViewItem(viewController: host)
            item.label = tab.title
            item.image = NSImage(systemSymbolName: tab.symbol, accessibilityDescription: tab.title)
            tabs.addTabViewItem(item)
        }
        window = NSWindow(contentViewController: tabs)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.toolbarStyle = .preference
        window.isReleasedWhenClosed = false
        window.setFrameAutosaveName("FXSettings")
        super.init()
        window.delegate = self
        tabs.didSelect = { [weak self] tab in self?.fit(tab) }
        for changes in [context.$needsInputMonitoring.map { _ in () }.eraseToAnyPublisher(),
                        context.settings.$virtualPad.map { _ in () }.eraseToAnyPublisher(),
                        context.settings.$padType.map { _ in () }.eraseToAnyPublisher()] {
            subscriptions.append(changes.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] in
                guard let self, self.tabs.selectedTabViewItemIndex == Tab.controller.rawValue else { return }
                self.fit(.controller)
            })
        }
        fit(.general)
    }

    private func fit(_ tab: Tab) {
        let height = tab == .controller && context.showsInputMonitoringWarning ? 700 : tab.height
        let size = NSSize(width: SettingsWindowController.width, height: height)
        let frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: size))
        var f = window.frame
        f.origin.y += f.height - frame.height
        f.size = frame.size
        window.setFrame(f, display: true, animate: window.isVisible)
        window.title = tab.title
    }

    func show(tab: Tab? = nil) {
        if let tab { select(tab) }
        if !window.isVisible { window.center() }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func select(_ tab: Tab) {
        tabs.selectedTabViewItemIndex = tab.rawValue
        fit(tab)
    }

    /// The window as drawn (title bar + toolbar + content) at the screen's backing scale, for
    /// --selftest-settings and the control FIFO.
    func snapshot() -> NSBitmapImageRep? { SettingsWindowController.snapshot(window) }

    static func snapshot(_ window: NSWindow) -> NSBitmapImageRep? {
        guard let frameView = window.contentView?.superview else { return nil }
        frameView.layoutSubtreeIfNeeded()
        let scale = window.backingScaleFactor
        let size = frameView.bounds.size
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale),
                                         pixelsHigh: Int(size.height * scale), bitsPerSample: 8, samplesPerPixel: 4,
                                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = size
        frameView.cacheDisplay(in: frameView.bounds, to: rep)
        return rep
    }
}

final class SettingsTabController: NSTabViewController {
    var didSelect: ((SettingsWindowController.Tab) -> Void)?

    override func tabView(_ tabView: NSTabView, didSelect item: NSTabViewItem?) {
        super.tabView(tabView, didSelect: item)
        if let item, let tab = SettingsWindowController.Tab(rawValue: tabView.indexOfTabViewItem(item)) { didSelect?(tab) }
    }
}
