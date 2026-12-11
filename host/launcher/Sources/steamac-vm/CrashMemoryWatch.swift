import Darwin
import Foundation
import MachO

/// Supervisor: the host's memory pressure changes (DispatchSource) while a VM process runs,
/// with that process's footprint at each, for "VM process killed" reports; each change is
/// also logged (launcher log, breadcrumbs).
final class MemoryWatch: @unchecked Sendable {
    private let lock = NSLock()
    private var source: DispatchSourceMemoryPressure?
    private var timer: DispatchSourceTimer?
    private var started = Date()
    private var events: [(at: Date, level: String, footprint: UInt64?)] = []
    private var samples: [(at: Date, text: String)] = []
    private var nextSample = 0
    private var sampledPeak: (at: Date, level: String, footprint: UInt64)?

    func start() {
        guard source == nil else { return }
        let s = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .global(qos: .utility))
        s.setEventHandler { [weak self, weak s] in
            guard let e = s?.data else { return }
            self?.record(e.contains(.critical) ? "critical" : e.contains(.warning) ? "warning" : "normal")
        }
        s.resume()
        source = s
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + 10, repeating: 10, leeway: .seconds(1))
        timer.setEventHandler { [weak self] in self?.sample() }
        timer.resume()
        self.timer = timer
    }

    /// A new VM process: the history starts with the current level.
    func reset() {
        let level = CrashReporting.HostMemory.pressureLevel()
        lock.withLock {
            started = Date()
            events = [(started, level, nil)]
            samples.removeAll(keepingCapacity: true)
            samples.reserveCapacity(12)
            nextSample = 0
            sampledPeak = nil
        }
    }

    private func record(_ level: String) {
        let pid = Supervisor.vmPid
        let footprint = pid > 0 ? VMExit.footprint(pid: pid)?.current : nil
        lock.withLock {
            events.append((Date(), level, footprint))
            if events.count > 24 { events.removeSubrange(1..<(events.count - 23)) }   // keep the start
        }
        log("memory pressure: \(level)" + (footprint.map { " (VM process footprint \(CrashReporting.gib($0)))" } ?? ""))
    }

    /// Host state must be sampled before a kill: sampling only after waitpid sees memory
    /// already reclaimed from the VM (STEAMAC-S). Keep two minutes without per-tick logging.
    private func sample() {
        let pid = Supervisor.vmPid
        guard pid > 0, let footprint = VMExit.footprint(pid: pid) else { return }
        let at = Date()
        let host = CrashReporting.HostMemory.current()
        let text = "VM footprint \(CrashReporting.gib(footprint.current)); " + host.summary
        lock.withLock {
            // A sample taken across a guest reboot must not enter the new VM's history.
            guard at >= started, Supervisor.vmPid == pid else { return }
            if samples.count < 12 { samples.append((at, text)) }
            else { samples[nextSample] = (at, text) }
            nextSample = (nextSample + 1) % 12
            if CrashReporting.HostMemory.pressureRank(host.pressure)
                > CrashReporting.HostMemory.pressureRank(sampledPeak?.level ?? "unknown") {
                sampledPeak = (at, host.pressure, footprint.current)
            }
        }
    }

    func recentSamples() -> String {
        lock.withLock {
            let now = Date()
            var lines = ["Pre-exit samples (every 10 s; values at report time may already be reclaimed):"]
            for offset in 0..<samples.count {
                let s = samples[(samples.count == 12 ? nextSample + offset : offset) % 12]
                lines.append("\(Int(now.timeIntervalSince(s.at))) s ago: \(s.text)")
            }
            if samples.isEmpty { lines.append("none (VM ran less than one sampling interval)") }
            return lines.joined(separator: "\n")
        }
    }

    static func selfCheck() -> [String] {
        let watch = MemoryWatch()
        // STEAMAC-S 30edebe2: dispatch events only say warning, but pre-exit
        // sysctl samples caught critical; post-exit warning must not erase it.
        watch.events = [(Date(), "warning", nil)]
        watch.sampledPeak = (Date(), "critical", 31 << 30)
        let summary = watch.summary(including: "normal")
        if summary.maxLevel != "critical" || !summary.text.contains("sampled critical")
            || !summary.text.contains("VM 31.0 GiB") {
            return ["kill: sampled critical pressure lost when no dispatch event arrived"]
        }
        return []
    }

    /// "normal at start; warning 5m12s ago (VM 14.2 GiB); critical 40s ago (VM 15.1 GiB)" and the
    /// highest level seen.
    func summary(including currentLevel: String) -> (text: String, maxLevel: String) {
        let rank = CrashReporting.HostMemory.pressureRank
        return lock.withLock {
            let now = Date()
            var max = currentLevel
            var parts: [String] = []
            for (i, e) in events.enumerated() {
                if rank(e.level) > rank(max) { max = e.level }
                let age = Int(now.timeIntervalSince(e.at))
                let when = i == 0 ? "at start (\(age / 60)m\(age % 60)s ago)" : "\(age / 60)m\(age % 60)s ago"
                parts.append("\(e.level) \(when)" + (e.footprint.map { " (VM \(CrashReporting.gib($0)))" } ?? ""))
            }
            if let peak = sampledPeak, rank(peak.level) > rank(max) {
                max = peak.level
                parts.append("sampled \(peak.level) \(Int(now.timeIntervalSince(peak.at))) s ago (VM \(CrashReporting.gib(peak.footprint)))")
            }
            return (parts.isEmpty ? "not watched" : parts.joined(separator: "; "), max)
        }
    }
}
