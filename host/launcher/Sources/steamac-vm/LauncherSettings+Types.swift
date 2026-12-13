import Foundation

/// 顶层契约类型见 `LaunchTypes.swift`：设置模型只保留这里的别名，UI 与调用方沿用旧名。
extension LauncherSettings {
    typealias Key = SettingsKey
    typealias DPISource = DPIMode
    typealias PadType = PadKind
    typealias SteamClient = SteamClientKind
    typealias VulkanDriver = VulkanBackend
    typealias Wmtr = WmtrConfig
    typealias SizePreset = WindowSizePreset

    static let sizePresets = WindowSizePreset.all
    static let fitPreset = WindowSizePreset.fit, customPreset = WindowSizePreset.custom

    enum Latency: String, CaseIterable, Identifiable {
        case low, normal, safe
        var id: String { rawValue }
        /// Host playback buffer for krun_snd_set_buffer_ms.
        var bufferMs: UInt32 {
            switch self {
            case .low: return 10
            case .normal: return 20
            case .safe: return 60
            }
        }
    }

    /// What closing the VM window does (Settings > General).
    enum CloseAction: String, CaseIterable, Identifiable {
        /// Shut SteamOS down (guest power key).
        case shutDown = "shutdown"
        /// Suspend the VM in memory (SuspendController); the app keeps running.
        case suspend
        var id: String { rawValue }
    }

    struct Game: Identifiable, Equatable {
        let appid: Int
        var name: String?
        /// nil = follows the global auto-capture setting.
        var autoCapture: Bool?
        var id: Int { appid }
    }

var snapshot: SettingsSnapshot {
    SettingsSnapshot(
        cpus: cpus,
        memMiB: memMiB,
        sshEnabled: sshEnabled,
        sshPort: sshPort,
        network: network,
        lanRemotePlay: lanRemotePlay,
        followMacTime: followMacTime,
        steamClient: steamClient,
        vulkanDriver: vulkanDriver,
        wmtr: wmtr,
        wmtrLibrary: wmtrLibrary,
        soundEnabled: soundEnabled,
        sharedFolder: sharedFolder,
        sharedMount: sharedMount,
        sharedLibrary: sharedLibrary,
        refreshRate: refreshRate,
        windowSizePreset: windowSizePreset,
        windowWidth: windowWidth,
        windowHeight: windowHeight,
        retinaResolution: retinaResolution,
        dpiSource: dpiSource,
        fixedDPI: fixedDPI,
        fixedWidthMM: fixedWidthMM,
        fixedHeightMM: fixedHeightMM,
        perfStats: perfStats,
        openFullscreen: openFullscreen,
        diskImage: diskImage
    )
}
}
