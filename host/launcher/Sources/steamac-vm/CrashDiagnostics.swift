import Darwin
import Foundation

extension CrashReporting {
    static func gib(_ bytes: UInt64) -> String {
        bytes < 1 << 30 ? "\(bytes >> 20) MiB" : String(format: "%.1f GiB", Double(bytes) / 1_073_741_824)
    }

    /// The host's memory right now (vm_stat numbers, swap, the kernel's pressure level).
    struct HostMemory {
        /// normal / warning / critical (kern.memorystatus_vm_pressure_level).
        var pressure: String
        /// kern.memorystatus_level: memory available to apps, percent.
        var availablePercent: Int?
        var summary: String
        var swapUsed: UInt64?
        var swapTotal: UInt64?

        static func pressureRank(_ level: String) -> Int {
            switch level {
            case "normal": return 1
            case "warning": return 2
            case "critical": return 3
            default: return 0
            }
        }

        static func pressureLevel() -> String {
            switch sysctlInt("kern.memorystatus_vm_pressure_level") {
            case 1: return "normal"
            case 2: return "warning"
            case 4: return "critical"
            default: return "unknown"
            }
        }

        static func current() -> HostMemory {
            let pressure = pressureLevel()
            let available = sysctlInt("kern.memorystatus_level")
            var parts = ["host: \(gib(ProcessInfo.processInfo.physicalMemory)) RAM"]
            var vm = vm_statistics64()
            var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
            let kr = withUnsafeMutablePointer(to: &vm) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count) }
            }
            if kr == KERN_SUCCESS {
                let page = UInt64(vm_kernel_page_size)
                parts.append("free \(gib(UInt64(vm.free_count) * page))")
                parts.append("active \(gib(UInt64(vm.active_count) * page))")
                parts.append("inactive \(gib(UInt64(vm.inactive_count) * page))")
                parts.append("wired \(gib(UInt64(vm.wire_count) * page))")
                parts.append("compressed \(gib(UInt64(vm.compressor_page_count) * page))")
            }
            var swap = xsw_usage()
            var size = MemoryLayout<xsw_usage>.size
            let hasSwap = sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0
            if hasSwap {
                parts.append("swap used \(gib(swap.xsu_used)) of \(gib(swap.xsu_total))")
            }
            parts.append("available \(available.map { "\($0) %" } ?? "?")")
            parts.append("pressure \(pressure)")
            return HostMemory(pressure: pressure, availablePercent: available, summary: parts.joined(separator: ", "),
                              swapUsed: hasSwap ? swap.xsu_used : nil, swapTotal: hasSwap ? swap.xsu_total : nil)
        }

        private static func sysctlInt(_ name: String) -> Int? {
            var value: Int32 = 0
            var size = MemoryLayout<Int32>.size
            return sysctlbyname(name, &value, &size, nil, 0) == 0 ? Int(value) : nil
        }
    }
}
