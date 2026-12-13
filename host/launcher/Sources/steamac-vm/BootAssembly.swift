import Foundation

extension Options {
    /// Bundle defaults, first-boot payloads and the cmdline words they imply: everything that
    /// needs the app bundle, the disk layout or the supervisor, kept out of `Options.resolve`.
    mutating func assembleBoot(settings: SettingsSnapshot, overrides: inout [SettingsKey: String]) throws {
        if !isSelftest {
            AppBundle.fill(&self, settings: settings, overrides: &overrides)
            if Supervisor.isShrinkBoot {
                try DiskShrinker.attachPending(&self)
            } else {
                Provision.attachPending(&self)
                Provision.attachConfig(&self)
            }
            let words = self.cmdline.split(separator: " ")
            func add(_ key: String, _ value: @autoclosure () -> String?) {
                guard !words.contains(where: { $0.hasPrefix(key + "=") }), let v = value() else { return }
                self.cmdline += " \(key)=\(v)"
            }
            add("steamac.ssh", self.sshPort == 0 ? "0" : "1")
            add("steamac.steam_client", self.steamClient.rawValue)
            add("steamac.gfx", self.wmtrLibrary == nil ? "vulkan" : "dxmt")
            add("steamac.gpu_mib", String(VMSizing.gpuBudgetMiB(memMiB: self.memMiB)))
            add("steamac.share", self.share == nil ? nil : self.shareMount)
            add("steamac.share_library", self.share != nil && self.shareLibrary ? "1" : nil)
            if self.macTime {
                add("steamac.tz", MacTime.zone)
                add("steamac.clock24", MacTime.clock24.map { $0 ? "1" : "0" })
            }
            // systemd-fsck answers yes to e2fsck's questions instead of only preening: a /home with errors
            // preen cannot fix (a VM killed mid-write, two VMs on one disk) is repaired at boot instead of
            // failing /home and every unit after it (boot stuck at "Starting SteamOS services").
            add("fsck.repair", "yes")
        }
    }
}
