import Foundation
import Sentry
import SystemConfiguration

/// Scrubbing, identity detection and the scrub self checks: everything that decides what leaves
/// this machine. Kept in its own file because that is the part a reviewer has to be able to read
/// whole; the regexes it uses stay in `CrashReporting.swift` (extensions cannot hold storage).
extension CrashReporting {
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
    static var identityNames: Set<String> {
        var names = identitySources.map(\.name)
        names += names.map { $0.replacingOccurrences(of: ".local", with: "") }
        return Set(names.filter { $0.count >= 4 })
    }

    /// Build the identity patterns on a background queue (reporting turned on).
    static func prepareScrubber() {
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

    static func scrubAny(_ v: Any) -> Any {
        switch v {
        case let s as String: return scrub(s)
        case let d as [String: Any]: return d.mapValues(scrubAny)
        case let a as [Any]: return a.map(scrubAny)
        default: return v
        }
    }

    static func scrub(frames: SentryStacktrace?) {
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

}
