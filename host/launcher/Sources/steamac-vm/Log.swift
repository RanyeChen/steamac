import Darwin
import Foundation

/// A consumer for every `log()` line. CrashReporting installs one to keep Sentry breadcrumbs;
/// keeping it a callback is what lets the logger stay a dependency-free utility.
enum LogSink {
    nonisolated(unsafe) static var handler: ((String) -> Void)?

    static func install(_ handler: ((String) -> Void)?) { self.handler = handler }
}

/// Launcher diagnostics go to stderr; stdout carries the guest console.
func log(_ message: String) {
    LogOutput.write("[steamac-vm] \(message)\n")
    LogSink.handler?(message)
}

func fatal(_ message: String) -> Never {
    log("error: \(message)")
    exit(1)
}

/// Where log() writes: stderr until a write fails with EPIPE. The VM process's stderr is the
/// supervisor's tap pipe, gone if the supervisor was killed (STEAMAC-10); SIGPIPE is ignored
/// (main.swift), so the VM process keeps running and the guest finishes its shutdown. Later
/// lines go to the path installed by `installFallback` (the app bundle's log file) or are dropped.
enum LogOutput {
    /// The launcher log file to fall back to once stderr closes; installed by the app at startup.
    nonisolated(unsafe) static var fallbackPath: (@Sendable () -> String?)?

    static func installFallback(_ path: (@Sendable () -> String?)?) { fallbackPath = path }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var fd = STDERR_FILENO

    static func write(_ line: String) {
        lock.lock()
        defer { lock.unlock() }
        guard fd >= 0, !writeAll(fd, line), errno == EPIPE else { return }
        fd = fallbackPath?().map { open($0, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o644) } ?? -1
        guard fd >= 0 else { return }
        _ = writeAll(fd, "[steamac-vm] stderr is closed (pid \(getpid())): the launcher log continues here\n" + line)
    }

    /// False on a write error (errno set).
    private static func writeAll(_ fd: Int32, _ text: String) -> Bool {
        var text = text
        return text.withUTF8 { p in
            var off = 0
            while off < p.count {
                let n = Darwin.write(fd, p.baseAddress! + off, p.count - off)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { return false }
                off += n
            }
            return true
        }
    }
}
