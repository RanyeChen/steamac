import Combine
import Darwin
import Foundation
import MachO
import Metal
import Sentry
import Security
import SystemConfiguration

/// Crash and error reporting through Sentry (self-hosted, sentry.fxgam.es). Opt-out: Settings >
/// General "Send crash reports and diagnostics" (`sendCrashReports`, on by default, also shown
/// in the setup assistant's Set Up step); `--no-crash-reports` or
/// `STEAMAC_SENTRY=0` turn it off for one run. Off = the SDK is never started (no network).
///
/// Both processes report: the supervisor (launcher role) and every VM process (vm role; native
/// crashes there come from Metal/MoltenVK asserts, libkrun/virglrenderer aborts and panics that
/// cross libkrun's C API). Each role has its own SDK cache, so a VM-process crash is uploaded
/// when the next VM process starts. The supervisor routes stderr through a pipe (StderrTap): every
/// line of both processes (launcher log, MoltenVK, libkrun/virglrenderer) reaches the terminal or
/// log file unchanged and also becomes a scrubbed breadcrumb, and the few error patterns worth a
/// report (guest GPU context fatal, pipeline compile failures, Rust panics) are recognised there.
/// Volume is kept low: one event per fingerprint per process, a small per-kind and total budget,
/// and a persistent "already reported" list per fingerprint.
enum CrashReporting {
    static let dsn = "https://2af7807225b4fc150d9436d1f16165b8@sentry.fxgam.es/39"
    static let disableEnv = "STEAMAC_SENTRY"
    static let debugEnv = "STEAMAC_SENTRY_DEBUG"
    static let runIdEnv = "STEAMAC_RUN_ID"
    static let noFlag = "--no-crash-reports"

    /// Settings / first-run explanation (one line) and the "What is sent" list.
    static let summary = String(localized: "Crash reports and rare errors go to the FX Steam Launcher developers (Sentry). No personal data.")
    static let whatIsSent = [
        String(localized: "Crash reports of the launcher and the VM process: crash reason, stack traces, loaded libraries."),
        String(localized: "A few errors: guest GPU context lost, shader pipeline compile failures (with failing Metal shader source: up to two scrubbed attachments of 256 KiB per process), libkrun panics, failed disk creation or first-start setup, VM stopped unexpectedly or killed (with the Mac's memory use), SteamOS not responding."),
        String(localized: "The launcher's last ~200 log lines (launcher, MoltenVK, libkrun and virglrenderer messages; home folder paths shortened to ~) and the boot stages."),
        String(localized: "Versions and setup: app, macOS, libkrun/virglrenderer/MoltenVK builds, kernel, SteamOS build, Mac model, GPU, VM CPUs/RAM/display mode, game App IDs."),
        String(localized: "A random install ID (not linked to you) to count affected Macs."),
        String(localized: "Never: your name, user or computer name, IP address, Steam account, game titles, files, or the SteamOS console."),
    ]

    enum Role: String { case launcher, vm }

    enum Kind: String {
        case gpuContextFatal = "gpu-context-fatal"
        case pipelineCompile = "pipeline-compile-failed"
        case rustPanic = "rust-panic"
        case provisionFailed = "provision-failed"
        case diskCreationFailed = "disk-creation-failed"
        case installationIncomplete = "installation-incomplete"
        case vmExited = "vm-exited-unexpectedly"
        case vmKilled = "vm-killed"
        case notResponding = "steamos-not-responding"
        case test = "test-event"

        var title: String {
            switch self {
            case .gpuContextFatal: return "Guest GPU context fatal"
            case .pipelineCompile: return "Pipeline compile failed"
            case .rustPanic: return "Rust panic"
            case .provisionFailed: return "SteamOS first-start setup failed"
            case .diskCreationFailed: return "Disk creation failed"
            case .installationIncomplete: return "App installation is incomplete"
            case .vmExited: return "VM exited unexpectedly"
            case .vmKilled: return "VM process killed"
            case .notResponding: return "SteamOS not responding"
            case .test: return "Sentry test event"
            }
        }

        /// The same fingerprint is reported again only after this long (persistent list).
        var quietPeriod: TimeInterval {
            switch self {
            case .pipelineCompile: return 30 * 86400   // first occurrence per shader message
            case .installationIncomplete: return .infinity   // once per installation, not daily
            case .test: return 0
            default: return 86400
            }
        }

        /// Reports of this kind per process.
        var budget: Int {
            switch self {
            case .gpuContextFatal, .vmExited, .vmKilled, .notResponding, .provisionFailed, .diskCreationFailed: return 2
            case .installationIncomplete: return 1
            default: return 5
            }
        }
    }

    // MARK: state

    private static let lock = NSLock()
    nonisolated(unsafe) private static var role = Role.launcher
    nonisolated(unsafe) private static var configured = false
    nonisolated(unsafe) private(set) static var running = false
    /// Why this run is off regardless of the setting (`--no-crash-reports`, STEAMAC_SENTRY=0).
    nonisolated(unsafe) private static var runOverride: String?
    nonisolated(unsafe) private static var test = false
    nonisolated(unsafe) private static var tags: [String: String] = [:]
    nonisolated(unsafe) private static var reportedThisProcess: [String: Bool] = [:]
    nonisolated(unsafe) private static var kindCounts: [Kind: Int] = [:]
    nonisolated(unsafe) private static var settingsSubscription: AnyCancellable?
    nonisolated(unsafe) private static var tap: StderrTap?
    /// Supervisor: run dir of the current boot (VM-process tags, user-exit marker).
    nonisolated(unsafe) private static var runDir: String?
    nonisolated(unsafe) private static var lineScanner = LineScanner()
    nonisolated(unsafe) private static var failedShaderAttachments = FailedShaderAttachments()
    /// The open multi-line message a delayed report was scheduled for (LineScanner.pendingSerial).
    nonisolated(unsafe) private static var scheduledSerial: Int?
    /// Most recent event this process sent (Report a Problem associates its feedback with it).
    nonisolated(unsafe) private static var lastEvent: String?
    /// Supervisor: host memory pressure while the VM runs.
    private static let memoryWatch = MemoryWatch()

    private static func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    static var releaseName: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "0"
        let commit = info["SteamacGitCommit"] as? String ?? "unknown"
        return "\(LauncherSettings.defaultDomain)@\(version)+\(commit)"
    }

    /// What kind of build this is (tag `build_kind`; the environment unless this is a test run).
    enum BuildKind: String {
        /// dist.sh: Developer ID signed by the team it recorded (SteamacDistTeamID) and notarized.
        case release
        /// Any other .app (bundle.sh, ad-hoc or re-signed copies, third-party builds).
        case sourceBuild = "source-build"
        /// The dev launcher work/out/steamac-vm (not a bundle).
        case development
    }

    static let buildKind: BuildKind = {
        guard AppBundle.releaseDefaults else { return .development }
        guard let team = Bundle.main.object(forInfoDictionaryKey: "SteamacDistTeamID") as? String,
              signedByDeveloperID(team: team) else { return .sourceBuild }
        return .release
    }()

    static var environment: String {
        test ? "development" : buildKind.rawValue
    }

    /// The running code's signature is valid and a Developer ID Application certificate of `team`
    /// signed it (Apple's Developer ID requirement). Ad-hoc re-signing drops the team; Info.plist
    /// is sealed by the signature, so the key cannot be added to a signed copy either.
    private static func signedByDeveloperID(team: String) -> Bool {
        guard team.count == 10, team.allSatisfy({ $0.isASCII && ($0.isUppercase || $0.isNumber) }) else { return false }
        let text = "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
            + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"\(team)\""
        var code: SecCode?
        var requirement: SecRequirement?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess, let requirement
        else { return false }
        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }

    private static var cacheDir: String {
        NSHomeDirectory() + "/Library/Caches/" + LauncherSettings.defaultDomain + "/sentry/" + role.rawValue
    }

    /// Random install ID shared by both processes (the SDK's own one is per cache directory):
    /// counts affected Macs, nothing else.
    static let installID: String = {
        let path = AppBundle.appSupportDir + "/crash-reports-install-id"
        if let s = try? String(contentsOfFile: path, encoding: .utf8), UUID(uuidString: s) != nil { return s }
        let id = UUID().uuidString
        try? FileManager.default.createDirectory(atPath: AppBundle.appSupportDir, withIntermediateDirectories: true)
        try? id.write(toFile: path, atomically: true, encoding: .utf8)
        return id
    }()

    /// The saved setting, read from the defaults store (the supervisor also sees changes the VM
    /// process's Settings window made).
    private static var settingAllows: Bool {
        LauncherSettings.shared.defaults.object(forKey: LauncherSettings.Key.sendCrashReports.rawValue) as? Bool ?? true
    }

    // MARK: setup

    /// Once per process, after the options are resolved. Self-tests never report (except the
    /// Sentry tests); `--create-disk` does.
    static func setUp(options: Options, settings: LauncherSettings) {
        let isTest = options.sentryTestEvent || options.sentryTestCrash != nil
        if options.isSelftest && options.createDisk == nil && !isTest { return }
        role = Supervisor.isChild ? .vm : .launcher
        test = isTest
        runOverride = options.noCrashReports
            ? (options.explicit.contains(noFlag) ? noFlag : "\(disableEnv)=0") : nil
        configured = true
        // Supervisor: tap stderr of both processes: the session log Report a Problem attaches
        // (always) and, while reporting is on, breadcrumbs and error patterns. Memory pressure
        // changes go to that log too (and into "VM process killed" reports).
        if role == .launcher && !options.isSelftest {
            tap = StderrTap.install { line in
                RollingLog.launcher.append(line)
                observe(line: line)
            }
            memoryWatch.start()
        }
        if let reason = runOverride {
            log("crash reporting: off for this run (\(reason))")
            return
        }
        if options.sentryTestCrash == "metal" { setenv("MTL_DEBUG_LAYER", "1", 1) }   // before Metal starts
        hostTags(options: options)
        if role == .vm {
            vmTags(options: options)
            // Settings window / first-run checkbox: apply right away in this process.
            settingsSubscription = settings.$sendCrashReports.dropFirst().removeDuplicates().sink { on in
                DispatchQueue.main.async { on ? start() : stop(reason: "turned off in Settings") }
            }
        }
        guard settings.sendCrashReports else {
            log("crash reporting: off (Settings > General)")
            return
        }
        start()
    }

    private static func start() {
        guard configured, runOverride == nil, !locked({ running }) else { return }
        prepareScrubber()
        try? FileManager.default.createDirectory(atPath: cacheDir, withIntermediateDirectories: true)
        let currentTags = locked { tags }
        SentrySDK.start { o in
            o.dsn = dsn
            o.releaseName = releaseName
            o.environment = environment
            o.debug = ProcessInfo.processInfo.environment[debugEnv] == "1"
            o.cacheDirectoryPath = cacheDir
            o.sendDefaultPii = false
            o.maxBreadcrumbs = 200
            o.attachStacktrace = false
            o.enableCrashHandler = true
            o.enableUncaughtNSExceptionReporting = true
            o.enableAutoSessionTracking = false
            o.enableAppHangTracking = false
            o.enableWatchdogTerminationTracking = false
            o.enableAutoBreadcrumbTracking = false
            o.enableNetworkBreadcrumbs = false
            o.enableNetworkTracking = false
            o.enableCaptureFailedRequests = false
            o.enableSwizzling = false
            o.enableAutoPerformanceTracing = false
            o.enableFileIOTracing = false
            o.enableCoreDataTracing = false
            o.enableMetricKit = false
            o.sendClientReports = false
            // A SIGPIPE kill is a lost output pipe, not a crash (reports saved by builds that did
            // not ignore SIGPIPE yet are sent at the next start: STEAMAC-10).
            o.beforeSend = { event in isSIGPIPE(event) ? nil : scrub(event: event) }
            o.beforeBreadcrumb = { crumb in
                crumb.message = crumb.message.map(scrub)
                return crumb
            }
            o.initialScope = { scope in
                scope.setTags(currentTags)
                scope.setUser(User(userId: installID))
                return scope
            }
        }
        locked { running = true }
        log("crash reporting: on (\(environment), build \(buildKind.rawValue), \(releaseName))")
    }

    private static func stop(reason: String) {
        guard locked({ running }) else { return }
        SentrySDK.close()
        locked { running = false }
        log("crash reporting: off (\(reason))")
    }

    /// For reports: on / off and why.
    static var statusSummary: String {
        if let r = runOverride { return "off for this run (\(r))" }
        return locked({ running }) ? "on" : "off (Settings > General)"
    }

    /// Tags of this process plus, in the supervisor, the VM process's (run dir file); scrubbed
    /// (only reports call this).
    static func tagSnapshot(runDir dir: String?) -> [String: String] {
        var t = locked { tags }
        if let dir, let data = FileManager.default.contents(atPath: dir + "/sentry-tags.json"),
           let vm = (try? JSONSerialization.jsonObject(with: data)) as? [String: String] {
            t.merge(vm) { old, _ in old }
        }
        return t.mapValues(scrub)
    }

    /// The last event either process of this session sent (run dir file), else this process's.
    static func lastEventId(runDir dir: String?) -> String? {
        if let dir, let s = try? String(contentsOfFile: dir + "/last-event-id", encoding: .utf8) {
            let id = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if id.count == 32 { return id }
        }
        return locked { lastEvent }
    }

    /// The setting decides whether the SDK runs (supervisor, main thread only: before each boot
    /// and after the VM process ended). SentrySDK.start/close need the main thread, which waits
    /// in waitpid while a VM runs, so reports from the tap thread only check the setting.
    private static func followSetting() {
        guard configured, runOverride == nil, Thread.isMainThread else { return }
        if settingAllows { start() } else { stop(reason: "Settings > General") }
    }

    // MARK: tags

    /// Tags are kept as given (none carries user data by construction) and scrubbed where they
    /// leave the process: beforeSend (scope tags included), report() and tagSnapshot. Scrubbing
    /// here would build the identity patterns on every boot, reporting off included.
    private static func setTags(_ new: [String: String]) {
        let clean = new.filter { !$0.value.isEmpty }.mapValues { String($0.prefix(200)) }
        locked { tags.merge(clean) { $1 } }
        if locked({ running }) { SentrySDK.configureScope { $0.setTags(clean) } }
    }

    private static func hostTags(options: Options) {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        var t = [
            "process": role.rawValue,
            "macos": "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)",
            "mac_model": sysctlString("hw.model") ?? "?",
            "host_cpus": String(ProcessInfo.processInfo.activeProcessorCount),
            "host_mem_gb": String(ProcessInfo.processInfo.physicalMemory >> 30),
            "gpu": MTLCreateSystemDefaultDevice()?.name ?? "none",
            "vm_cpus": String(options.cpus),
            "vm_mem_mib": String(options.memMiB),
            "vm_cpus_auto": String(options.cpusSource == .auto),
            "vm_mem_auto": String(options.memSource == .auto),
            "build_kind": buildKind.rawValue,
        ]
        if let rev = Bundle.main.object(forInfoDictionaryKey: "SteamacMVKPatchRevision") as? String { t["mvk_patch"] = rev }
        if let rev = Bundle.main.object(forInfoDictionaryKey: "SteamacKosmicKrispRevision") as? String { t["kk_patch"] = rev }
        t["vulkan_driver"] = options.vulkanDriver.rawValue
        t["wmtr"] = options.wmtrLibrary == nil ? "off" : "on"
        for (tag, lib) in [("libkrun", "libkrun.1.dylib"), ("virglrenderer", "libvirglrenderer.1.dylib"),
                           ("moltenvk", "libMoltenVK.dylib"), ("kosmickrisp", "libvulkan_kosmickrisp.dylib")] {
            if let uuid = loadedImageUUID(suffix: "/" + lib) { t[tag] = uuid }
        }
        if let run = ProcessInfo.processInfo.environment[runIdEnv] { t["run"] = run }
        if test { t["test"] = "true" }
        locked { tags.merge(t) { $1 } }
    }

    /// VM process: boot settings, kernel version (scanned from the Image in the background).
    private static func vmTags(options: Options) {
        var context = [
            "boot": String(Supervisor.bootNumber),
            "display_mode": options.headless ? "headless"
                : "\(options.guestSize.0)x\(options.guestSize.1)@\(options.refreshRate) \(options.fullscreen ? "fullscreen" : "windowed")"
                    + (options.pixelScale > 1 ? " retina \(options.pixelScale)x" : ""),
            "mouse": options.mouseMode.rawValue,
            "network": options.network ? "on" : "off",
            "sound": options.sound ? "on" : "off",
            "metal_cache": MetalCompilerCache.outcome,
        ]
        context.merge(MetalHUD.diagnostics(requested: LauncherSettings.shared.metalHUD)) { _, new in new }
        context["metal_instrumentation"] = MetalInstrumentation.current().tag
        vmContext(context)
        let kernel = options.kernel
        guard !kernel.isEmpty else { return }
        DispatchQueue.global(qos: .utility).async {
            if let k = kernelVersion(image: kernel) { vmContext(["kernel": k]) }
        }
    }

    /// VM-process tags the supervisor's reports carry too (run dir file, read at report time).
    private static func vmContext(_ new: [String: String], removing: String? = nil) {
        setTags(new)
        if let key = removing {
            let had = locked { tags.removeValue(forKey: key) != nil }
            if had && locked({ running }) { SentrySDK.configureScope { $0.removeTag(key: key) } }
        }
        guard role == .vm, let dir = Supervisor.runDir else { return }
        let keys = ["boot", "display_mode", "kernel", "steamos_build", "layer", "network", "sound", "mouse", "appid", "metal_cache",
                    "metal_hud", "metal_hud_injected", "metal_hud_requested", "metal_hud_driver", "metal_instrumentation"]
        let snapshot = locked { tags.filter { keys.contains($0.key) } }
        if let data = try? JSONSerialization.data(withJSONObject: snapshot) {
            try? data.write(to: URL(fileURLWithPath: dir + "/sentry-tags.json"), options: .atomic)
        }
    }

    /// Persist independently of the breadcrumb ring: shader/encoder logs can evict the HUD
    /// toggle long before a crash (STEAMAC-3). The supervisor copies these tags at report time.
    static func metalHUDChanged() {
        guard configured, role == .vm else { return }
        vmContext(MetalHUD.diagnostics(requested: LauncherSettings.shared.metalHUD))
    }

    /// The serial VM memory timer observes dyld changes even when the HUD setting did not change.
    static func metalInstrumentationChanged(_ summary: String) {
        guard configured, role == .vm else { return }
        vmContext(["metal_instrumentation": summary])
    }

    /// VM process: the game that has the guest's focus (`appid` tag of both processes' events
    /// while it has; Steam, the desktop or an unknown app id clear it).
    static func focusedGame(_ focus: GuestFocus) {
        guard configured, role == .vm else { return }
        if case .game(let id) = focus, id > 0 {
            vmContext(["appid": String(id)])
        } else {
            vmContext([:], removing: "appid")
        }
    }

    /// hvc0 lines of interest (the console itself is never reported): the initramfs names the
    /// SteamOS build it boots and the steamac layer release.
    static func consoleLine(_ raw: String) {
        guard configured, raw.contains("steamac-init: ") else { return }
        if let r = raw.range(of: "steamac-init: rootfs-"), let b = raw.range(of: "BUILD_ID=", range: r.upperBound..<raw.endIndex) {
            let id = raw[b.upperBound...].prefix { !$0.isWhitespace }
            if !id.isEmpty { vmContext(["steamos_build": String(id)]) }
        } else if let r = raw.range(of: "steamac-init: steamac layer "), let c = raw.range(of: ": ", range: r.upperBound..<raw.endIndex) {
            let release = raw[c.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            if !release.isEmpty { vmContext(["layer": release]) }
        }
    }

    // MARK: supervisor hooks

    /// Before each boot: follow the setting, remember the run dir, give the VM process the run id.
    static func supervisorBoot(_ o: Options, boot: Int, runDir dir: String, env: inout [String: String]) {
        guard configured, role == .launcher else { return }
        runDir = dir
        try? FileManager.default.removeItem(atPath: dir + "/user-exit")
        try? FileManager.default.removeItem(atPath: dir + "/sentry-tags.json")
        try? FileManager.default.removeItem(atPath: dir + "/gpu-history.txt")
        locked { lineScanner.resetExitDiagnostics() }
        let run = locked { tags["run"] } ?? String(format: "%08x", arc4random())
        env[runIdEnv] = run
        setTags(["run": run, "boot": String(boot), "vm_cpus": String(o.cpus), "vm_mem_mib": String(o.memMiB),
                 "vm_cpus_auto": String(o.cpusSource == .auto), "vm_mem_auto": String(o.memSource == .auto),
                 "vulkan_driver": o.vulkanDriver.rawValue, "wmtr": o.wmtrLibrary == nil ? "off" : "on"])
        memoryWatch.reset()
        followSetting()
    }

    /// VM process: the user asked the VM to stop (window close, menu, signal, restart).
    static func noteUserExit() {
        guard let dir = Supervisor.runDir else { return }
        FileManager.default.createFile(atPath: dir + "/user-exit", contents: nil)
    }

    /// Exit status of a force quit (a second shutdown request, the app menu's Force Quit). It tells
    /// the supervisor the user asked for it without the user-exit marker, which is a file: with the
    /// Mac's disk full it was never written, and a force quit during the guest's shutdown was
    /// reported as "VM process exited with status 1" with the crash window (STEAMAC-15: libkrun
    /// logged "No space left on device" flushing the guest disk just before).
    static let forceQuitStatus: Int32 = 3

    /// An expected startup refusal already explained by the VM process (e.g. a disk lock race).
    static let startupRejectedStatus: Int32 = 4

    /// Ways to ask a process to end (logout, `kill`, ^C, the terminal closing). The VM process
    /// handles them (guest power key); one that kills it came before its handlers were installed
    /// (first-run sheet, startup) and is no crash.
    static let terminationSignals: Set<Int32> = [SIGTERM, SIGINT, SIGHUP]

    /// The VM process ended in a way the user did not ask for: a crash signal, SIGKILL, or a
    /// non-zero exit without a user request (window close, menu, signal, restart; a force quit exits
    /// with forceQuitStatus). SIGPIPE (its output pipe closed; ignored since STEAMAC-10, see
    /// main.swift) is no crash either.
    static func unexpectedExit(status: Int32, runDir dir: String) -> Bool {
        guard status != 0, status != forceQuitStatus, status != startupRejectedStatus else { return false }
        let signal = status > 128 ? status - 128 : 0
        if terminationSignals.contains(signal) || signal == SIGPIPE { return false }
        let userExit = FileManager.default.fileExists(atPath: dir + "/user-exit")
        return !(userExit && (signal == 0 || signal == SIGKILL))
    }

    private static func isSIGPIPE(_ event: Event) -> Bool {
        event.exceptions?.contains { ($0.mechanism?.meta?.signal?["number"] as? NSNumber)?.int32Value == SIGPIPE } ?? false
    }

    static let killedSummary = "VM process killed (SIGKILL — memory pressure or force quit)"

    /// "VM process crashed (SIGABRT)" / "VM process killed (SIGKILL …)" / "VM process exited with status 1".
    static func exitSummary(status: Int32) -> String {
        guard status > 128 else { return "VM process exited with status \(status)" }
        let signal = status - 128
        return signal == SIGKILL ? killedSummary : "VM process crashed (\(signalName(signal)))"
    }

    /// UI counterpart; exitSummary stays English in reports and logs.
    static func localizedExitSummary(status: Int32) -> String {
        guard status > 128 else { return String(localized: "VM process exited with status \(status)") }
        let signal = status - 128
        return signal == SIGKILL
            ? String(localized: "VM process killed (SIGKILL — memory pressure or force quit)")
            : String(localized: "VM process crashed (\(signalName(signal)))")
    }

    /// Supervisor: the VM process ended. A multi-line message still collecting lines is reported
    /// whatever the exit; besides, non-zero exits the user did not ask for and every crash
    /// (signal) are. Flushes before the supervisor exits.
    static func vmExited(_ exit: VMExit) {
        guard configured, role == .launcher, let dir = runDir else { return }
        let unexpected = unexpectedExit(status: exit.status, runDir: dir)
        let userExit = FileManager.default.fileExists(atPath: dir + "/user-exit")
        let signal = exit.signal
        followSetting()
        tap?.waitIdle()   // the VM process's last lines are breadcrumbs of this report
        let (pending, last, nativeException) = locked {
            (lineScanner.flushPending(), lineScanner.lastError, lineScanner.nativeException.joined(separator: "\n"))
        }
        for f in pending { report(f.kind, key: f.key, message: f.message, extra: f.extra) }
        guard unexpected else {
            if !pending.isEmpty { flush() }
            return
        }
        var exitTags = ["exit_status": String(exit.status), "signal": signal != 0 ? signalName(signal) : "none",
                        "user_exit": userExit ? "yes" : "no"]
        if signal == SIGKILL {
            // jetsam (the kernel's memory kill) or someone's SIGKILL: Force Quit in the Dock or
            // the Force Quit window, Activity Monitor, kill -9.
            let host = HostMemory.current()
            let pressure = memoryWatch.summary(including: host.pressure)
            let reason = exit.detail == nil ? "unknown" : exit.killedForMemory ? "jetsam" : "not-jetsam"
            let detail = exit.detail.map { " (exit detail 0x\(String($0, radix: 16)))" } ?? ""
            var lines = [
                killedSummary,
                "kernel memory-kill flag (NOTE_EXIT_MEMORY): \(reason == "jetsam" ? "set" : reason == "unknown" ? "unavailable" : "not set")\(detail)",
                exit.footprintSummary(vmMemoryMiB: locked { tags["vm_mem_mib"] }),
                "host memory after exit (may already be reclaimed): " + host.summary,
                "memory pressure since the VM started: " + pressure.text,
            ]
            if !exit.killedForMemory {
                lines.append("SIGKILL source is unknown; an unset memory-kill flag does not rule out memory-related termination.")
            }
            exitTags["kill_reason"] = exit.killedForMemory ? "jetsam" : "unknown"
            exitTags["memory_kill_flag"] = reason == "jetsam" ? "set" : reason == "unknown" ? "unavailable" : "not-set"
            exitTags["memory_pressure"] = host.pressure
            exitTags["memory_pressure_max"] = pressure.maxLevel
            if let pct = host.availablePercent { exitTags["host_mem_available_pct"] = String(pct) }
            report(.vmKilled, key: reason, message: lines.joined(separator: "\n"), level: .warning, tags: exitTags,
                   extra: ["memory_history": memoryWatch.recentSamples()])
        } else {
            let lastError = last.map { ": \($0)" } ?? ""
            var key = signal != 0 ? signalName(signal) : "status \(exit.status)"
            var lines = [exitSummary(status: exit.status) + lastError]
            var extra: [String: String] = [:]
            if signal != 0 && !nativeException.isEmpty {
                lines.append(nativeException.components(separatedBy: "\n")[0])
                extra["native_exception_stderr"] = nativeException
                // CPPExceptionTerminate is Sentry's catch-all terminate hook, not the throw site.
                // Distinct ObjC exceptions must not all group as a single SIGABRT in that hook.
                key += " " + normalize(nativeException.components(separatedBy: "\n")[0])
            }
            // macOS's report names the crash site, so crashes group by it instead of by signal, and
            // carries what Sentry's report of the VM process leaves out: libmalloc's message on a
            // heap corruption trap (STEAMAC-31/13: SIGTRAP in libsystem_malloc under
            // mtl_new_compute_pipeline_state, no message).
            var capture = ""
            let crash = signal != 0 ? SystemCrashReport.find(pid: exit.pid, timeout: 8, diagnostics: &capture) : nil
            if let crash {
                if let site = crash.site {
                    lines[0] = exitSummary(status: exit.status) + " in " + site + lastError
                    key += " " + site
                    exitTags["crash_site"] = String(site.prefix(200))
                }
                lines += crash.messages
                extra["macos_crash_report"] = crash.summary
            }
            if signal != 0 {
                extra["macos_crash_report_capture"] = capture
                log("crash report capture: \(capture)")
                // Report a Problem attaches this log: with crash reporting off it is the only way the
                // crash site reaches us (STEAMAC-BC: a SIGSEGV report logged frames=7 but carried none).
                for line in crash?.summary.components(separatedBy: "\n") ?? [] { log("crash report: \(line)") }
            }
            report(.vmExited, key: key, message: lines.joined(separator: "\n"), tags: exitTags, extra: extra)
        }
        flush()
    }

    /// Before a deliberate exit right after a report.
    static func flush(timeout: TimeInterval = 5) {
        if locked({ running }) { SentrySDK.flush(timeout: timeout) }
    }

    /// Supervisor exit: the pipe's remaining lines go out before the process ends.
    static func finish() {
        tap?.drain(timeout: 2)
    }

    // MARK: VM-process hooks

    static func stallNotResponding(_ diagnostic: StallMonitor.Diagnostic) {
        report(.notResponding, key: "not-responding", message: "SteamOS not responding (no GPU work for \(Int(diagnostic.idle)) s)",
               tags: ["stall_seconds": String(Int(diagnostic.idle)),
                      "heartbeat_age_seconds": String(Int(diagnostic.heartbeatAge))],
               extra: ["stall_history": diagnostic.history, "memory_history": diagnostic.memoryHistory, "thread_snapshot": diagnostic.threadSnapshot])
    }

    static func provisionFailed(reason: String) {
        report(.provisionFailed, key: normalize(reason), message: "Provisioning failed: \(reason.isEmpty ? "(no reason given)" : reason)")
    }

    /// Build the same report for capture and the provisioning self-test (which never sends).
    /// Foundation errors group by domain/code, not NSError's pointers, task UUIDs or URLs.
    /// OptionError has no meaningful numeric code: retain its normalised diagnostic so bugs
    /// such as failed publication and bundle verification do not collapse into one issue.
    static func diskCreationReport(_ error: Error) -> (kind: Kind, key: String, message: String, level: SentryLevel, extra: [String: String])? {
        if let failure = error as? AppBundle.InstallationFailure {
            return (.installationIncomplete, "desync", failure.description, .warning, failure.diagnostics)
        }
        guard DiskCreationFilesystem.rejection(error) == nil, !NetworkFailure.isExpected(error),
              !(error is DiskCreator.Cancelled), !(error is RaucBundle.DevelopmentSignature) else { return nil }
        let e = error as NSError
        let diagnostic = error is OptionError ? normalize("\(error)") : "\(e.domain) \(e.code)"
        return (.diskCreationFailed, diagnostic, "Disk creation failed: \(diagnostic)", .error, ["error_detail": "\(error)"])
    }

    static func diskCreationFailed(_ error: Error, branch: String) {
        guard let failure = diskCreationReport(error) else { return }
        report(failure.kind, key: failure.key, message: failure.message, level: failure.level,
               tags: ["steamos_branch": branch], extra: failure.extra)
    }

    // MARK: log lines

    /// Every `log()` line of this process. In the supervisor the tap sees them (and the VM
    /// process's lines and stderr of the libraries) instead.
    static func logged(_ message: String) {
        guard locked({ running && tap == nil }) else { return }
        SentrySDK.addBreadcrumb(breadcrumb(for: "[steamac-vm] " + message))
    }

    private static func breadcrumb(for line: String) -> Breadcrumb {
        var level = SentryLevel.info
        var category = "stderr"
        if line.hasPrefix("[steamac-vm] ") {
            category = line.hasPrefix("[steamac-vm] progress: ") ? "boot" : "launcher"
            if line.contains("error") || line.contains("fail") { level = .warning }
        } else if line.hasPrefix("[mvk-") {
            category = "moltenvk"
            level = line.hasPrefix("[mvk-error]") ? .error : .warning
        } else if line.contains("virglrenderer") || line.contains("vkr:") {
            category = "virglrenderer"
            level = .warning
        } else if line.contains(" krun") || line.contains("WARN ") || line.contains("ERROR ") {
            category = "libkrun"
            level = line.contains("ERROR ") ? .error : .warning
        }
        let crumb = Breadcrumb(level: level, category: category)
        crumb.message = String(scrub(line).prefix(600))
        return crumb
    }

    /// Supervisor tap: one stderr line of either process. MSL source lines MoltenVK logs after a
    /// failed shader compile go into that report, not the breadcrumbs.
    private static func observe(line: String) {
        guard locked({ running }) else { return }
        if !line.hasPrefix(LineScanner.mslPrefix) { SentrySDK.addBreadcrumb(breadcrumb(for: line)) }
        let (found, serial) = locked { (lineScanner.feed(line), lineScanner.pendingSerial) }
        for f in found { report(f.kind, key: f.key, message: f.message, extra: f.extra) }
        // A multi-line message nothing followed yet: report it after a pause.
        guard let serial, locked({ scheduledSerial != serial }) else { return }
        locked { scheduledSerial = serial }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3) {
            for f in locked({ lineScanner.flushPending(serial: serial) }) {
                report(f.kind, key: f.key, message: f.message, extra: f.extra)
            }
        }
    }

    // MARK: reports

    /// VM process: publish a bounded snapshot for the supervisor's fatal-line reports.
    /// StallMonitor calls this once per second; no history is persisted when reporting is off.
    static func updateGPUHistory(_ history: String) {
        guard locked({ running }), let dir = Supervisor.runDir else { return }
        try? String(scrub(history).prefix(8000)).write(toFile: dir + "/gpu-history.txt", atomically: true, encoding: .utf8)
    }

    /// Rate-limited, deduplicated report (no-op when reporting is off). `extra`: long scrubbed
    /// details (event extra data), `tags`: short searchable values.
    static func report(_ kind: Kind, key: String, message: String, level: SentryLevel = .error,
                       tags extraTags: [String: String] = [:], extra: [String: String] = [:]) {
        guard configured else { return }
        guard locked({ running }) else { return }
        // Supervisor: the VM process's Settings window may have turned reporting off meanwhile.
        if role == .launcher { guard settingAllows else { return } }
        // Excerpt-only reports from older releases must not suppress the new
        // attachment-capable diagnostic for another 30 days; event grouping stays stable.
        let fingerprint = kind.rawValue + "|" + key + (kind == .pipelineCompile ? "|shader-attachments" : "")
        let hasSource = kind == .pipelineCompile && LineScanner.hasShaderSource(extra)
        let allowed: Bool = locked {
            guard kindCounts[kind, default: 0] < kind.budget, reportedThisProcess.count < 12,
                  ReportedStore.claimInProcess(fingerprint, hasSource: hasSource, seen: &reportedThisProcess) else { return false }
            kindCounts[kind, default: 0] += 1
            return true
        }
        guard allowed, test || ReportedStore.claim(fingerprint, quietPeriod: kind.quietPeriod, hasSource: hasSource) else { return }
        let event = Event(level: kind == .test ? .info : level)
        event.message = SentryMessage(formatted: String(scrub(message).prefix(2000)))
        event.fingerprint = [kind.rawValue, String(key.prefix(200))]
        if !extra.isEmpty {
            let limit = kind == .pipelineCompile ? FailedShaderAttachments.extraLimit : 8000
            event.extra = extra.mapValues { String(scrub($0).prefix(limit)) }
        }
        if kind == .gpuContextFatal || kind == .vmKilled, let dir = role == .launcher ? runDir : Supervisor.runDir,
           let history = try? String(contentsOfFile: dir + "/gpu-history.txt", encoding: .utf8) {
            var diagnostics = event.extra ?? [:]
            diagnostics["gpu_history"] = String(scrub(history).prefix(8000))
            event.extra = diagnostics
        }
        var t = extraTags
        t["kind"] = kind.rawValue
        if role == .launcher, let dir = runDir,
           let data = FileManager.default.contents(atPath: dir + "/sentry-tags.json"),
           let vm = (try? JSONSerialization.jsonObject(with: data)) as? [String: String] {
            t.merge(vm) { old, _ in old }
        }
        let scoped = t.mapValues { String(scrub($0).prefix(200)) }
        let attachments = kind == .pipelineCompile ? locked { failedShaderAttachments.claim(extra: extra, scrub: scrub) } : []
        let id = SentrySDK.capture(event: event) { scope in
            scope.setTags(scoped)
            for attachment in attachments { scope.addAttachment(attachment) }
            if kind == .installationIncomplete { scope.clearBreadcrumbs() }
        }.sentryIdString
        locked { lastEvent = id }
        if let dir = role == .launcher ? runDir : Supervisor.runDir {
            try? id.write(toFile: dir + "/last-event-id", atomically: true, encoding: .utf8)
        }
        log("crash reporting: sent \(kind.rawValue) report (\(id.prefix(8)))")
    }

    // MARK: test flags

    /// `--sentry-test-event`: a test event from this process (VM process: then exit, after the
    /// SDK sent it and any crash report left by an earlier VM process). `--sentry-test-crash
    /// MODE`: the VM process crashes right away (abort | segv | metal), dies by SIGKILL (kill: a
    /// "VM process killed" report) or SIGTERM (term: none), logs a sample shader compile failure
    /// (shader) or a guest GPU teardown then one real device loss (gpu-teardown: one report, the
    /// device loss), or (panic) boots with a kernel command line longer than libkrun's 2048-byte
    /// limit: `Cmdline::insert_str().unwrap()` panics inside krun_start_enter, and a panic cannot
    /// unwind out of the extern "C" function, so Rust aborts the process.
    static func runTests(_ options: inout Options) {
        guard configured, options.sentryTestEvent || options.sentryTestCrash != nil else { return }
        if options.sentryTestEvent {
            guard locked({ running }) else {
                log("sentry test: crash reporting is off; nothing sent")
                if role == .vm { exit(0) }
                return
            }
            report(.test, key: role.rawValue, message: "Sentry test event (\(role.rawValue) process)")
            if role == .vm {
                // Crash reports of earlier VM processes are converted and queued after start.
                Thread.sleep(forTimeInterval: 3)
                SentrySDK.flush(timeout: 15)
                log("sentry test: flushed; exiting")
                exit(0)
            }
            SentrySDK.flush(timeout: 15)
        }
        guard role == .vm, let mode = options.sentryTestCrash else { return }
        if mode == "panic" {
            log("sentry test: booting with a 2100-byte kernel command line (libkrun panics in krun_start_enter)")
            options.cmdline += " steamac.sentrytest=" + String(repeating: "x", count: 2100)
            return
        }
        log("sentry test: crashing the VM process (\(mode))")
        Thread.sleep(forTimeInterval: 0.5)   // the log line reaches the supervisor's tap
        TestCrash.run(mode)
    }

    // MARK: scrubbing

    private static let homeRegex = try! NSRegularExpression(pattern: "/Users/[^/\\s\"':,;)]+")
    /// Not systemd instance units (getty@tty1.service) in the guest console.
    private static let emailRegex = try! NSRegularExpression(
        pattern: "[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.(?!(?:service|socket|target|mount|automount|timer|path|slice|scope|device|swap)\\b)[A-Za-z]{2,}")
    private static let ipv4Regex = try! NSRegularExpression(pattern: "(?<![\\w.~-])(?:\\d{1,3}\\.){3}\\d{1,3}(?![\\w.~-])")
    /// The Mac's time zone on the kernel cmdline (MacTime; the `booting …` log line): like the
    /// culture context, never sent.
    private static let timeZoneRegex = try! NSRegularExpression(pattern: "steamac\\.tz=[^\\s\"']*")
    /// Names that identify the user or the Mac (whole words, 4+ characters). Built once, on first
    /// use: a breadcrumb or report while reporting is on (start() builds them in the background)
    /// or a Report a Problem bundle (built off the main thread). Never touched otherwise.
    private static let identityRegexes: [NSRegularExpression] = identityNames.compactMap {
        try? NSRegularExpression(pattern: "\\b" + NSRegularExpression.escapedPattern(for: $0) + "\\b", options: .caseInsensitive)
    }

    /// User name, full name, host name (gethostname), computer name and Bonjour name (configd's
    /// dynamic store). Local sources only: ProcessInfo.hostName and Host.current() resolve the
    /// name through DNS and block for over a minute when the network's DNS server does not answer.
    static var identitySources: [(source: String, name: String)] {
        var sources = [("user", NSUserName()), ("full name", NSFullUserName())]
        var buf = [CChar](repeating: 0, count: Int(MAXHOSTNAMELEN) + 1)
        if gethostname(&buf, buf.count - 1) == 0 { sources.append(("host", String(cString: buf))) }
        if let computer = SCDynamicStoreCopyComputerName(nil, nil) { sources.append(("computer", computer as String)) }
        if let bonjour = SCDynamicStoreCopyLocalHostName(nil) { sources.append(("Bonjour", bonjour as String)) }
        return sources
    }

    /// The identity sources, each also without ".local".
    private static var identityNames: Set<String> {
        var names = identitySources.map(\.name)
        names += names.map { $0.replacingOccurrences(of: ".local", with: "") }
        return Set(names.filter { $0.count >= 4 })
    }

    /// Build the identity patterns on a background queue (reporting turned on).
    private static func prepareScrubber() {
        DispatchQueue.global(qos: .utility).async { _ = identityRegexes }
    }

    /// Settings self-test: the host, computer and Bonjour names are found and every identity name
    /// is redacted (alone, as `NAME.local`, upper case). Logs the sources, never the names.
    static func scrubSelfCheck() -> [String] {
        var failures: [String] = []
        let sources = identitySources
        for required in ["host", "computer", "Bonjour"] where !sources.contains(where: { $0.source == required && !$0.name.isEmpty }) {
            failures.append("scrub: no \(required) name")
        }
        var checked: [String] = []
        for (source, name) in sources {
            let bare = name.replacingOccurrences(of: ".local", with: "")
            guard bare.count >= 4 else { continue }   // too short to redact (whole words, 4+ characters)
            for text in ["host \(name) said", "smb://\(bare).local/share", "\"\(name.uppercased())\""]
                where scrub(text).range(of: bare, options: .caseInsensitive) != nil {
                failures.append("scrub: \(source) name (\(name.count) chars) not redacted")
            }
            checked.append(source)
        }
        if scrub("cmdline=\"rootwait steamac.tz=America/Argentina/Buenos_Aires steamac.ssh=0\"").contains("Buenos_Aires") {
            failures.append("scrub: steamac.tz not redacted")
        }
        log("selftest-settings: scrub check: \(checked.joined(separator: ", ")) names, steamac.tz: "
            + (failures.isEmpty ? "all redacted" : failures.joined(separator: "; ")))
        return failures
    }

    /// Settings self-test: a force quit is a requested exit without the user-exit marker (STEAMAC-15,
    /// the Mac's disk full), a status-1 exit without it is not; a macOS crash report names the
    /// crash site and libmalloc's message (STEAMAC-31); an app bundle is no disk image (STEAMAC-15).
    static func exitSelfCheck() -> [String] {
        var failures: [String] = []
        failures += MemoryWatch.selfCheck()
        let memoryExit = VMExit(status: 128 + SIGKILL, detail: 0, peakFootprint: 6910 << 20)
        let memoryText = memoryExit.footprintSummary(vmMemoryMiB: "4096", physicalMemory: 8 << 30)
        if memoryExit.killedForMemory || !memoryText.contains("peak/guest-RAM=1.69x")
            || !memoryText.contains("peak/host-RAM=0.84x") || !memoryText.contains("not a process limit") {
            failures.append("kill: peak footprint must include memory beyond configured guest RAM without asserting jetsam")
        }
        if !VMExit(status: 128 + SIGKILL).footprintSummary(vmMemoryMiB: nil).contains("peak footprint ?") {
            failures.append("kill: missing memory evidence must remain unknown")
        }
        let dir = NSTemporaryDirectory() + "steamac-exit-check-\(getpid())"
        try? FileManager.default.createDirectory(atPath: dir + "/Apps.app/Contents", withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        if unexpectedExit(status: forceQuitStatus, runDir: dir) { failures.append("exit: force quit without marker reported") }
        if !unexpectedExit(status: 1, runDir: dir) { failures.append("exit: status 1 without marker not reported") }
        if !unexpectedExit(status: 128 + SIGSEGV, runDir: dir) { failures.append("exit: SIGSEGV not reported") }
        for status in [startupRejectedStatus, 128 + SIGTERM, 128 + SIGINT, 128 + SIGHUP, 128 + SIGPIPE] {
            if unexpectedExit(status: status, runDir: dir) { failures.append("exit: expected status \(status) reported") }
        }
        FileManager.default.createFile(atPath: dir + "/steamos.img", contents: Data(count: 512))
        if AppBundle.isDiskImage(dir + "/Apps.app") { failures.append("disk: an app bundle is a disk image") }
        if AppBundle.isDiskImage(dir + "/steamos.img") { failures.append("disk: a file without a SteamOS GPT is a disk image") }
        let header = #"{"app_name":"steamac-vm","bug_type":"309","name":"steamac-vm"}"#
        let body = #"""
            {"pid": 4242, "exception": {"type": "EXC_BREAKPOINT", "signal": "SIGTRAP", "subtype": "Trace/BPT trap: 5"},
             "asi": {"libsystem_malloc.dylib": ["BUG IN CLIENT OF LIBMALLOC: memory corruption of free block"]},
             "faultingThread": 1,
             "usedImages": [{"name": "libsystem_malloc.dylib", "path": "/usr/lib/system/libsystem_malloc.dylib"},
                            {"name": "libobjc.A.dylib", "path": "/usr/lib/libobjc.A.dylib"},
                            {"name": "libvulkan_kosmickrisp.dylib", "path": "/Applications/FX Steam Launcher.app/Contents/Frameworks/libvulkan_kosmickrisp.dylib"}],
             "threads": [{"frames": [{"imageOffset": 16, "imageIndex": 0}]},
                         {"frames": [{"imageOffset": 290148, "symbol": "_xzm_xzone_malloc_freelist_outlined", "symbolLocation": 868, "imageIndex": 0},
                                     {"imageOffset": 58660, "symbol": "AutoreleasePoolPage::releaseUntil(objc_object**)", "symbolLocation": 196, "imageIndex": 1},
                                     {"imageOffset": 3096316, "symbol": "mtl_new_compute_pipeline_state", "symbolLocation": 160, "imageIndex": 2},
                                     {"imageOffset": 123, "imageIndex": 5}]}]}
            """#
        if SystemCrashReport.parse(header + "\n" + body, pid: 4243) != nil { failures.append("crash report: another pid's report used") }
        if SystemCrashReport.parse(header + "\n" + body.prefix(100), pid: 4242) != nil { failures.append("crash report: a partial report used") }
        let crash = SystemCrashReport.parse(header + "\n" + body, pid: 4242)
        if crash?.site != "mtl_new_compute_pipeline_state" { failures.append("crash report: site \(crash?.site ?? "nil")") }
        if crash?.messages != ["libsystem_malloc.dylib: BUG IN CLIENT OF LIBMALLOC: memory corruption of free block"] {
            failures.append("crash report: messages \(crash?.messages ?? [])")
        }
        if crash?.exception != "EXC_BREAKPOINT SIGTRAP: Trace/BPT trap: 5" || crash?.frames.count != 4
            || crash?.frames.last != "??? + 0x7b" {
            failures.append("crash report: \(crash?.summary ?? "nil")")
        }
        var capture = ""
        if SystemCrashReport.find(pid: 4242, timeout: 0, directory: dir + "/missing", diagnostics: &capture) != nil
            || !capture.contains("directory error") {
            failures.append("crash capture: missing report directory is not diagnosed")
        }
        capture = ""
        if SystemCrashReport.find(pid: 4242, timeout: 0, directory: dir, diagnostics: &capture) != nil
            || !capture.contains("recent=0") || !capture.contains("pid=4242") {
            failures.append("crash capture: no report after timeout is not diagnosed")
        }
        do {
            let fixture = dir + "/steamac-vm-fixture.ips"
            try (header + "\n" + body).write(toFile: fixture, atomically: true, encoding: .utf8)
            capture = ""
            if SystemCrashReport.find(pid: 4243, timeout: 0, directory: dir, diagnostics: &capture) != nil
                || !capture.contains("other-pid=1") {
                failures.append("crash capture: wrong-pid report is not diagnosed")
            }
            capture = ""
            if SystemCrashReport.find(pid: 4242, timeout: 0, directory: dir, diagnostics: &capture)?.site != crash?.site
                || !capture.contains("found") {
                failures.append("crash capture: matching report is not captured")
            }
            try (header + "\n" + body.prefix(100)).write(toFile: fixture, atomically: true, encoding: .utf8)
            capture = ""
            if SystemCrashReport.find(pid: 4242, timeout: 0, directory: dir, diagnostics: &capture) != nil
                || !capture.contains("incomplete=1") {
                failures.append("crash capture: incomplete report is not diagnosed")
            }
        } catch { failures.append("crash capture fixture: \(error)") }
        let incomplete = Event(level: .fatal)
        let native = Exception(value: "Signal 10, Code 1", type: "SIGBUS")
        native.mechanism = Mechanism(type: "signal")
        incomplete.exceptions = [native]
        _ = scrub(event: incomplete)
        if incomplete.tags?["process"] != role.rawValue || incomplete.tags?["native_crash_context"] != "incomplete" {
            failures.append("native crash: tagless cached signal lost its cache-process identity")
        }
        if incomplete.tags?["device"] != nil || incomplete.tags?["macos"] != nil {
            failures.append("native crash: current host mislabeled as historical crash host")
        }
        let complete = Event(level: .fatal)
        complete.exceptions = [native]
        complete.tags = ["process": "vm", "device": "old-device"]
        _ = scrub(event: complete)
        if complete.tags?["process"] != "vm" || complete.tags?["native_crash_context"] != nil {
            failures.append("native crash: existing crash process identity overwritten")
        }
        log("selftest-settings: exit check: force quit, crash report, disk image: "
            + (failures.isEmpty ? "ok" : failures.joined(separator: "; ")))
        return failures
    }

    /// Settings self-test: a guest process's GPU teardown (STEAMAC-G) and the bystander lines after
    /// it produce no finding, also after a pause or the VM process's end; each real fatal line one.
    static func scannerSelfCheck() -> [String] {
        var failures: [String] = []
        var scanner = LineScanner()
        var found = LineScanner.teardownSample.flatMap { scanner.feed($0) }
        found += scanner.flushPending()
        if !found.isEmpty { failures.append("scanner: teardown reported: \(found.map(\.message))") }
        for line in LineScanner.fatalSample {
            var s = LineScanner()
            let f = (LineScanner.teardownSample + [line]).flatMap { s.feed($0) } + s.flushPending()
            if f.count != 1 || f.first?.kind != .gpuContextFatal || f.first?.message.hasSuffix(line) != true {
                failures.append("scanner: \(f.count) findings for \(line)")
            }
        }
        let exception = "*** Terminating app due to uncaught exception 'NSInvalidArgumentException', reason: 'object cannot be nil'"
        _ = scanner.feed(exception)
        _ = scanner.feed("*** First throw call stack:")
        _ = scanner.feed("(")
        _ = scanner.feed("\t3 libwmtr_host.dylib _NSString_getCString + 32")
        _ = scanner.feed(")")
        for _ in 0..<250 { _ = scanner.feed("[steamac-vm] unrelated breadcrumb") }
        if scanner.nativeException.first != exception || scanner.nativeException.last?.contains("_NSString_getCString") != true {
            failures.append("scanner: native exception reason or first-throw stack lost")
        }
        var pipeline = LineScanner()
        let pipelineLines = ["[mvk-error] VK_ERROR_INITIALIZATION_FAILED: Render pipeline compile failed (Error code 3):",
                             "Compiler encountered an internal error.",
                             "[mvk-msl] // Metal pipeline descriptor: alphaToCoverage=0",
                             "[mvk-msl] // Pipeline failure MSL stage=0 entry=main bytes=4000 lines=140 capture=full"]
            + (1...140).map { "[mvk-msl] \($0): vertex line \($0)" }
            + ["[mvk-msl] // Pipeline failure MSL stage=4 entry=main bytes=20 lines=1 capture=full",
               "[mvk-msl] 1: fragment float4 main() {}",
               "[mvk-msl] // Vulkan static blend attachment=0 enabled=1",
               "[mvk-msl] // Failed graphics pipeline stage interfaces",
               "[mvk-msl] // fragment entry=main",
               "[mvk-msl] // in location=0",
               "[mvk-msl] // color-attachment 0 format=80"]
        let pipelines = pipelineLines.flatMap { pipeline.feed($0) } + pipeline.flushPending()
        if pipelines.count != 1 || pipelines.first?.extra["msl_stage_0"]?.contains("140: vertex line 140") != true
            || pipelines.first?.extra["msl_stage_4"]?.contains("fragment float4 main") != true
            || pipelines.first?.extra["msl_interfaces"]?.contains("color-attachment") != true
            || pipelines.first?.extra["msl_interfaces"]?.contains("Vulkan static blend") != true
            || pipelines.first?.extra["msl_interfaces"]?.contains("Metal pipeline descriptor") != true {
            failures.append("scanner: later shader stages or pipeline interfaces lost after vertex source")
        }
        var capped = LineScanner()
        let large = Array(pipelineLines.prefix(3))
            + ["[mvk-msl] // Pipeline failure MSL stage=0 entry=main"]
            + (1...6000).map { "[mvk-msl] \($0): " + String(repeating: "v", count: 80) }
            + Array(pipelineLines.suffix(7))
        let bounded = large.flatMap { capped.feed($0) } + capped.flushPending()
        if bounded.first?.extra.values.contains(where: { $0.count > LineScanner.mslLimit }) != false
            || bounded.first?.extra["msl_stage_0"]?.contains("1400: ") != true
            || bounded.first?.extra["msl_stage_4"]?.contains("fragment float4 main") != true {
            failures.append("scanner: replayable shader source cap lost or crowded out fragment source")
        }
        var library = LineScanner()
        let libraryLines = ["[mvk-error] VK_ERROR_INITIALIZATION_FAILED: Shader library compile failed (Error code 3):",
                            "program_source:299:11: error: cannot initialize float from float4",
                            "[mvk-msl] // Library failure MSL bytes=40000 lines=1107 capture=full"]
            + (1...1107).map { "[mvk-msl] \($0): shader line \($0)" }
        let libraries = libraryLines.flatMap { library.feed($0) } + library.flushPending()
        if libraries.count != 1 || libraries.first?.extra["msl_error_context"]?.contains("1107: shader line 1107") != true {
            failures.append("scanner: full library source lost after 120 lines")
        }
        var compute = LineScanner()
        let computeLines = ["[mvk-error] VK_ERROR_INITIALIZATION_FAILED: Compute pipeline compile failed (Error code 3):",
                            "Compiler encountered an internal error.",
                            "[mvk-msl] // Compute pipeline diagnostics: entry=main hash=1 workgroup=64x1x1",
                            "[mvk-msl] // Metal pipeline descriptor: maxTotalThreadsPerThreadgroup=64",
                            "[mvk-msl] // Pipeline failure MSL stage=5 entry=main capture=full",
                            "[mvk-msl] 1: kernel void main0() {}"]
        let computes = computeLines.flatMap { compute.feed($0) } + compute.flushPending()
        if computes.count != 1 || computes.first?.extra["msl_stage_5"]?.contains("kernel void") != true {
            failures.append("scanner: compute diagnostic preamble split the shader report")
        }
        var cache = LineScanner()
        let cacheLines = ["[mvk-error] VK_ERROR_INITIALIZATION_FAILED: Shader library compile failed (Error code 3):",
                          "error: unable to open output file '/var/folders/steamac-selftest/com.apple.metalfe/306AKY0LJMPLL/monolithic_metal.pcm': 'Operation not permitted'",
                          "program_source:1:10: fatal error: could not build module 'monolithic_metal'"]
        let caches = cacheLines.flatMap { cache.feed($0) } + cache.flushPending()
        if caches.count != 1 || caches.first?.extra["metal_cache_probe"]?.contains("306AKY0LJMPLL") != true {
            failures.append("scanner: runtime Metal module-cache diagnostics lost")
        }
        var interrupted = LineScanner()
        let interruptedLines = [
            "[mvk-error] VK_ERROR_INITIALIZATION_FAILED: Shader library compile failed (Error code 3):",
            "Compilation failed due to an interrupted connection: XPC_ERROR_CONNECTION_INTERRUPTED. This error occurred after multiple retries.",
            "[mvk-msl] // Library failure MSL bytes=32 lines=1 capture=full",
            "[mvk-msl] 1: vertex float4 MainVs() { return 0; }",
        ]
        let interruptions = interruptedLines.flatMap { interrupted.feed($0) } + interrupted.flushPending()
        if interruptions.count != 1
            || interruptions.first?.extra["host_memory"]?.contains("pressure") != true
            || interruptions.first?.extra["msl_error_context"]?.contains("MainVs") != true {
            failures.append("scanner: interrupted Metal compiler lost memory pressure or shader context")
        }
        var interleaved = LineScanner()
        let interleavedLines = [
            "[mvk-error] VK_ERROR_INITIALIZATION_FAILED: Render pipeline compile failed (Error code 2):",
            "Undefined symbols:", "  llvm.agx2.sample.itrproj.1xf, referenced from: VkMain", ".",
            "[steamac-vm] no-picture: shown after 5.0 s (black picture 100.0%)",
            "[mvk-msl] // Metal pipeline descriptor: sampleCount=1",
            "[steamac-vm] memory: unrelated thread",
            "[mvk-msl] // Pipeline failure MSL stage=4 entry=VkMain capture=full",
            "[mvk-msl] 1: fragment float4 VkMain() { return 0.0; }",
            LineScanner.virglLine("vkr: pipeline 2207 creation failed on host; draws using it will be skipped"),
        ]
        let interleavedReports = interleavedLines.flatMap { interleaved.feed($0) } + interleaved.flushPending()
        if interleavedReports.count != 1
            || interleavedReports.first?.extra["msl_stage_4"]?.contains("VkMain()") != true
            || interleavedReports.first?.extra["msl_interfaces"]?.contains("sampleCount=1") != true {
            failures.append("scanner: interleaved launcher lines closed the Metal report before source")
        }
        let source = ["msl_stage_4": "// Pipeline failure MSL stage=4\n1: fragment float4 VkMain() {}"]
        if LineScanner.hasShaderSource(["msl_stage_4": "// Pipeline failure MSL stage=4"])
            || !LineScanner.hasShaderSource(source) {
            failures.append("scanner: source enrichment confused a stage header with shader source")
        }
        // STEAMAC-AD: fields are truncated by Sentry at 16 KiB. Reconstruct exact
        // scrubbed source into bounded, event-scoped attachments without networking.
        func shaderFixture(bytes: Int) -> String {
            var lines = Array(repeating: "// shader attachment padding", count: 1137)
            lines[568] = "kernel void sentryAttachmentMiddle() {}"
            lines[0] = "// /Users/steamac-attachment-test/private/shader.metal"
            let padding = bytes - lines.reduce(0) { $0 + $1.utf8.count + 1 }
            let each = padding / lines.count, extra = padding % lines.count
            for index in lines.indices { lines[index] += String(repeating: "x", count: each + (index < extra ? 1 : 0)) }
            return lines.joined(separator: "\n") + "\n"
        }
        func shaderExtra(_ source: String, library: Bool = false, full: Bool = true) -> [String: String] {
            let lines = source.split(separator: "\n", omittingEmptySubsequences: false).dropLast(source.hasSuffix("\n") ? 1 : 0)
            let header = "// \(library ? "Library failure MSL" : "Pipeline failure MSL stage=5 entry=main0")"
                + " bytes=\(source.utf8.count) lines=\(lines.count) capture=\(full ? "full" : "excerpt")"
            var scanner = LineScanner()
            let log = ["[mvk-error] VK_ERROR_INITIALIZATION_FAILED: \(library ? "Shader library" : "Compute pipeline") compile failed (Error code 2):",
                       "[mvk-msl] " + header]
                + lines.enumerated().map { "[mvk-msl] \($0.offset + 1): \($0.element)" }
            return (log.flatMap { scanner.feed($0) } + scanner.flushPending()).first?.extra ?? [:]
        }
        let adSource = shaderFixture(bytes: 112824)
        var attachments = FailedShaderAttachments()
        let attached = attachments.claim(extra: shaderExtra(adSource), scrub: scrub)
        if attached.count != 1 || attached.first?.data != Data(scrub(adSource).utf8)
            || attached.first?.filename.hasPrefix("shader-") != true
            || attached.first?.filename.hasSuffix(".metal") != true {
            failures.append("scanner: AD-sized source did not become a complete scrubbed shader attachment")
        }
        if !attachments.claim(extra: shaderExtra(adSource, library: true), scrub: scrub).isEmpty {
            failures.append("scanner: the same library/pipeline shader attachment was not deduplicated")
        }
        let maximum = shaderFixture(bytes: FailedShaderAttachments.sourceLimit)
        let maxAttachments = attachments.claim(extra: shaderExtra(maximum), scrub: scrub)
        if maxAttachments.count != 1 || maxAttachments.first?.data != Data(scrub(maximum).utf8)
            || !attachments.claim(extra: shaderExtra("kernel void thirdShader() {}\n"), scrub: scrub).isEmpty {
            failures.append("scanner: shader attachment byte limit or two-per-process budget failed")
        }
        for invalid in [shaderExtra(adSource, full: false), shaderExtra(shaderFixture(bytes: FailedShaderAttachments.sourceLimit + 1)),
                        shaderExtra(String(repeating: "\n", count: 8193))] {
            var rejected = FailedShaderAttachments()
            if !rejected.claim(extra: invalid, scrub: scrub).isEmpty {
                failures.append("scanner: excerpt or over-limit shader became a complete-source attachment")
            }
        }
        var malformed = shaderExtra(adSource)
        malformed["msl_stage_5"] = malformed["msl_stage_5"]?.replacingOccurrences(of: "\n2: ", with: "\n3: ")
        var incomplete = FailedShaderAttachments()
        if !incomplete.claim(extra: malformed, scrub: scrub).isEmpty {
            failures.append("scanner: numbered source with a gap became an attachment")
        }
        let noNewline = "kernel void sentryNoFinalNewline() {}"
        var finalLine = FailedShaderAttachments()
        if finalLine.claim(extra: shaderExtra(noNewline, library: true), scrub: scrub).first?.data != Data(noNewline.utf8) {
            failures.append("scanner: library shader without a final newline changed in its attachment")
        }
        var processClaims: [String: Bool] = [:]
        let claimed = [
            ReportedStore.claimInProcess("shader", hasSource: false, seen: &processClaims),
            ReportedStore.claimInProcess("shader", hasSource: false, seen: &processClaims),
            ReportedStore.claimInProcess("shader", hasSource: true, seen: &processClaims),
            ReportedStore.claimInProcess("shader", hasSource: true, seen: &processClaims),
            ReportedStore.claimInProcess("shader", hasSource: false, seen: &processClaims),
        ]
        if claimed != [true, false, true, false, false] {
            failures.append("scanner: in-process source enrichment was not limited to once")
        }
        let storeRoot = NSTemporaryDirectory() + "steamac-report-store-" + UUID().uuidString
        let store = storeRoot + "/reported.json"
        defer { try? FileManager.default.removeItem(atPath: storeRoot) }
        let claims = [
            ReportedStore.claim("shader", quietPeriod: 1000, at: store, now: 100),
            ReportedStore.claim("shader", quietPeriod: 1000, at: store, now: 101),
            ReportedStore.claim("shader", quietPeriod: 1000, hasSource: true, at: store, now: 102),
            ReportedStore.claim("shader", quietPeriod: 1000, hasSource: true, at: store, now: 103),
            ReportedStore.claim("shader", quietPeriod: 1000, at: store, now: 104),
        ]
        if claims != [true, false, true, false, false] {
            failures.append("scanner: persistent source enrichment was not limited to once")
        }
        do {
            guard ReportedStore.claim("installation", quietPeriod: .infinity, at: store, now: 100) else {
                throw OptionError("first permanent report was suppressed")
            }
            guard var entries = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: store))) as? [String: Double] else {
                throw OptionError("report store is not a timestamp dictionary")
            }
            for i in 0..<2100 { entries["prune-\(i)"] = 10_000_000 + Double(i) }
            try JSONSerialization.data(withJSONObject: entries).write(to: URL(fileURLWithPath: store))
            guard ReportedStore.claim("prune", quietPeriod: 1000, at: store, now: 10_003_000),
                  !ReportedStore.claim("installation", quietPeriod: .infinity, at: store, now: 100_000_000) else {
                throw OptionError("permanent report was lost to age/count pruning")
            }
        } catch { failures.append("scanner: permanent report store: \(error)") }
        log("selftest-settings: scanner check: \(LineScanner.teardownSample.count) teardown lines → no report, "
            + "\(LineScanner.fatalSample.count) fatal lines → one report each: "
            + (failures.isEmpty ? "ok" : failures.joined(separator: "; ")))
        return failures
    }

    static func scrub(_ s: String) -> String {
        var out = s
        func replace(_ re: NSRegularExpression, _ with: (String) -> String) {
            let ns = out as NSString
            let matches = re.matches(in: out, range: NSRange(location: 0, length: ns.length))
            guard !matches.isEmpty else { return }
            let result = NSMutableString(string: out)
            for m in matches.reversed() { result.replaceCharacters(in: m.range, with: with(ns.substring(with: m.range))) }
            out = result as String
        }
        if out.contains("/Users/") { replace(homeRegex) { _ in "~" } }
        if out.contains("@") { replace(emailRegex) { m in m.hasPrefix(LauncherSettings.defaultDomain) ? m : "<email>" } }
        replace(ipv4Regex) { ip in ip.hasPrefix("127.") || ip.hasPrefix("192.168.127.") || ip == "0.0.0.0" ? ip : "<ip>" }
        if out.contains("steamac.tz=") { replace(timeZoneRegex) { _ in "steamac.tz=<redacted>" } }
        for re in identityRegexes { replace(re) { _ in "<redacted>" } }
        return out
    }

    private static func scrubAny(_ v: Any) -> Any {
        switch v {
        case let s as String: return scrub(s)
        case let d as [String: Any]: return d.mapValues(scrubAny)
        case let a as [Any]: return a.map(scrubAny)
        default: return v
        }
    }

    private static func scrub(frames: SentryStacktrace?) {
        for f in frames?.frames ?? [] {
            f.package = f.package.map(scrub)
            f.fileName = f.fileName.map(scrub)
        }
    }

    /// Last line of defence for every event (crash reports from earlier runs included).
    static func scrub(event e: Event) -> Event {
        // STEAMAC-4: a minimal native signal report can lack the crash-time scope entirely.
        // Caches are process-role-specific: this identity is safe even when uploading an old
        // crash. Never backfill host/driver/boot tags from the current run.
        if e.tags?["process"] == nil, e.threads?.isEmpty != false,
           e.exceptions?.contains(where: { $0.mechanism?.type == "signal" && $0.stacktrace == nil }) == true {
            var nativeTags = e.tags ?? [:]
            nativeTags["process"] = role.rawValue
            nativeTags["native_crash_context"] = "incomplete"
            e.tags = nativeTags
        }
        e.serverName = nil
        if let m = e.message { e.message = SentryMessage(formatted: scrub(m.formatted)) }
        if let u = e.user {
            u.ipAddress = nil
            u.username = nil
            u.email = nil
            u.name = nil
        }
        for x in e.exceptions ?? [] {
            x.value = x.value.map(scrub)
            scrub(frames: x.stacktrace)
        }
        for t in e.threads ?? [] {
            t.name = t.name.map(scrub)
            scrub(frames: t.stacktrace)
        }
        scrub(frames: e.stacktrace)
        for d in e.debugMeta ?? [] { d.codeFile = d.codeFile.map(scrub) }
        for b in e.breadcrumbs ?? [] { b.message = b.message.map(scrub) }
        e.context = e.context.map { $0.mapValues { $0.mapValues(scrubAny) } }
        if var device = e.context?["device"] { device.removeValue(forKey: "name"); e.context?["device"] = device }
        e.context?.removeValue(forKey: "culture")   // locale and time zone
        e.extra = e.extra.map { $0.mapValues(scrubAny) }
        e.tags = e.tags.map { $0.mapValues(scrub) }
        return e
    }

    /// Normalised fingerprint text: digits and hex addresses removed, length capped.
    static func normalize(_ s: String) -> String {
        var out = ""
        var lastWasDigit = false
        for ch in scrub(s) {
            if ch.isNumber {
                if !lastWasDigit { out.append("#") }
                lastWasDigit = true
            } else {
                lastWasDigit = false
                out.append(ch)
            }
        }
        return String(out.replacingOccurrences(of: "0x#", with: "#").prefix(300))
    }

    // MARK: helpers

    private static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
        return String(cString: buf)
    }

    /// LC_UUID of a loaded image (matches its dSYM / the debug files dist.sh uploads).
    static func loadedImageUUID(suffix: String) -> String? {
        for i in 0..<_dyld_image_count() {
            guard let name = _dyld_get_image_name(i), String(cString: name).hasSuffix(suffix),
                  let header = _dyld_get_image_header(i) else { continue }
            var p = UnsafeRawPointer(header).advanced(by: MemoryLayout<mach_header_64>.size)
            for _ in 0..<header.pointee.ncmds {
                let cmd = p.load(as: load_command.self)
                if cmd.cmd == LC_UUID {
                    let u = p.load(as: uuid_command.self).uuid
                    return UUID(uuid: u).uuidString.lowercased()
                }
                p = p.advanced(by: Int(cmd.cmdsize))
            }
        }
        return nil
    }

    /// "7.2.9-steamac #1 SMP PREEMPT Sun Oct 4 11:27:59 UTC 2026" from a raw arm64 Image.
    static func kernelVersion(image path: String) -> String? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .alwaysMapped) else { return nil }
        let needle = Data("Linux version ".utf8)
        var from = data.startIndex
        while let r = data.range(of: needle, in: from..<data.endIndex) {
            let end = data[r.upperBound...].prefix(400).firstIndex { $0 == 0 || $0 == 10 } ?? min(data.endIndex, r.upperBound + 400)
            let text = String(decoding: data[r.upperBound..<end], as: UTF8.self)
            if let hash = text.range(of: " #"), text[hash.upperBound...].first?.isNumber == true {
                let release = text.prefix { $0 != " " }
                return (release + text[hash.lowerBound...]).split(whereSeparator: \.isWhitespace).joined(separator: " ")
            }
            from = r.upperBound
        }
        return nil
    }

    static func signalName(_ sig: Int32) -> String {
        switch sig {
        case SIGABRT: return "SIGABRT"
        case SIGSEGV: return "SIGSEGV"
        case SIGBUS: return "SIGBUS"
        case SIGILL: return "SIGILL"
        case SIGTRAP: return "SIGTRAP"
        case SIGFPE: return "SIGFPE"
        case SIGKILL: return "SIGKILL"
        case SIGTERM: return "SIGTERM"
        case SIGINT: return "SIGINT"
        case SIGHUP: return "SIGHUP"
        case SIGPIPE: return "SIGPIPE"
        case SIGSYS: return "SIGSYS"
        default: return "signal \(sig)"
        }
    }
}
