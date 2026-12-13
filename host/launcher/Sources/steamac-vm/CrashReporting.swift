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
    static let debugEnv = "STEAMAC_SENTRY_DEBUG"
    static let runIdEnv = "STEAMAC_RUN_ID"
    // Defined in CrashReports.swift; forwarded so existing call sites keep working.
    static var disableEnv: String { CrashReports.disableEnv }
    static var noFlag: String { CrashReports.noFlag }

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
    nonisolated(unsafe) static private(set) var role = Role.launcher
    nonisolated(unsafe) static var configured = false
    nonisolated(unsafe) private(set) static var running = false
    /// Why this run is off regardless of the setting (`--no-crash-reports`, STEAMAC_SENTRY=0).
    nonisolated(unsafe) private static var runOverride: String?
    nonisolated(unsafe) static var test = false
    nonisolated(unsafe) static var tags: [String: String] = [:]
    nonisolated(unsafe) static var reportedThisProcess: [String: Bool] = [:]
    nonisolated(unsafe) static var kindCounts: [Kind: Int] = [:]
    nonisolated(unsafe) private static var settingsSubscription: AnyCancellable?
    nonisolated(unsafe) static var tap: StderrTap?
    /// Supervisor: run dir of the current boot (VM-process tags, user-exit marker).
    nonisolated(unsafe) static var runDir: String?
    nonisolated(unsafe) static var lineScanner = LineScanner()
    nonisolated(unsafe) static var failedShaderAttachments = FailedShaderAttachments()
    /// The open multi-line message a delayed report was scheduled for (LineScanner.pendingSerial).
    nonisolated(unsafe) static var scheduledSerial: Int?
    /// Most recent event this process sent (Report a Problem associates its feedback with it).
    nonisolated(unsafe) static var lastEvent: String?
    /// Supervisor: host memory pressure while the VM runs.
    private static let memoryWatch = MemoryWatch()

    static func locked<T>(_ body: () -> T) -> T {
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
    static var settingAllows: Bool {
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
        LogSink.install { logged($0) }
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
        LogSink.install(nil)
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

    // MARK: scrubbing

    static let homeRegex = try! NSRegularExpression(pattern: "/Users/[^/\\s\"':,;)]+")
    /// Not systemd instance units (getty@tty1.service) in the guest console.
    static let emailRegex = try! NSRegularExpression(
        pattern: "[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.(?!(?:service|socket|target|mount|automount|timer|path|slice|scope|device|swap)\\b)[A-Za-z]{2,}")
    static let ipv4Regex = try! NSRegularExpression(pattern: "(?<![\\w.~-])(?:\\d{1,3}\\.){3}\\d{1,3}(?![\\w.~-])")
    /// The Mac's time zone on the kernel cmdline (MacTime; the `booting …` log line): like the
    /// culture context, never sent.
    static let timeZoneRegex = try! NSRegularExpression(pattern: "steamac\\.tz=[^\\s\"']*")
    /// Names that identify the user or the Mac (whole words, 4+ characters). Built once, on first
    /// use: a breadcrumb or report while reporting is on (start() builds them in the background)
    /// or a Report a Problem bundle (built off the main thread). Never touched otherwise.
    static let identityRegexes: [NSRegularExpression] = identityNames.compactMap {
        try? NSRegularExpression(pattern: "\\b" + NSRegularExpression.escapedPattern(for: $0) + "\\b", options: .caseInsensitive)
    }

    // MARK: helpers

    static func sysctlString(_ name: String) -> String? {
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
