import Combine
import Darwin
import Foundation
import MachO
import Metal
import Sentry
import Security
import SystemConfiguration

extension CrashReporting {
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
}
