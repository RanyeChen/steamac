import Combine
import Darwin
import Foundation
import MachO
import Metal
import Sentry
import Security
import SystemConfiguration

extension CrashReporting {
    // MARK: tags

    /// Tags are kept as given (none carries user data by construction) and scrubbed where they
    /// leave the process: beforeSend (scope tags included), report() and tagSnapshot. Scrubbing
    /// here would build the identity patterns on every boot, reporting off included.
    static func setTags(_ new: [String: String]) {
        let clean = new.filter { !$0.value.isEmpty }.mapValues { String($0.prefix(200)) }
        locked { tags.merge(clean) { $1 } }
        if locked({ running }) { SentrySDK.configureScope { $0.setTags(clean) } }
    }

    static func hostTags(options: Options) {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        var t = [
            "process": role.rawValue,
            "macos": "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)",
            "mac_model": sysctlString("hw.model") ?? "?",
            "host_cpus": String(ProcessInfo.processInfo.activeProcessorCount),
            "host_mem_gb": String(ProcessInfo.processInfo.physicalMemory >> 30),
            "gpu": MTLCreateSystemDefaultDevice()?.name ?? "none",
            "vm_cpus": String(options.cpus),
            "vm_mem_mib": String(options.memMiB),
            "vm_cpus_auto": String(options.cpusSource == .auto),
            "vm_mem_auto": String(options.memSource == .auto),
            "build_kind": buildKind.rawValue,
        ]
        if let rev = Bundle.main.object(forInfoDictionaryKey: "SteamacMVKPatchRevision") as? String { t["mvk_patch"] = rev }
        if let rev = Bundle.main.object(forInfoDictionaryKey: "SteamacKosmicKrispRevision") as? String { t["kk_patch"] = rev }
        t["vulkan_driver"] = options.vulkanDriver.rawValue
        t["wmtr"] = options.wmtrLibrary == nil ? "off" : "on"
        for (tag, lib) in [("libkrun", "libkrun.1.dylib"), ("virglrenderer", "libvirglrenderer.1.dylib"),
                           ("moltenvk", "libMoltenVK.dylib"), ("kosmickrisp", "libvulkan_kosmickrisp.dylib")] {
            if let uuid = loadedImageUUID(suffix: "/" + lib) { t[tag] = uuid }
        }
        if let run = ProcessInfo.processInfo.environment[runIdEnv] { t["run"] = run }
        if test { t["test"] = "true" }
        locked { tags.merge(t) { $1 } }
    }

    /// VM process: boot settings, kernel version (scanned from the Image in the background).
    static func vmTags(options: Options) {
        var context = [
            "boot": String(Supervisor.bootNumber),
            "display_mode": options.headless ? "headless"
                : "\(options.guestSize.0)x\(options.guestSize.1)@\(options.refreshRate) \(options.fullscreen ? "fullscreen" : "windowed")"
                    + (options.pixelScale > 1 ? " retina \(options.pixelScale)x" : ""),
            "mouse": options.mouseMode.rawValue,
            "network": options.network ? "on" : "off",
            "sound": options.sound ? "on" : "off",
            "metal_cache": MetalCompilerCache.outcome,
        ]
        context.merge(MetalHUD.diagnostics(requested: LauncherSettings.shared.metalHUD)) { _, new in new }
        context["metal_instrumentation"] = MetalInstrumentation.current().tag
        vmContext(context)
        let kernel = options.kernel
        guard !kernel.isEmpty else { return }
        DispatchQueue.global(qos: .utility).async {
            if let k = kernelVersion(image: kernel) { vmContext(["kernel": k]) }
        }
    }

    /// VM-process tags the supervisor's reports carry too (run dir file, read at report time).
    private static func vmContext(_ new: [String: String], removing: String? = nil) {
        setTags(new)
        if let key = removing {
            let had = locked { tags.removeValue(forKey: key) != nil }
            if had && locked({ running }) { SentrySDK.configureScope { $0.removeTag(key: key) } }
        }
        guard role == .vm, let dir = Supervisor.runDir else { return }
        let keys = ["boot", "display_mode", "kernel", "steamos_build", "layer", "network", "sound", "mouse", "appid", "metal_cache",
                    "metal_hud", "metal_hud_injected", "metal_hud_requested", "metal_hud_driver", "metal_instrumentation"]
        let snapshot = locked { tags.filter { keys.contains($0.key) } }
        if let data = try? JSONSerialization.data(withJSONObject: snapshot) {
            try? data.write(to: URL(fileURLWithPath: dir + "/sentry-tags.json"), options: .atomic)
        }
    }

    /// Persist independently of the breadcrumb ring: shader/encoder logs can evict the HUD
    /// toggle long before a crash (STEAMAC-3). The supervisor copies these tags at report time.
    static func metalHUDChanged() {
        guard configured, role == .vm else { return }
        vmContext(MetalHUD.diagnostics(requested: LauncherSettings.shared.metalHUD))
    }

    /// The serial VM memory timer observes dyld changes even when the HUD setting did not change.
    static func metalInstrumentationChanged(_ summary: String) {
        guard configured, role == .vm else { return }
        vmContext(["metal_instrumentation": summary])
    }

    /// VM process: the game that has the guest's focus (`appid` tag of both processes' events
    /// while it has; Steam, the desktop or an unknown app id clear it).
    static func focusedGame(_ focus: GuestFocus) {
        guard configured, role == .vm else { return }
        if case .game(let id) = focus, id > 0 {
            vmContext(["appid": String(id)])
        } else {
            vmContext([:], removing: "appid")
        }
    }

    /// hvc0 lines of interest (the console itself is never reported): the initramfs names the
    /// SteamOS build it boots and the steamac layer release.
    static func consoleLine(_ raw: String) {
        guard configured, raw.contains("steamac-init: ") else { return }
        if let r = raw.range(of: "steamac-init: rootfs-"), let b = raw.range(of: "BUILD_ID=", range: r.upperBound..<raw.endIndex) {
            let id = raw[b.upperBound...].prefix { !$0.isWhitespace }
            if !id.isEmpty { vmContext(["steamos_build": String(id)]) }
        } else if let r = raw.range(of: "steamac-init: steamac layer "), let c = raw.range(of: ": ", range: r.upperBound..<raw.endIndex) {
            let release = raw[c.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            if !release.isEmpty { vmContext(["layer": release]) }
        }
    }
}
