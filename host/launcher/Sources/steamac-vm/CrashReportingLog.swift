import Combine
import Darwin
import Foundation
import MachO
import Metal
import Sentry
import Security
import SystemConfiguration

extension CrashReporting {
    // MARK: log lines

    /// Every `log()` line of this process. In the supervisor the tap sees them (and the VM
    /// process's lines and stderr of the libraries) instead.
    static func logged(_ message: String) {
        guard locked({ running && tap == nil }) else { return }
        SentrySDK.addBreadcrumb(breadcrumb(for: "[steamac-vm] " + message))
    }

    static func breadcrumb(for line: String) -> Breadcrumb {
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
    static func observe(line: String) {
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
}
