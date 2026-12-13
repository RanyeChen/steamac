import Combine
import Darwin
import Foundation
import MachO
import Metal
import Sentry
import Security
import SystemConfiguration

extension CrashReporting {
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
}
