import Foundation
import Metal

/// `--sentry-test-crash MODE` (VM process): crash inside C / Metal / libkrun code, die by a signal
/// (kill: SIGKILL, term: SIGTERM, no report), (shader) log a MoltenVK shader compile failure
/// with its MSL source and vkr's pipeline line, or (gpu-teardown) log STEAMAC-G's guest process
/// teardown, wait past the supervisor's pause flush, then log an out-of-memory device loss: the
/// teardown must stay breadcrumbs, the device loss is the run's only report. Then exit normally.
enum TestCrash {
    static func run(_ mode: String) -> Never {
        switch mode {
        case "kill":
            kill(getpid(), SIGKILL)
        case "term":
            signal(SIGTERM, SIG_DFL)
            kill(getpid(), SIGTERM)
            Thread.sleep(forTimeInterval: 1)
        case "gpu-teardown":
            func emit(_ lines: [String]) {
                let text = lines.joined(separator: "\n") + "\n"
                text.withCString { _ = write(STDERR_FILENO, $0, strlen($0)) }
            }
            emit(LineScanner.teardownSample)
            Thread.sleep(forTimeInterval: 4.5)   // past the 3 s pause after which open messages are reported
            emit([LineScanner.fatalSample[0] + " (sentry test)"])
            Thread.sleep(forTimeInterval: 0.5)
            exit(0)
        case "shader":
            let source = (1...60).map { "[mvk-msl] // sentry test MSL line \($0)" }
                + ["[mvk-msl] ... (60 lines total)", "[mvk-msl] 12: // sentry test MSL line 12"]
            let text = """
                [mvk-error] VK_ERROR_INITIALIZATION_FAILED: Shader library compile failed (Error code 3):
                program_source:12:66: error: member reference base type 'void' is not a structure or union (sentry test)
                                        spvDescriptorSet0.u0.atomic_store(3u, 0u).x;
                                        ~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~^~
                .
                \(source.joined(separator: "\n"))
                [2026-01-01T00:00:00.000000Z WARN  krun_rutabaga_gfx::virgl_renderer] virglrenderer: vkr: pipeline 1 creation failed on host; draws using it will be skipped

                """
            text.withCString { _ = write(STDERR_FILENO, $0, strlen($0)) }
            Thread.sleep(forTimeInterval: 0.5)
            exit(0)
        case "segv":
            // EXC_BAD_ACCESS inside libsystem's memset.
            memset(UnsafeMutableRawPointer(bitPattern: 16), 0, 64)
        case "metal":
            // Metal API assertion (MTL_DEBUG_LAYER set before the device was created): an encoder
            // released without endEncoding.
            if let dev = MTLCreateSystemDefaultDevice(), let q = dev.makeCommandQueue(), let cb = q.makeCommandBuffer() {
                _ = cb.makeComputeCommandEncoder()
                cb.commit()
            }
        default:
            // abort() from a callback inside a C library call (qsort).
            var values: [Int32] = [3, 1, 2]
            qsort(&values, values.count, MemoryLayout<Int32>.size) { _, _ in abort() }
        }
        abort()
    }
}
