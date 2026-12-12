import Foundation

/// Command line parsing for `Options`. It lives beside the struct rather than inside it so
/// `Options.swift` stays the shape of the data it describes, and each argument domain keeps its
/// own switch instead of one 160-line table.
extension Options {
    /// Cursor over `argv` during parsing: a case either consumes only its own flag, or one value
    /// through `value`/`int`. `parse` advances past the flag once the dispatch returns.
    struct ArgScanner {
        let argv: [String]
        var i: Int

        mutating func value(_ name: String) throws -> String {
            i += 1
            guard i < argv.count else { throw OptionError("\(name) needs a value") }
            return argv[i]
        }

        mutating func int(_ name: String) throws -> Int {
            let v = try value(name)
            guard let n = Int(v) else { throw OptionError("\(name): not an integer: \(v)") }
            return n
        }
    }

    static func parse(_ argv: [String]) throws -> Options {
        var o = Options()
        var s = ArgScanner(argv: argv, i: 1)
        while s.i < argv.count {
            let a = argv[s.i]
            if a.hasPrefix("-psn_") { s.i += 1; continue }   // old Finder process serial number
            // Cocoa argument-domain overrides of the UI language (NSUserDefaults reads them itself).
            if a == "-AppleLanguages" || a == "-AppleLocale" { s.i += 2; continue }
            o.explicit.insert(a)
            guard try apply(a, to: &o, s: &s) else { throw OptionError("unknown argument: \(a)") }
            s.i += 1
        }
        if ProcessInfo.processInfo.environment["STEAMAC_PERF_STATS"] == "1" {
            o.perfStats = true
            o.explicit.insert("STEAMAC_PERF_STATS=1")
        }
        if ProcessInfo.processInfo.environment[CrashReporting.disableEnv] == "0" {
            o.noCrashReports = true
            o.explicit.insert("\(CrashReporting.disableEnv)=0")
        }
        return o
    }

    /// One argument, dispatched by domain. Splitting the switch keeps each table the size of one
    /// concern; every group returning false is the only "unknown flag" path.
    static func apply(_ a: String, to o: inout Options, s: inout ArgScanner) throws -> Bool {
        if try applyKernel(a, to: &o, s: &s) { return true }
        if try applySharing(a, to: &o, s: &s) { return true }
        if try applyRuntime(a, to: &o, s: &s) { return true }
        if try applyDisplay(a, to: &o, s: &s) { return true }
        if try applyGPU(a, to: &o, s: &s) { return true }
        if try applyInput(a, to: &o, s: &s) { return true }
        if try applySelfTest(a, to: &o, s: &s) { return true }
        if try applySelfTestFrames(a, to: &o, s: &s) { return true }
        if try applyDiskCreation(a, to: &o, s: &s) { return true }
        return try applyDiagnostics(a, to: &o, s: &s)
    }

    /// Kernel, memory and the shape of the VM.
    static func applyKernel(_ a: String, to o: inout Options, s: inout ArgScanner) throws -> Bool {
        switch a {
        case "--kernel": o.kernel = try s.value(a)
        case "--initrd": o.initrd = try s.value(a)
        case "--cmdline": o.cmdline = try s.value(a)
        case "--disk":
            var p = try s.value(a)
            var ro = false
            if p.hasSuffix(":ro") { ro = true; p.removeLast(3) }
            else if p.hasSuffix(":rw") { p.removeLast(3) }
            o.disks.append(DiskSpec(path: p, readOnly: ro))
        case "--cpus": o.cpus = try s.int(a)
        case "--mem": o.memMiB = try s.int(a)
        case "--shm-mib": o.shmMiB = try s.int(a)
        case "--no-free-page-replace": o.freePageReplace = false
        case "--no-memory-reclaim": o.memoryReclaim = false
        case "--headless": o.headless = true
        case "--log": o.logFile = try s.value(a)
        default: return false
        }
        return true
    }

    /// Host directories the guest can see, and the proxy in front of usernet.
    static func applySharing(_ a: String, to o: inout Options, s: inout ArgScanner) throws -> Bool {
        switch a {
        case "--share": o.share = try s.value(a)
        case "--no-share": o.share = nil
        case "--share-mount": o.shareMount = try s.value(a)
        case "--share-library": o.shareLibrary = true
        case "--no-share-library": o.shareLibrary = false
        case "--gvproxy": o.gvproxyPath = try s.value(a)
        default: return false
        }
        return true
    }

    /// Network switches, audio, SSH and krun's own log level.
    static func applyRuntime(_ a: String, to o: inout Options, s: inout ArgScanner) throws -> Bool {
        switch a {
        case "--no-net": o.network = false
        case "--lan-remote-play": o.lanRemotePlay = true
        case "--no-lan-remote-play": o.lanRemotePlay = false
        case "--no-sound": o.sound = false
        case "--ssh-port": o.sshPort = try s.int(a)
        case "--no-ssh": o.sshPort = 0
        case "--krun-log-level": o.krunLogLevel = UInt32(clamping: try s.int(a))
        default: return false
        }
        return true
    }

    static func applyDisplay(_ a: String, to o: inout Options, s: inout ArgScanner) throws -> Bool {
        switch a {
        case "--display":
            let v = try s.value(a)
            let parts = v.lowercased().split(separator: "x").compactMap { Int($0) }
            guard parts.count == 2, parts[0] > 0, parts[1] > 0 else { throw OptionError("--display: expected WxH, got \(v)") }
            o.displayWidth = parts[0]; o.displayHeight = parts[1]
        case "--refresh": o.refreshRate = try s.int(a)
        case "--dpi":
            let d = try s.int(a)
            guard (50...600).contains(d) else { throw OptionError("--dpi must be 50..600") }
            o.dpi = d
        case "--display-mm":
            let v = try s.value(a)
            let parts = v.lowercased().split(separator: "x").compactMap { Int($0) }
            guard parts.count == 2, (10...5000).contains(parts[0]), (10...5000).contains(parts[1]) else {
                throw OptionError("--display-mm: expected WxH in millimetres, got \(v)")
            }
            o.displayMM = (parts[0], parts[1])
        default: return false
        }
        return true
    }

    /// GPU backend selection and the frame-dump sink.
    static func applyGPU(_ a: String, to o: inout Options, s: inout ArgScanner) throws -> Bool {
        switch a {
        case "--vulkan-driver":
            let v = try s.value(a)
            guard let d = LauncherSettings.VulkanDriver(rawValue: v) else {
                throw OptionError("--vulkan-driver: moltenvk or kosmickrisp")
            }
            o.vulkanDriver = d
        case "--wmtr-lib": o.wmtrLibrary = try s.value(a)
        case "--no-wmtr": o.wmtrLibrary = nil
        case "--gpu-flags":
            let v = try s.value(a)
            let hex = v.hasPrefix("0x") ? String(v.dropFirst(2)) : v
            guard let f = UInt32(hex, radix: 16) else { throw OptionError("--gpu-flags: not hex: \(v)") }
            o.gpuFlags = f
        case "--frame-dump": o.frameDumpPath = try s.value(a)
        default: return false
        }
        return true
    }

    /// Pointer, gamepad, Steam client and perf counters.
    static func applyInput(_ a: String, to o: inout Options, s: inout ArgScanner) throws -> Bool {
        switch a {
        case "--mouse":
            let v = try s.value(a)
            guard let m = MouseMode(rawValue: v) else { throw OptionError("--mouse: auto, tablet or capture") }
            o.mouseMode = m
        case "--control-fifo": o.controlFifo = try s.value(a)
        case "--auto-capture":
            let v = try s.value(a)
            guard v == "on" || v == "off" else { throw OptionError("--auto-capture: on or off") }
            o.autoCapture = v == "on"
        case "--no-gamepad": o.gamepad = false
        case "--pad":
            let v = try s.value(a)
            guard let t = LauncherSettings.PadType(rawValue: v) else {
                throw OptionError("--pad: auto, xbox360, dualsense, dualshock4 or steamcontroller")
            }
            o.padType = t
        case "--steam-client":
            let v = try s.value(a)
            guard let c = LauncherSettings.SteamClient(rawValue: v) else {
                throw OptionError("--steam-client: frame, deck or deckbeta")
            }
            o.steamClient = c
        case "--perf-stats": o.perfStats = true
        default: return false
        }
        return true
    }

    /// The `--selftest-*` switches: each one turns on a scripted run instead of a VM boot.
    static func applySelfTest(_ a: String, to o: inout Options, s: inout ArgScanner) throws -> Bool {
        switch a {
        case "--selftest-display": o.selftestDisplay = true
        case "--selftest-overlay": o.selftestOverlay = true
        case "--selftest-stall": o.selftestStall = true
        case "--selftest-pill": o.selftestPill = true
        case "--selftest-settings": o.selftestSettings = true
        case "--selftest-remote-play": o.selftestRemotePlay = true
        case "--selftest-stream": o.selftestStream = true
        case "--selftest-provision": o.selftestProvision = true
        case "--selftest-metal-cache": o.selftestMetalCache = true
        case "--selftest-pointer": o.selftestPointer = true
        case "--selftest-game-layers": o.selftestGameLayers = true
        case "--selftest-out": o.selftestOut = try s.value(a)
        default: return false
        }
        return true
    }

    /// Overlay preview, the disk fixture and the two timed self tests.
    static func applySelfTestFrames(_ a: String, to o: inout Options, s: inout ArgScanner) throws -> Bool {
        switch a {
        case "--overlay-preview": o.overlayPreview = true
        case "--reference-disk": o.referenceDisk = try s.value(a)
        case "--resize-selftest":
            let v = try s.value(a)
            guard let d = Double(v), d >= 0 else { throw OptionError("--resize-selftest: seconds") }
            o.resizeSelftestDelay = d
        case "--input-selftest":
            let v = try s.value(a)
            guard let d = Double(v), d >= 0 else { throw OptionError("--input-selftest: seconds") }
            o.inputSelftestDelay = d
        default: return false
        }
        return true
    }

    /// Disk creation, growth and shrinkage.
    static func applyDiskCreation(_ a: String, to o: inout Options, s: inout ArgScanner) throws -> Bool {
        switch a {
        case "--create-disk": o.createDisk = try s.value(a)
        case "--grow-disk": o.growDisk = try s.value(a)
        case "--shrink-disk": o.shrinkDisk = try s.value(a)
        case "--branch":
            let v = try s.value(a)
            guard DiskCreator.branches.contains(v) else { throw OptionError("--branch: stable or rc") }
            o.createBranch = v
        case "--home-gib": o.createHomeGiB = try s.int(a)
        case "--password": o.createPassword = try s.value(a)
        case "--keep-cache": o.keepCache = true
        case "--accept-eula": o.acceptLicense = true
        case "--ssh-password": o.showSSHPassword = try s.value(a)
        default: return false
        }
        return true
    }

    /// Crash reporting, plus help (which exits).
    static func applyDiagnostics(_ a: String, to o: inout Options, s: inout ArgScanner) throws -> Bool {
        switch a {
        case "--no-crash-reports": o.noCrashReports = true
        case "--sentry-test-event": o.sentryTestEvent = true
        case "--sentry-test-crash":
            let v = try s.value(a)
            guard ["abort", "segv", "metal", "panic", "kill", "term", "shader", "gpu-teardown"].contains(v) else {
                throw OptionError("--sentry-test-crash: abort, segv, metal, panic, kill, term, shader or gpu-teardown")
            }
            o.sentryTestCrash = v
        case "-h", "--help":
            print(usage)
            exit(0)
        default: return false
        }
        return true
    }
}
