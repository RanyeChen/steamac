import Darwin
import Foundation

/// Supervisor stderr: fd 2 becomes a pipe; a reader thread copies everything to the original
/// stderr (terminal or log file) and hands complete lines to `onLine`. The VM process inherits
/// the pipe, so its output survives its crash (bytes already written stay in the pipe).
final class StderrTap {
    private let original: Int32
    private let readFD: Int32
    private let onLine: (String) -> Void
    private let done = DispatchSemaphore(value: 0)
    private let idle = NSCondition()
    private var busy = false
    /// FIONREAD = _IOR('f', 127, int) (the macro is not imported into Swift).
    private static let fionread: UInt = 0x4004_667f

    private init(original: Int32, readFD: Int32, onLine: @escaping (String) -> Void) {
        self.original = original
        self.readFD = readFD
        self.onLine = onLine
    }

    static func install(onLine: @escaping (String) -> Void) -> StderrTap? {
        var fds: [Int32] = [0, 0]
        let original = dup(STDERR_FILENO)
        guard original >= 0, pipe(&fds) == 0 else { return nil }
        _ = fcntl(original, F_SETFD, FD_CLOEXEC)
        _ = fcntl(fds[0], F_SETFD, FD_CLOEXEC)
        let tap = StderrTap(original: original, readFD: fds[0], onLine: onLine)
        guard dup2(fds[1], STDERR_FILENO) >= 0 else { return nil }
        close(fds[1])
        let t = Thread { tap.run() }
        t.name = "steamac.stderr-tap"
        t.qualityOfService = .utility
        t.start()
        atexit { CrashReporting.finish() }
        return tap
    }

    private func run() {
        var buf = [UInt8](repeating: 0, count: 65536)
        var partial = [UInt8]()
        while true {
            let n = buf.withUnsafeMutableBytes { read(readFD, $0.baseAddress, $0.count) }
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { break }
            idle.lock(); busy = true; idle.unlock()
            buf.withUnsafeBytes { p in
                var off = 0
                while off < n {
                    let w = write(original, p.baseAddress! + off, n - off)
                    if w < 0 && errno == EINTR { continue }
                    if w <= 0 { break }
                    off += w
                }
            }
            partial.append(contentsOf: buf[0..<n])
            while let nl = partial.firstIndex(of: 10) {
                let line = String(decoding: partial[..<nl].prefix(2000), as: UTF8.self)
                partial.removeSubrange(...nl)
                onLine(line)
            }
            if partial.count > 8192 { partial.removeAll() }
            var avail: Int32 = 0
            if ioctl(readFD, StderrTap.fionread, &avail) == 0 && avail == 0 {
                idle.lock(); busy = false; idle.broadcast(); idle.unlock()
            }
        }
        idle.lock(); busy = false; idle.broadcast(); idle.unlock()
        done.signal()
    }

    /// Until everything written so far was processed (or 1 s).
    func waitIdle() {
        idle.lock()
        defer { idle.unlock() }
        var avail: Int32 = 0
        let deadline = Date().addingTimeInterval(1)
        while busy || (ioctl(readFD, StderrTap.fionread, &avail) == 0 && avail > 0) {
            if !idle.wait(until: deadline) { break }
        }
    }

    /// Restore fd 2 and let the reader finish the pipe (other holders of the write end, e.g. a
    /// helper still running, cap the wait at `timeout`).
    func drain(timeout: TimeInterval) {
        guard dup2(original, STDERR_FILENO) >= 0 else { return }
        _ = done.wait(timeout: .now() + timeout)
    }
}
