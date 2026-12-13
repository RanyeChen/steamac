import Foundation

extension LauncherSettings {
    /// Preference keys. `nextStart` keys are read once per boot (see Options.applySettings).
    enum Key: String, CaseIterable {
        // General
        case showOverlay, showStallIndicator, showShaderCompiles, openFullscreen, perfStats, sendCrashReports, muteInBackground, pauseInBackground,
             closeAction, checkForUpdates, followMacTime, followMacKeyboard, shareClipboard, shareConcealedClipboard, shareGameStats
        // Display
        case dpiSource, fixedDPI, fixedWidthMM, fixedHeightMM, refreshRate, followWindowSize, windowWidth, windowHeight,
             windowSizePreset, retinaResolution, metalHUD, superResolution
        // Mouse
        case autoCaptureGames, gameNames
        // Controller
        case virtualPad, padType, dualSensePassthrough, controllerID, additionalPads, swapABXY, stickDeadzone
        // Sound
        case soundEnabled, soundOutputUID, soundVolume, soundMute, soundLatency
        // Streaming
        case streamingHost
        // Advanced
        case cpus, memMiB, sshEnabled, sshPort, network, lanRemotePlay, diskImage, sharedFolder, sharedMount, sharedLibrary,
             steamosBranch, steamClient, vulkanDriver, wmtr, wmtrLibrary
        // Shaders
        case shaderCacheGiB, asyncShaderCompile, shaderCompilesBackground

        var nextStart: Bool {
            switch self {
            case .openFullscreen, .dpiSource, .fixedDPI, .fixedWidthMM, .fixedHeightMM, .refreshRate,
                 .windowWidth, .windowHeight, .windowSizePreset, .retinaResolution, .metalHUD, .soundEnabled, .cpus, .memMiB, .sshEnabled,
                 .sshPort, .network, .lanRemotePlay,
                 .diskImage, .sharedFolder, .sharedMount, .sharedLibrary, .steamClient, .followMacTime, .vulkanDriver, .wmtr, .wmtrLibrary,
                 .asyncShaderCompile:
                return true
            default:
                return false
            }
        }
    }

    enum DPISource: String, CaseIterable, Identifiable {
        case auto, dpi, mm
        var id: String { rawValue }
    }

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

    /// Which gamepad SteamOS sees (GuestPad; the guest's pad is created over fx.pad and can
    /// change while the VM runs; Settings > Controller).
    enum PadType: String, CaseIterable, Identifiable {
        /// The same kind as the controller that drives it: DualSense, DualShock 4, else Xbox 360.
        case auto
        case xbox360
        case dualSense = "dualsense"
        case dualShock4 = "dualshock4"
        /// A Steam Controller connected to the Mac goes to SteamOS as itself (HIDPassthrough);
        /// any other controller drives an Xbox 360 controller.
        case steamController = "steamcontroller"
        var id: String { rawValue }
    }

    /// Steam client SteamOS starts (kernel cmdline `steamac.steam_client=`, read by the layer's
    /// /usr/lib/steamac/steam-client on every Steam start).
    enum SteamClient: String, CaseIterable, Identifiable {
        /// Public ARM64 Steam Deck client (branch steamdeck_stable). Default.
        case deck
        /// Steam Deck client beta (branch steamdeck_publicbeta).
        case deckbeta
        /// Valve's Steam Frame client beta with -deckard -vrgamepadui (stock); the Steam Deck
        /// client is used for sign-in until an account is remembered (sign-in mode).
        case frame
        var id: String { rawValue }

        var title: String {
            switch self {
            case .frame: return String(localized: "Steam Frame client")
            case .deck: return String(localized: "Steam Deck client")
            case .deckbeta: return String(localized: "Steam Deck client (beta)")
            }
        }

        var detail: String {
            switch self {
            case .frame:
                // swiftlint:disable:next line_length
                return String(localized: "Valve's ARM64 client for Steam Frame (a beta for a headset not yet released). Until an account is signed in with Remember me, the Steam Deck client shows the sign-in QR code.")
            case .deck:
                return String(localized: "The public ARM64 Steam Deck client (steamdeck_stable). Standard sign-in with an on-screen QR code.")
            case .deckbeta:
                return String(localized: "The Steam Deck client beta (steamdeck_publicbeta). Standard sign-in with an on-screen QR code.")
            }
        }

        /// Switching re-downloads the client (about 1 GB) on the next start.
        static let switchNote = String(localized: "Switching downloads the other client (about 1 GB) when Steam starts.")
    }

    /// Host Vulkan driver behind Venus: virglrenderer, in the VM process, opens its dylib
    /// (VKR_VULKAN_DRIVER, set by VM.start).
    enum VulkanDriver: String, CaseIterable, Identifiable {
        /// MoltenVK with steamac's patches (host/moltenvk): every supported Mac; the default without KosmicKrisp.
        case moltenvk
        /// KosmicKrisp, Mesa's driver on Metal 4 (host/kosmickrisp): macOS 26 or newer, the default there.
        case kosmickrisp
        var id: String { rawValue }

        /// Short name (boot overlay, logs, reports).
        var name: String {
            switch self {
            case .moltenvk: return "MoltenVK"
            case .kosmickrisp: return "KosmicKrisp"
            }
        }

        /// Main features and the oldest macOS it runs on (picker items).
        var summary: String {
            switch self {
            case .moltenvk: return String(localized: "Metal 3 · macOS 15+")
            case .kosmickrisp: return String(localized: "Metal 4 · macOS 26+")
            }
        }

        var title: String { String(localized: "\(name) · \(summary)") }

        var detail: String {
            let text: String
            switch self {
            case .moltenvk:
                text = String(localized: "Vulkan on Metal 3 through MoltenVK with steamac's patches (macOS 15 or newer).")
            case .kosmickrisp:
                // swiftlint:disable:next line_length
                text = String(localized: "Mesa's Vulkan driver on Metal 4 (macOS 26 or newer). Faster than MoltenVK: Stellar Blade Demo runs at ~29 FPS instead of ~18 on an M1 Max.")
            }
            return self == Self.preferred ? text + " " + String(localized: "Default on this Mac.") : text
        }

        /// The default: KosmicKrisp where this Mac and build have it, else MoltenVK (fixed for the process).
        static let preferred: VulkanDriver = kosmickrisp.unavailableReason == nil ? .kosmickrisp : .moltenvk

        /// Switching changes the Venus driver identity: Steam and games rebuild their shader caches.
        static let switchNote = String(localized: "Switching makes Steam and games rebuild their shader caches.")

        /// The dylib virglrenderer opens through @rpath (the app's Frameworks, work/out/host/lib).
        var library: String {
            switch self {
            case .moltenvk: return "libMoltenVK.dylib"
            case .kosmickrisp: return "libvulkan_kosmickrisp.dylib"
            }
        }

        private enum Unavailability {
            case oldOS, missingLibrary
        }

        private var unavailability: Unavailability? {
            guard self == .kosmickrisp else { return nil }
            let tahoe = OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0)
            guard ProcessInfo.processInfo.isOperatingSystemAtLeast(tahoe) else { return .oldOS }
            guard let handle = dlopen("@rpath/" + library, RTLD_LAZY | RTLD_LOCAL) else { return .missingLibrary }
            dlclose(handle)
            return nil
        }

        /// English diagnostic for logs and command-line errors.
        var unavailableReason: String? {
            switch unavailability {
            case .oldOS: return "needs macOS 26 or newer (Metal 4)"
            case .missingLibrary: return "not included in this build (\(library))"
            case nil: return nil
            }
        }

        var localizedUnavailableReason: String? {
            switch unavailability {
            case .oldOS: return String(localized: "needs macOS 26 or newer (Metal 4)")
            case .missingLibrary: return String(localized: "not included in this build (\(library))")
            case nil: return nil
            }
        }
    }

    /// Experimental: the wmtr virtio-gpu context type (libkrun patch 0013, capset 30), which runs
    /// DXMT's winemetal calls on the Mac's Metal through a host executor library. libkrun offers it
    /// only with STEAMAC_WMTR=1 and a loadable STEAMAC_WMTR_LIB (set by VM.start); the library
    /// checks its own ABI version against libkrun's.
    enum Wmtr {
        /// Library name in the app's Frameworks (work/out/host/lib for the dev launcher).
        static let bundledLibrary = "libwmtr_host.dylib"

        /// STEAMAC_WMTR_LIB for a `wmtrLibrary` setting ("" = the bundled library).
        static func path(for setting: String) -> String {
            setting.isEmpty ? "@rpath/" + bundledLibrary : setting
        }

        private enum Problem {
            case missing, notExecutor
        }

        private static func problem(_ path: String) -> Problem? {
            guard let handle = dlopen(path, RTLD_LAZY | RTLD_LOCAL) else { return .missing }
            defer { dlclose(handle) }
            return dlsym(handle, "wmtr_host_abi_version") == nil ? .notExecutor : nil
        }

        /// English diagnostic for logs and command-line errors (nil = the library loads).
        static func unavailableReason(_ path: String) -> String? {
            switch problem(path) {
            case .missing: return "cannot load \(path)"
            case .notExecutor: return "\(path) is not a wmtr executor (no wmtr_host_abi_version)"
            case nil: return nil
            }
        }

        /// Settings > Advanced, shown after the library path.
        static func localizedUnavailableReason(_ path: String) -> String? {
            switch problem(path) {
            case .missing: return String(localized: "cannot be loaded")
            case .notExecutor: return String(localized: "not a wmtr executor library")
            case nil: return nil
            }
        }
    }

    /// Default window size choices (window points = guest pixels).
    struct SizePreset: Identifiable {
        let width: Int, height: Int, label: String
        var id: String { "\(width)x\(height)" }
    }

    static let sizePresets: [SizePreset] = [
        .init(width: 1280, height: 800, label: String(localized: "Steam Deck, 16:10")), .init(width: 1280, height: 720, label: "16:9"),
        .init(width: 1440, height: 900, label: "16:10"), .init(width: 1600, height: 900, label: "16:9"),
        .init(width: 1680, height: 1050, label: "16:10"), .init(width: 1920, height: 1080, label: String(localized: "Full HD, 16:9")),
        .init(width: 1920, height: 1200, label: "16:10"), .init(width: 2560, height: 1440, label: "QHD, 16:9"),
        .init(width: 2560, height: 1600, label: "16:10"), .init(width: 3440, height: 1440, label: "21:9"),
        .init(width: 3840, height: 2160, label: "4K, 16:9"),
        .init(width: 1440, height: 960, label: "3:2"), .init(width: 1920, height: 1280, label: "3:2"),
        .init(width: 2160, height: 1440, label: "3:2"), .init(width: 2400, height: 1600, label: "3:2"),
        .init(width: 2880, height: 1920, label: "3:2"), .init(width: 3240, height: 2160, label: "3:2"),
        .init(width: 3840, height: 2560, label: "3:2"),
    ]
    /// `windowSizePreset` values besides "<W>x<H>": the largest size that fits the screen
    /// (re-evaluated at every start) and free W/H.
    static let fitPreset = "fit", customPreset = "custom"

    struct Game: Identifiable, Equatable {
        let appid: Int
        var name: String?
        /// nil = follows the global auto-capture setting.
        var autoCapture: Bool?
        var id: Int { appid }
    }
}
