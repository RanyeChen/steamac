import AppKit
import Combine
import CoreAudio
import GameController
import SwiftUI
// MARK: - General

struct GeneralTab: View {
    @EnvironmentObject var settings: LauncherSettings
    @EnvironmentObject var context: SettingsContext

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $settings.showOverlay) {
                    Label2(title: "Show boot and shutdown overlay",
                           detail: String(localized: "Full-window FX progress while SteamOS starts, restarts and shuts down. Off, or after a click: a small progress pill."), now: true)
                }
                Toggle(isOn: $settings.showStallIndicator) {
                    Label2(title: "Show indicator when the GPU goes idle",
                           detail: String(localized: "\"Still working\" card over the picture after 2 s without GPU work from SteamOS (loading, shader compiles)."),
                           now: true)
                }
                Toggle(isOn: $settings.openFullscreen) {
                    Label2(title: "Open in full screen", now: false, key: .openFullscreen)
                }
            }
            Section {
                Picker(selection: $settings.closeAction) {
                    Text("Shut down SteamOS").tag(LauncherSettings.CloseAction.shutDown)
                    Text("Suspend (keep running in the background)").tag(LauncherSettings.CloseAction.suspend)
                } label: {
                    Label2(title: "When closing the window",
                           detail: String(localized: "Suspend freezes SteamOS and the running game at once and keeps them in memory; click the Dock icon or Resume in the menu bar to continue where you left off. Suspended state is kept while FX Steam Launcher is running: quitting the app or restarting the Mac shuts SteamOS down."),
                           now: true)
                }
            }
            Section {
                Toggle(isOn: $settings.followMacTime) {
                    Label2(title: "Use the Mac's time zone and clock format",
                           detail: String(localized: "SteamOS gets the Mac's time zone and 12/24-hour format at every start, until you change each in SteamOS or Steam."),
                           now: false, key: .followMacTime)
                }
                Toggle(isOn: $settings.followMacKeyboard) {
                    Label2(title: "Use the Mac's keyboard layouts in Desktop Mode",
                           detail: String(localized: "Desktop Mode follows the Mac's keyboard layouts (Fn/Globe, Control-Space) until you change the layouts in SteamOS. The first sync replaces existing layouts; later user edits win."),
                           now: true, key: .followMacKeyboard)
                }
            }
            Section {
                Toggle(isOn: $settings.shareClipboard) {
                    Label2(title: "Share clipboard with SteamOS",
                           detail: String(localized: "Text and images copied on the Mac can be pasted in SteamOS (Ctrl+V) and the other way round; up to 1 MB of text and 16 MB images. Desktop Mode included."),
                           now: true)
                }
                Toggle(isOn: $settings.shareConcealedClipboard) {
                    Label2(title: "Include concealed (password manager) items",
                           detail: String(localized: "Passwords that apps like 1Password, Bitwarden or KeePassXC mark as concealed or transient stay on the Mac unless this is on."),
                           now: true)
                }
                .disabled(!settings.shareClipboard)
            }
            Section {
                Toggle(isOn: $settings.muteInBackground) {
                    Label2(title: "Mute sound", detail: String(localized: "Short fade; the volume comes back when you switch back."), now: true)
                }
                Toggle(isOn: $settings.pauseInBackground) {
                    Label2(title: "Pause the game",
                           detail: String(localized: "Freezes the focused game (Steam, downloads and updates keep running). Online games may disconnect while paused."),
                           now: true)
                }
            } header: {
                Text("When FX Steam Launcher is in the background")
            }
            Section {
                CrashReportsToggle(settings: settings, showsApplies: true)
                Toggle(isOn: $settings.checkForUpdates) {
                    Label2(title: "Check for updates at startup",
                           detail: (UpdateChecker.shared.inAppFeedHost.map {
                                       String(localized: "Asks \($0) for the newest version, at most every 6 hours; only the app version is sent. Updates download and install in the app.")
                                   } ?? String(localized: "Asks GitHub (api.github.com) for the newest release, at most every 6 hours; only the app version is sent."))
                               + " " + (CrashReporting.buildKind == .development
                                   ? String(localized: "This development build never checks at startup; FX Steam Launcher > Check for Updates… does.")
                                   : String(localized: "FX Steam Launcher > Check for Updates… checks at any time.")),
                           now: true)
                }
                Toggle(isOn: $settings.perfStats) {
                    Label2(title: "Log frame-pacing statistics",
                           detail: String(localized: "Every 5 s: guest flush and on-screen frame intervals, latency, dropped frames."),
                           now: true, key: .perfStats)
                }
            } footer: {
                if AppBundle.resources != nil {
                    Text("Log: \((AppBundle.logPath as NSString).abbreviatingWithTildeInPath)")
                        .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
            Section {
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Report a Problem")
                        Text("Describe what went wrong and send it with the logs you choose to the developers (works with crash reports off, too).")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    Button("Report a Problem…") { context.reportProblem?() }
                        .disabled(context.reportProblem == nil)
                }
            }
        }
    }
}

// MARK: - Display

struct DisplayTab: View {
    @EnvironmentObject var settings: LauncherSettings
    static let refreshRates = [30, 48, 50, 60, 72, 75, 90, 100, 120, 144]
    /// Largest window that fits the screen the VM window opens on (when the tab appears).
    @State private var fit = LauncherSettings.fitToScreenSize()

    /// Choosing a preset writes its W/H; "Fit to screen" writes the current fit (re-evaluated at
    /// each start); "Custom…" keeps W/H and shows the fields.
    private var preset: Binding<String> {
        Binding(get: { settings.windowSizePreset }, set: { id in
            if id == LauncherSettings.fitPreset {
                (settings.windowWidth, settings.windowHeight) = fit
            } else if let p = LauncherSettings.sizePresets.first(where: { $0.id == id }) {
                (settings.windowWidth, settings.windowHeight) = (p.width, p.height)
            }
            settings.windowSizePreset = id
        })
    }

    /// Pixel sizes are interpolated as text: an Int would be grouped like a quantity ("1 920").
    private func presetTitle(_ p: LauncherSettings.SizePreset) -> String {
        p.width > fit.0 || p.height > fit.1
            ? String(localized: "\(String(p.width)) × \(String(p.height)) (\(p.label)) — larger than this screen")
            : String(localized: "\(String(p.width)) × \(String(p.height)) (\(p.label))")
    }

    var body: some View {
        Form {
            Section {
                Picker(selection: $settings.dpiSource) {
                    Text("Auto (from the screen)").tag(LauncherSettings.DPISource.auto)
                    Text("Fixed DPI").tag(LauncherSettings.DPISource.dpi)
                    Text("Fixed size (mm)").tag(LauncherSettings.DPISource.mm)
                } label: {
                    Label2(title: "Physical size source",
                           detail: String(localized: "Sets the guest's UI scale. Auto = the window's real size on this Mac's screen."),
                           now: false, key: .dpiSource)
                }
                if settings.dpiSource == .dpi {
                    Stepper(value: intBinding($settings.fixedDPI, 50...600), in: 50...600, step: 5) {
                        Text("DPI: \(settings.fixedDPI)")
                    }
                }
                if settings.dpiSource == .mm {
                    HStack {
                        Text("Size at the default window size")
                        Spacer()
                        TextField("W", value: intBinding($settings.fixedWidthMM, 10...5000), format: .number.grouping(.never))
                            .frame(width: 60).multilineTextAlignment(.trailing)
                        Text(verbatim: "×")
                        TextField("H", value: intBinding($settings.fixedHeightMM, 10...5000), format: .number.grouping(.never))
                            .frame(width: 60).multilineTextAlignment(.trailing)
                        Text("mm")
                    }
                }
                Picker(selection: $settings.refreshRate) {
                    ForEach(DisplayTab.refreshRates, id: \.self) { Text("\($0) Hz").tag($0) }
                    if !DisplayTab.refreshRates.contains(settings.refreshRate) {
                        Text("\(settings.refreshRate) Hz").tag(settings.refreshRate)
                    }
                } label: {
                    Label2(title: "Refresh rate", now: false, key: .refreshRate)
                }
            }
            Section {
                Toggle(isOn: $settings.followWindowSize) {
                    Label2(title: "Guest display follows the window size",
                           detail: String(localized: "Off: the guest keeps its resolution and the picture is scaled to the window."),
                           now: true)
                }
                Picker(selection: preset) {
                    ForEach(LauncherSettings.sizePresets) { Text(verbatim: presetTitle($0)).tag($0.id) }
                    Divider()
                    Text("Fit to screen (\(String(fit.0)) × \(String(fit.1)))").tag(LauncherSettings.fitPreset)
                    Text("Custom…").tag(LauncherSettings.customPreset)
                } label: {
                    Label2(title: "Default window size",
                           detail: String(localized: "Guest pixels = window points (twice per side with Retina resolution); at least 800 × 500."),
                           now: false, key: .windowSizePreset)
                }
                if settings.windowSizePreset == LauncherSettings.customPreset {
                    HStack {
                        Text("Custom size")
                        Spacer()
                        TextField("W", value: intBinding($settings.windowWidth, 800...8192), format: .number.grouping(.never))
                            .frame(width: 64).multilineTextAlignment(.trailing)
                        Text(verbatim: "×")
                        TextField("H", value: intBinding($settings.windowHeight, 500...8192), format: .number.grouping(.never))
                            .frame(width: 64).multilineTextAlignment(.trailing)
                        Text("pt")
                    }
                }
                Toggle(isOn: $settings.retinaResolution) {
                    Label2(title: "Retina resolution",
                           detail: settings.retinaResolution
                               ? String(localized: "The guest gets the screen's full pixel density (2 × 2 pixels per point on Retina screens), with the UI scaled to the same size: sharp text, but games draw 4× the pixels. Recommended instead: leave this off and turn on MetalFX super resolution, which upscales the guest 2× to the Retina screen at a fraction of the cost.")
                               : String(localized: "Off: one guest pixel per point, scaled up to Retina screens (MetalFX super resolution can sharpen it). On: the guest renders at the screen's full pixel density."),
                           now: false, key: .retinaResolution)
                }
            }
            Section {
                Toggle(isOn: Binding(get: { settings.metalHUD }, set: { on in
                    guard !on || MetalHUD.confirmEnable(current: settings.metalHUD, nextDriver: settings.vulkanDriver) else { return }
                    settings.metalHUD = on
                })) {
                    Label2(title: "Metal Performance HUD",
                           detail: String(localized: "Apple's frame-rate overlay in the top-right corner of the window: FPS, frame interval, GPU time, memory (Ctrl+Cmd+P, View menu).")
                               + " " + MetalHUD.restartNote
                               + (MetalHUD.driver == .kosmickrisp || settings.vulkanDriver == .kosmickrisp ? " " + MetalHUD.kosmicKrispNote : ""),
                           now: false, key: .metalHUD)
                }
                Toggle(isOn: $settings.superResolution) {
                    Label2(title: "MetalFX super resolution",
                           detail: !Renderer.superResolutionSupported ? String(localized: "Not supported on this Mac's GPU.")
                               : String(localized: "Apple's MetalFX upscaler sharpens the guest picture when the window has more pixels than the guest (2× on Retina screens, scaled or fullscreen windows) instead of plain scaling.")
                                   + (settings.retinaResolution ? " " + String(localized: "Little to upscale while Retina resolution is on.") : ""),
                           now: true)
                }
                .disabled(!Renderer.superResolutionSupported && !settings.superResolution)
            }
        }
    }
}

// MARK: - Mouse

struct MouseTab: View {
    @EnvironmentObject var settings: LauncherSettings

    private func choice(_ g: LauncherSettings.Game) -> Binding<Int> {
        Binding(get: { g.autoCapture.map { $0 ? 1 : 2 } ?? 0 },
                set: { settings.setAutoCapture($0 == 0 ? nil : $0 == 1, for: g.appid) })
    }

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $settings.autoCaptureGames) {
                    Label2(title: "Capture the mouse in games",
                           detail: String(localized: "While a game has focus, a click captures the pointer (relative motion for mouse-look)."),
                           now: true, key: .autoCaptureGames)
                }
                LabeledContent("Release the mouse") { Text("Ctrl+Option  (Ctrl+Cmd+G toggles)").foregroundStyle(.secondary) }
                LabeledContent("Steam UI and desktop") {
                    Text("pointer follows the Mac cursor 1:1 (fixed)").foregroundStyle(.secondary)
                }
            }
            Section {
                if settings.games.isEmpty {
                    Text("Games appear here after you play them in SteamOS.")
                        .foregroundStyle(.secondary)
                }
                ForEach(settings.games) { g in
                    HStack {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(verbatim: g.name ?? String(localized: "Unknown game"))
                            Text("App ID \(String(g.appid))").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Picker("", selection: choice(g)) {
                            Text(verbatim: settings.globalAutoCapture ? String(localized: "Default (Auto)") : String(localized: "Default (Off)")).tag(0)
                            Text("Auto").tag(1)
                            Text("Off").tag(2)
                        }
                        .labelsHidden()
                        .fixedSize()
                        Button {
                            settings.removeGame(g.appid)
                        } label: {
                            Image(systemName: "minus.circle.fill").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .help("Forget this game")
                    }
                }
            } header: {
                HStack {
                    Text("Per game")
                    Spacer()
                    Applies(now: true)
                }
            }
        }
    }
}
