import AppKit
import Combine
import CoreAudio
import GameController
import SwiftUI
// MARK: - Sound

/// CoreAudio output devices, refreshed when devices or the default output change.
final class AudioDeviceMonitor: ObservableObject {
    @Published private(set) var devices: [AudioDevices.Device] = []
    @Published private(set) var defaultName: String?
    private var listener: AudioObjectPropertyListenerBlock?

    init() {
        reload()
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.reload() }
        listener = block
        for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice] {
            var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                  mElement: kAudioObjectPropertyElementMain)
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, .main, block)
        }
    }

    deinit {
        guard let listener else { return }
        for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice] {
            var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                  mElement: kAudioObjectPropertyElementMain)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, .main, listener)
        }
    }

    private func reload() {
        devices = AudioDevices.outputs()
        defaultName = AudioDevices.defaultOutputName()
    }
}

struct SoundTab: View {
    @EnvironmentObject var settings: LauncherSettings
    @EnvironmentObject var context: SettingsContext
    @StateObject private var monitor = AudioDeviceMonitor()

    private var probe: SoundControl { context.sound ?? SoundControl() }

    /// Why the live controls cannot act on this VM (nil = they do).
    private var liveProblem: String? {
        if let r = probe.missingAPIReason { return r }
        if context.sound == nil { return String(localized: "No VM is running in this window.") }
        if !context.vmHasSound { return context.sound?.noDeviceReason ?? String(localized: "This boot has no sound device.") }
        return nil
    }

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $settings.soundEnabled) {
                    Label2(title: "Sound", detail: String(localized: "Guest audio device (virtio-snd → CoreAudio)."),
                           now: false, key: .soundEnabled)
                }
            }
            Section {
                Picker(selection: $settings.soundOutputUID) {
                    if let name = monitor.defaultName {
                        Text("System default (\(name))").tag("")
                    } else {
                        Text("System default").tag("")
                    }
                    ForEach(monitor.devices) { Text(verbatim: $0.name).tag($0.uid) }
                    if !settings.soundOutputUID.isEmpty, !monitor.devices.contains(where: { $0.uid == settings.soundOutputUID }) {
                        Text("\(settings.soundOutputUID) (not connected)").tag(settings.soundOutputUID)
                    }
                } label: {
                    Label2(title: "Output device", detail: String(localized: "System default follows changes in macOS."), now: true)
                }
                .disabled(!probe.canSelectDevice)
                VStack(alignment: .leading) {
                    HStack {
                        Label2(title: "Volume", detail: String(localized: "On top of the guest's own volume."), now: true)
                        Spacer()
                        Text(verbatim: settings.soundMute ? String(localized: "muted") : "\(Int((settings.soundVolume * 100).rounded())) %")
                            .monospacedDigit().foregroundStyle(.secondary)
                    }
                    HStack {
                        Image(systemName: "speaker.fill").foregroundStyle(.secondary)
                        Slider(value: $settings.soundVolume, in: 0...1)
                        Image(systemName: "speaker.wave.3.fill").foregroundStyle(.secondary)
                    }
                }
                .disabled(!probe.canSetVolume)
                Toggle(isOn: $settings.soundMute) { Label2(title: "Mute", now: true) }
                    .disabled(!probe.canSetVolume)
                Picker(selection: $settings.soundLatency) {
                    Text("Low (10 ms)").tag(LauncherSettings.Latency.low)
                    Text("Normal (20 ms)").tag(LauncherSettings.Latency.normal)
                    Text("Safe (60 ms)").tag(LauncherSettings.Latency.safe)
                } label: {
                    Label2(title: "Buffer", detail: String(localized: "Lower = less latency; Safe avoids crackling under load."), now: true)
                }
                .disabled(!probe.canSetBuffer)
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    if let p = liveProblem {
                        Label { Text(verbatim: p) } icon: { Image(systemName: "exclamationmark.triangle") }
                            .font(.caption).foregroundStyle(.orange)
                    }
                    Text("Microphone: the guest records from the macOS default input; macOS asks for permission the first time.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}

// MARK: - Shaders

/// Shader compilation (the card, asynchronous compiles) and the shader store: its size, what it
/// holds by game and by graphics path, clearing all of it or one game's share.
struct ShadersTab: View {
    @EnvironmentObject var settings: LauncherSettings
    @State private var stats = ShaderStore.Stats()
    @State private var apps: [(app: Int, usage: ShaderStore.Usage)] = []
    @State private var paths: [(namespace: String, usage: ShaderStore.Usage)] = []
    @State private var confirmClear = false
    @State private var clearApp: Int?

    private func refresh() {
        let (s, a, p) = (ShaderStore.stats(), ShaderStore.usageByApp(), ShaderStore.usageByNamespace())
        stats = s; apps = a; paths = p
    }

    private func gameTitle(_ app: Int) -> String {
        app == 0 ? String(localized: "Steam and SteamOS")
            : settings.gameName(app) ?? String(localized: "App \(app)")
    }

    private func pathTitle(_ namespace: String) -> String {
        switch namespace {
        case "kk-msl": return String(localized: "KosmicKrisp: translated shaders (MSL)")
        case "kk-mtl4": return String(localized: "KosmicKrisp: compiled Metal pipelines")
        case "dxmt": return "DXMT"
        case "mvk-msl": return "MoltenVK"
        default: return namespace
        }
    }

    private func share(_ usage: ShaderStore.Usage) -> some View {
        HStack(spacing: 8) {
            ProgressView(value: Double(usage.bytes), total: Double(max(stats.bytes, 1)))
                .frame(width: 90)
            Text(verbatim: ShaderStore.displaySize(usage.bytes))
                .monospacedDigit().foregroundStyle(.secondary).frame(minWidth: 64, alignment: .trailing)
        }
    }

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $settings.showShaderCompiles) {
                    Label2(title: "Show indicator while shaders compile",
                           detail: String(localized: "\"Compiling shaders…\" card in the upper left with its progress (compiled/total, %), while the KosmicKrisp driver compiles new shaders (first runs, new areas)."),
                           now: true)
                }
                Toggle(isOn: $settings.shaderCompilesBackground) {
                    Label2(title: "Include background pre-compilation",
                           detail: String(localized: "The card also counts shaders compiled ahead of time: Steam's shader pre-caching for installed games, and windows not on screen. Off: only shaders the screen is waiting for."),
                           now: true)
                }
                .disabled(!settings.showShaderCompiles)
                Toggle(isOn: $settings.asyncShaderCompile) {
                    Label2(title: "Compile shaders without stopping the game",
                           detail: String(localized: "With KosmicKrisp, a draw whose shader is still compiling is left out of that frame instead of SteamOS waiting for it: no freezes, but an object or effect can be missing for a moment. Off: every draw waits, and a game's first run freezes while it compiles."),
                           now: false, key: .asyncShaderCompile)
                }
            }
            Section {
                Picker(selection: $settings.shaderCacheGiB) {
                    ForEach(ShaderStore.budgetChoices, id: \.self) { gb in Text("\(gb) GB").tag(gb) }
                } label: {
                    Label2(title: "Shader cache size",
                           detail: String(localized: "Shaders every game and graphics path compiled, kept between starts so a game does not compile them again. When it is full, the ones used least recently go first."),
                           now: true, key: .shaderCacheGiB)
                }
                if ShaderStore.isOpen {
                    VStack(alignment: .leading, spacing: 4) {
                        ProgressView(value: Double(min(stats.bytes, stats.budget)), total: Double(max(stats.budget, 1)))
                        Text(verbatim: String(localized: "\(ShaderStore.displaySize(stats.bytes)) of \(ShaderStore.displaySize(stats.budget)) used by \(stats.entries) shaders"))
                            .font(.callout).foregroundStyle(.secondary)
                        Text(verbatim: String(localized: "This session: \(stats.hits) found in the cache, \(stats.misses) not, \(stats.evicted) removed to make room"))
                            .font(.callout).foregroundStyle(.secondary)
                    }
                } else {
                    Text("The shader cache opens with SteamOS.").font(.callout).foregroundStyle(.secondary)
                }
            } header: {
                Text("Cache")
            }
            if !apps.isEmpty {
                Section {
                    ForEach(apps, id: \.app) { row in
                        HStack {
                            Text(verbatim: gameTitle(row.app)).lineLimit(1).truncationMode(.tail)
                            Spacer()
                            share(row.usage)
                            Button("Clear") { clearApp = row.app }
                        }
                    }
                } header: {
                    Text("By game")
                } footer: {
                    Text("A shader belongs to the game that used it last.").font(.footnote).foregroundStyle(.secondary)
                }
            }
            if !paths.isEmpty {
                Section {
                    ForEach(paths, id: \.namespace) { row in
                        HStack {
                            Text(verbatim: pathTitle(row.namespace))
                            Spacer()
                            share(row.usage)
                        }
                    }
                } header: {
                    Text("By graphics path")
                }
            }
            Section {
                HStack {
                    Spacer()
                    Button("Clear Shader Cache…", role: .destructive) { confirmClear = true }
                        .disabled(!ShaderStore.isOpen || stats.entries == 0)
                }
            }
        }
        .task {
            // While the tab is open: a game compiling and the store evicting change it
            while !Task.isCancelled {
                refresh()
                try? await Task.sleep(for: .seconds(3))
            }
        }
        .onChange(of: settings.shaderCacheGiB) {
            ShaderStore.setBudget(gib: settings.shaderCacheGiB)
            refresh()
        }
        .confirmationDialog("Clear the shader cache?", isPresented: $confirmClear) {
            Button("Clear", role: .destructive) { ShaderStore.clear(); refresh() }
        } message: {
            Text("Games compile their shaders again when they need them.")
        }
        .confirmationDialog(Text(verbatim: String(localized: "Clear the shaders of \(clearApp.map(gameTitle) ?? "")?")),
                            isPresented: Binding(get: { clearApp != nil }, set: { if !$0 { clearApp = nil } })) {
            Button("Clear", role: .destructive) {
                if let app = clearApp { ShaderStore.clear(app: app) }
                clearApp = nil
                refresh()
            }
        } message: {
            Text("It compiles them again when it needs them.")
        }
    }
}
