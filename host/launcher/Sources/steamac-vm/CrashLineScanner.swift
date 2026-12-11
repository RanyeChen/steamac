import Foundation

/// Error patterns in the supervisor's stderr stream (both processes). Multi-line messages
/// (MoltenVK compile errors, Rust panics) collect their continuation lines first. virglrenderer's
/// "pipeline N creation failed on host" is no report of its own (a breadcrumb only): the
/// MoltenVK error before it carries the details. Neither are a guest process's teardown
/// (`isTeardown`) and the lines of other threads that stop after it (`isBystander`).
struct LineScanner {
    struct Finding {
        let kind: CrashReporting.Kind
        let key: String
        let message: String
        var extra: [String: String] = [:]
    }

    /// MoltenVK logs complete bounded small shaders, or excerpts of larger sources,
    /// after compilation fails. Keep each stage separate from descriptors and interfaces.
    static let mslPrefix = "[mvk-msl] "
    static let mslLimit = FailedShaderAttachments.recordLimit  // Bounded source + prefixes, at most eight stages.

    private final class Pending {
        let kind: CrashReporting.Kind
        let header: String
        var lines: [String] = []
        var msl: [String] = []
        var mslCount = 0
        var stage: String?
        var stages: [String: String] = [:]
        var interfaces = ""
        var stageCounts: [String: Int] = [:]
        var interfaceCount = 0

        init(kind: CrashReporting.Kind, header: String) { self.kind = kind; self.header = header }

        func appendMSL(_ text: String) {
            if text.hasPrefix("// Metal pipeline descriptor:") || text.hasPrefix("// Vulkan static blend ")
                || text.hasPrefix("// color-attachment ") {
                appendInterface(text)
                return
            }
            let prefix = "// Pipeline failure MSL stage="
            if text.hasPrefix(prefix),
               let number = Int(text.dropFirst(prefix.count).prefix(while: { $0.isNumber })),
               (0...63).contains(number), stages.count < 8 || stages[String(number)] != nil {
                stage = String(number)
            } else if text.hasPrefix("// Failed graphics pipeline stage interfaces") {
                stage = nil
            }
            // Retain complete attachment candidates independently of short extras.
            // Maintain counts while appending: rescanning each growing Swift String
            // for every shader line makes large failure records quadratic.
            if let stage {
                let count = stageCounts[stage, default: 0]
                let addition = String((text + "\n").prefix(max(0, LineScanner.mslLimit - count)))
                stages[stage, default: ""] += addition
                stageCounts[stage, default: 0] += addition.count
            } else if !stages.isEmpty {
                appendInterface(text)
            } else if mslCount < LineScanner.mslLimit {
                let line = String(text.prefix(LineScanner.mslLimit - mslCount))
                msl.append(line)
                mslCount += line.count + 1
            }
        }

        private func appendInterface(_ text: String) {
            guard interfaceCount < LineScanner.mslLimit else { return }
            let addition = String((text + "\n").prefix(LineScanner.mslLimit - interfaceCount))
            interfaces += addition
            interfaceCount += addition.count
        }

        var hasMSL: Bool { !msl.isEmpty || !stages.isEmpty || !interfaces.isEmpty }
    }
    private var pending: Pending?
    private var multiSerial: Int?
    /// Newest multi-line message still open; CrashReporting reports it after a pause.
    var pendingSerial: Int? { multiSerial }
    private var serial = 0
    /// Last launcher error line (`[steamac-vm] error: …`), for VM exit reports.
    private(set) var lastError: String?
    /// Keep the first-throw reason and stack even if other threads fill the breadcrumb ring.
    private(set) var nativeException: [String] = []
    private var collectingNativeException = false

    mutating func resetExitDiagnostics() {
        lastError = nil
        nativeException = []
        collectingNativeException = false
    }

    mutating func feed(_ line: String) -> [Finding] {
        var out: [Finding] = []
        if line.hasPrefix("*** Terminating app due to uncaught exception ") {
            nativeException = [String(line.prefix(2000))]
            collectingNativeException = true
        } else if collectingNativeException {
            if line == ")" || nativeException.count >= 32 {
                collectingNativeException = false
            } else if line.hasPrefix("*** First throw call stack:") || line == "("
                        || line.first?.isWhitespace == true {
                nativeException.append(String(line.prefix(500)))
            }
        }
        if let p = pending {
            if p.kind == .pipelineCompile && line.hasPrefix(Self.mslPrefix) {
                p.appendMSL(String(line.dropFirst(Self.mslPrefix.count)))
                return out
            }
            let continuation = !line.hasPrefix("[") && !line.hasPrefix("thread '")
            if continuation && p.lines.count >= 6 && p.kind == .pipelineCompile && !p.hasMSL {
                return out   // more compiler output than the report keeps; the source may follow
            }
            if continuation && p.lines.count < 6 && !p.hasMSL && !line.trimmingCharacters(in: .whitespaces).isEmpty {
                p.lines.append(line)
                if p.kind == .rustPanic { out.append(finish()) }
                return out
            }
            // Other stderr writers can interleave between Metal's error and its MSL.
            // Keep the report open until its renderer completion, another Metal error,
            // a real fatal event, or the existing timeout/EOF flush.
            if p.kind != .pipelineCompile || line.hasPrefix("[mvk-error]") || line.hasPrefix("[mvk-warn]")
                || line.contains("vkr: pipeline ") && line.contains("creation failed on host") || Self.isGPUFatal(line)
                || line.hasPrefix("thread '") && line.contains("panicked at") {
                out.append(finish())
            }
        }
        if line.hasPrefix("[steamac-vm] error: ") || line.hasPrefix("[steamac-vm] provision failed") {
            lastError = String(line.dropFirst("[steamac-vm] ".count).prefix(300))
        } else if line.contains("failed assertion") || line.contains("panicked at") || line.hasPrefix("Fatal error: ") {
            lastError = String(line.prefix(300))
        }
        if Self.isTeardown(line) || Self.isBystander(line) {
            // breadcrumb only
        } else if Self.isGPUFatal(line) {
            out.append(gpuFatal(line))
        } else if line.hasPrefix("[mvk-error]") && line.contains("compile failed") {
            begin(.pipelineCompile, line)
        } else if line.hasPrefix("thread '") && line.contains("panicked at") {
            begin(.rustPanic, line)
        }
        return out
    }

    /// The open multi-line message (the VM process ended), or only if `serial` names it (a pause
    /// after it).
    mutating func flushPending(serial only: Int? = nil) -> [Finding] {
        guard pending != nil, only == nil || only == multiSerial else { return [] }
        return [finish()]
    }

    static func hasShaderSource(_ extra: [String: String]) -> Bool {
        extra.contains { key, value in
            if key == "msl_error_context" { return !value.isEmpty }
            if key == "msl_source" { return value.contains("#include") || value.contains("using namespace metal;") }
            return key.hasPrefix("msl_stage_") && value.contains("\n1: ")
        }
    }

    private static func isGPUFatal(_ line: String) -> Bool {
        line.contains("fatal decoder state") || line.contains("vn_dispatch_command failed")
            || line.contains("hit device lost") || line.contains("CS error") || line.contains("Lost VkDevice")
            || line.contains("VK_ERROR_DEVICE_LOST")
    }

    /// virglrenderer (patch 0010): "resource N destroyed while ring R uses it (CS error)" /
    /// "… destroyed while the context replies into it (CS error)". Only a guest process tearing
    /// down frees a ring's or reply buffer's resource while the context still uses it: Steam's
    /// gldriverquery / d3ddriverquery probes on every start, a game exiting, fossilize_replay
    /// killed when the user skips Steam's shader processing (STEAMAC-G, 2026-10-05 16:09:54).
    /// The context dies with its process; nothing is lost for anyone else.
    static func isTeardown(_ line: String) -> Bool {
        line.contains("CS error")
            && (line.contains(" destroyed while ring ") || line.contains(" destroyed while the context replies into it"))
    }

    /// virglrenderer (patch 0010): another thread of a context that went fatal stops
    /// ("<command> stopped: the context went fatal on another thread", "…submit_cmd: stopping,
    /// the context went fatal on another thread"); the thread that raised it logs its own line.
    /// The two "early bail" paths likewise only test an already-fatal context/decoder
    /// (vkr_context.c / vkr_ring.c), including normal probe/session teardown (STEAMAC-G).
    static func isBystander(_ line: String) -> Bool {
        line.contains("went fatal on another thread")
            || line.contains("submit_cmd: early bail due to fatal decoder state")
    }

    /// STEAMAC-G 2026-10-05 16:09:54: the user skipped Steam's shader processing (fossilize_replay
    /// killed), then a pipeline compile of the same context stopped; earlier, the driver probes
    /// exiting at Steam start. None of it is a report.
    static let teardownSample: [String] = [
        "vkr: resource 122 destroyed while ring 187651012771488 uses it (CS error)",
        "server: socket disconnected",
        "vkr: destroying context 17 (gldriverquery) with a valid instance",
        "vkr: destroying device with valid objects",
        "vkr: resource 416 destroyed while ring 187650921533472 uses it (CS error)",
        "vkr: resource 429 destroyed while ring 281472897937072 uses it (CS error)",
        "vkr: resource 77 destroyed while the context replies into it (CS error)",
        "vkr: vkCreateGraphicsPipelines stopped: the context went fatal on another thread",
        "vkr: ring_submit_cmd: stopping, the context went fatal on another thread",
        "vkr: submit_cmd: early bail due to fatal decoder state",
        "vkr: ring_submit_cmd: early bail due to fatal decoder state",
    ].map(LineScanner.virglLine)

    /// Lines that stay reports (one each).
    static let fatalSample: [String] = [
        "[mvk-error] VK_ERROR_OUT_OF_DEVICE_MEMORY: Lost VkDevice after MTLCommandBuffer \"vkQueueSubmit MTLCommandBuffer on Queue 0-0\" "
            + "execution failed (code 8): Insufficient Memory (00000008:kIOGPUCommandBufferCallbackErrorOutOfMemory)",
        LineScanner.virglLine("vkr: vkFreeMemory resulted in CS error"),
        LineScanner.virglLine("vkr: ring_submit_cmd: vn_dispatch_command failed"),
        LineScanner.virglLine("vkr: fatal decoder state"),
    ]

    static func virglLine(_ text: String) -> String {
        "[2026-10-05T16:09:54.208470Z WARN  krun_rutabaga_gfx::virgl_renderer] virglrenderer: " + text
    }

    private func gpuFatal(_ line: String) -> Finding {
        Finding(kind: .gpuContextFatal, key: "boot \(ProcessInfo.processInfo.environment[Supervisor.bootEnv] ?? "")",
                message: "Guest GPU context fatal: \(line)")
    }

    private mutating func begin(_ kind: CrashReporting.Kind, _ header: String) {
        serial += 1
        multiSerial = serial
        pending = Pending(kind: kind, header: header)
    }

    private mutating func finish() -> Finding {
        let p = pending!
        pending = nil
        multiSerial = nil
        let detail = p.lines.joined(separator: "\n")
        switch p.kind {
        case .rustPanic:
            // thread 'name' panicked at src/x.rs:12:5:\n<message>
            let at = p.header.range(of: "panicked at ").map { String(p.header[$0.upperBound...]) } ?? p.header
            return Finding(kind: .rustPanic, key: CrashReporting.normalize(at), message: "Rust panic at \(at) \(detail)")
        default:
            var f = Finding(kind: p.kind, key: CrashReporting.normalize(p.header + "\n" + detail), message: "\(p.header)\n\(detail)")
            // Head ("<text>", "... (N lines total)") and error context ("L: <text>") are separate
            // extras, so long head lines never crowd out the lines around the error.
            let isContext = { (s: String) in s.firstIndex(of: ":").map { !s[..<$0].isEmpty && s[..<$0].allSatisfy(\.isNumber) } ?? false }
            let head = p.msl.filter { !isContext($0) }, context = p.msl.filter(isContext)
            if !head.isEmpty { f.extra["msl_source"] = head.joined(separator: "\n") }
            if !context.isEmpty { f.extra["msl_error_context"] = context.joined(separator: "\n") }
            for (stage, source) in p.stages { f.extra["msl_stage_" + stage] = source }
            if !p.interfaces.isEmpty { f.extra["msl_interfaces"] = p.interfaces }
            if let cache = MetalCompilerCache.failureDiagnostics(p.header + "\n" + detail) {
                f.extra["metal_cache_probe"] = cache
            }
            if p.kind == .pipelineCompile && f.message.contains("XPC_ERROR_CONNECTION_INTERRUPTED") {
                // An interrupted compiler service may have crashed or been killed. Free RAM alone
                // cannot distinguish pressure from normal compression (STEAMAC-3X).
                f.extra["host_memory"] = CrashReporting.HostMemory.current().summary
            }
            return f
        }
    }
}
