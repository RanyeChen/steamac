import Darwin
import Foundation
import MachO

/// How the VM process ended (Supervisor.spawnAndWait reads the details from the zombie before it
/// reaps it).
struct VMExit {
    /// Exit status, or 128 + the signal that killed it.
    var status: Int32
    /// The VM process (0 when it never started).
    var pid: pid_t = 0
    /// kevent NOTE_EXIT_DETAIL bits, nil when the exit was not observed.
    var detail: UInt32?
    /// Lifetime peak phys_footprint, bytes (a zombie's current footprint is already 0).
    var peakFootprint: UInt64?

    var signal: Int32 { status > 128 ? status - 128 : 0 }
    /// The kernel's memorystatus (jetsam) killed it.
    var killedForMemory: Bool { (detail ?? 0) & UInt32(NOTE_EXIT_MEMORY) != 0 }

    func footprintSummary(vmMemoryMiB: String?, physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> String {
        var text = "VM memory \(vmMemoryMiB ?? "?") MiB; VM process peak footprint "
            + (peakFootprint.map(CrashReporting.gib) ?? "?")
        if let peakFootprint {
            if let vmMemoryMiB, let mib = Double(vmMemoryMiB), mib > 0 {
                text += String(format: "; peak/guest-RAM=%.2fx", Double(peakFootprint) / (mib * 1_048_576))
            }
            if physicalMemory > 0 {
                text += String(format: "; peak/host-RAM=%.2fx", Double(peakFootprint) / Double(physicalMemory))
            }
        }
        return text + "; guest RAM is not a process limit (GPU/renderer allocations are additional)"
    }

    /// phys_footprint and its lifetime peak of a running or zombie process, bytes.
    static func footprint(pid: pid_t) -> (current: UInt64, peak: UInt64)? {
        var ri = rusage_info_v4()
        let rc = withUnsafeMutablePointer(to: &ri) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        return rc == 0 ? (ri.ri_phys_footprint, ri.ri_lifetime_max_phys_footprint) : nil
    }
}

/// macOS's own report of a crashed VM process (ReportCrash writes
/// ~/Library/Logs/DiagnosticReports/steamac-vm-<date>.ips a moment after the process died): the
/// exception, the Application Specific Information libraries left for the crash (libmalloc's
/// "BUG IN CLIENT OF LIBMALLOC: …" on a heap corruption trap, which the VM process's own Sentry
/// report does not carry) and the crashed thread's frames, symbolicated from the binaries' symbol
/// tables.
struct SystemCrashReport {
    var exception: String
    /// "<image>: <message>" per Application Specific Information line.
    var messages: [String]
    /// The crashed thread's first frames, "<image> <symbol> + <offset>".
    var frames: [String]
    /// The first frame's symbol outside the system's libraries (/usr/lib, /System).
    var site: String?

    var summary: String { ([exception] + messages + frames).joined(separator: "\n") }

    static let directory = NSHomeDirectory() + "/Library/Logs/DiagnosticReports"

    /// The report of process `pid`, waiting up to `timeout` for ReportCrash to write it.
    static func find(pid: pid_t, timeout: TimeInterval, directory: String = directory,
                     diagnostics: inout String) -> SystemCrashReport? {
        guard pid > 0 else {
            diagnostics = "unavailable: invalid pid=\(pid)"
            return nil
        }
        let started = ProcessInfo.processInfo.systemUptime
        let deadline = started + timeout
        while true {
            let names: [String]
            do { names = try FileManager.default.contentsOfDirectory(atPath: directory) }
            catch {
                let e = error as NSError
                diagnostics = "unavailable: pid=\(pid); directory error \(e.domain) \(e.code)"
                return nil
            }
            var recent = 0, unreadable = 0, incomplete = 0, otherPid = 0
            for name in names where name.hasPrefix("steamac-vm") && name.hasSuffix(".ips") {
                let path = directory + "/" + name
                guard let modified = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date,
                      abs(Date().timeIntervalSince(modified)) < 600 else { continue }
                recent += 1
                guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
                    unreadable += 1
                    continue
                }
                if let report = parse(text, pid: pid) {
                    diagnostics = "found: pid=\(pid); waited=\(String(format: "%.2f", ProcessInfo.processInfo.systemUptime - started))s; frames=\(report.frames.count)"
                    return report
                }
                if let newline = text.firstIndex(of: "\n"),
                   let body = try? JSONSerialization.jsonObject(with: Data(text[text.index(after: newline)...].utf8)) as? [String: Any],
                   let reportedPid = body["pid"] as? Int, reportedPid != Int(pid) {
                    otherPid += 1
                } else {
                    incomplete += 1
                }
            }
            let now = ProcessInfo.processInfo.systemUptime
            guard now < deadline else {
                diagnostics = "unavailable: pid=\(pid); waited=\(String(format: "%.2f", now - started))s; recent=\(recent); unreadable=\(unreadable); incomplete=\(incomplete); other-pid=\(otherPid)"
                return nil
            }
            Thread.sleep(forTimeInterval: min(0.25, deadline - now))
        }
    }

    /// An .ips file: a JSON header line, then the JSON report (nil if it is another process's or
    /// not complete yet).
    static func parse(_ text: String, pid: pid_t) -> SystemCrashReport? {
        guard let newline = text.firstIndex(of: "\n"),
              let body = try? JSONSerialization.jsonObject(with: Data(text[text.index(after: newline)...].utf8)) as? [String: Any],
              (body["pid"] as? Int).map({ pid_t($0) }) == pid else { return nil }
        let exc = body["exception"] as? [String: Any] ?? [:]
        var exception = [exc["type"], exc["signal"]].compactMap { $0 as? String }.joined(separator: " ")
        if let subtype = exc["subtype"] as? String { exception += ": " + subtype }
        var messages: [String] = []
        for (image, lines) in (body["asi"] as? [String: Any] ?? [:]).sorted(by: { $0.key < $1.key }) {
            for line in lines as? [String] ?? [] {
                messages.append(image + ": " + line.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
        let images = body["usedImages"] as? [[String: Any]] ?? []
        let threads = body["threads"] as? [[String: Any]] ?? []
        var frames: [String] = []
        var site: String?
        if let faulting = body["faultingThread"] as? Int, faulting >= 0, faulting < threads.count {
            for frame in (threads[faulting]["frames"] as? [[String: Any]] ?? []).prefix(16) {
                let image = (frame["imageIndex"] as? Int).flatMap { $0 >= 0 && $0 < images.count ? images[$0] : nil }
                let name = image?["name"] as? String ?? "???"
                if let symbol = frame["symbol"] as? String {
                    frames.append("\(name) \(symbol) + \(frame["symbolLocation"] as? Int ?? 0)")
                    let path = image?["path"] as? String ?? ""
                    if site == nil && !path.hasPrefix("/usr/lib/") && !path.hasPrefix("/System/") { site = symbol }
                } else {
                    frames.append("\(name) + 0x\(String(frame["imageOffset"] as? Int ?? 0, radix: 16))")
                }
            }
        }
        return SystemCrashReport(exception: exception, messages: messages, frames: frames, site: site)
    }
}
