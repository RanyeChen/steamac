import AppKit
import Combine
import CoreAudio
import GameController
import SwiftUI
// MARK: - Advanced

struct AdvancedTab: View {
    @EnvironmentObject var settings: LauncherSettings
    @EnvironmentObject var context: SettingsContext
    @State private var confirmReset = false
    @StateObject private var password = GuestPasswordModel()
    /// The mount point as typed; saved on submit or focus loss, only when valid (never a prefix of it).
    @State private var mountText = ""
    @FocusState private var mountFocused: Bool
    static let maxCPUs = ProcessInfo.processInfo.activeProcessorCount
    static let maxGiB = max(4, Int(ProcessInfo.processInfo.physicalMemory >> 30) - 4)
    static let host = VMSizing.Host.current
    static let autoCPUs = VMSizing.autoCPUs(host)
    static let autoGiB = VMSizing.autoMemMiB(host) / 1024

    /// The disk the next start boots (its generated SSH password is shown): Settings value, else
    /// the running VM's disk, else the default location.
    private var nextDisk: String? {
        settings.diskImage.isEmpty ? (context.diskPath ?? AppBundle.defaultDisk()) : settings.diskImage
    }

    private var diskStatus: (String, Bool) {
        if !settings.diskImage.isEmpty {
            let ok = AppBundle.isDiskImage(settings.diskImage)
            let path = (settings.diskImage as NSString).abbreviatingWithTildeInPath
            return (ok ? path : path + "\n" + AppBundle.invalidDiskMessage, ok)
        }
        if let d = AppBundle.defaultDisk() { return (String(localized: "Default: \((d as NSString).abbreviatingWithTildeInPath)"), true) }
        return (String(localized: "Default: none found"), false)
    }

    /// The shared folder as shown (red when it is not a readable folder, like the disk image).
    private var shareStatus: (String, Bool) {
        if settings.sharedFolder.isEmpty { return (String(localized: "None"), true) }
        let ok = Options.isReadableFolder(settings.sharedFolder)
        let path = (settings.sharedFolder as NSString).abbreviatingWithTildeInPath
        return (ok ? path : String(localized: "\(path) (not found)"), ok)
    }

    private var mountTextValid: Bool { Options.isValidShareMount(mountText) }

    private func commitMount() {
        if mountTextValid { settings.sharedMount = mountText }
    }

    /// The executor library the next start offers (bundled unless chosen) and whether it loads.
    private var wmtrStatus: (String, Bool) {
        let path = LauncherSettings.Wmtr.path(for: settings.wmtrLibrary)
        let shown = settings.wmtrLibrary.isEmpty
            ? String(localized: "Bundled: \(LauncherSettings.Wmtr.bundledLibrary)")
            : (settings.wmtrLibrary as NSString).abbreviatingWithTildeInPath
        guard let reason = LauncherSettings.Wmtr.localizedUnavailableReason(path) else { return (shown, true) }
        return (String(localized: "\(shown): \(reason); SteamOS gets no wmtr channel."), false)
    }

    var body: some View {
        Form {
            Section {
                Picker(selection: Binding(get: { settings.cpus == 0 },
                                          set: { settings.cpus = $0 ? 0 : min(AdvancedTab.maxCPUs, AdvancedTab.autoCPUs) })) {
                    Text("Automatic (\(AdvancedTab.autoCPUs) for this Mac)").tag(true)
                    Text("Custom").tag(false)
                } label: {
                    Label2(title: "Virtual CPUs", detail: String(localized: "Automatic: one per performance core of this Mac (2 to 8)."),
                           now: false, key: .cpus)
                }
                if settings.cpus > 0 {
                    Stepper(value: intBinding($settings.cpus, 1...AdvancedTab.maxCPUs), in: 1...AdvancedTab.maxCPUs) {
                        HStack {
                            Text("Custom vCPUs")
                            Spacer()
                            Text(verbatim: "\(settings.cpus)").monospacedDigit()
                        }
                    }
                    if let warning = VMSizing.cpuWarning(cpus: settings.cpus, host: AdvancedTab.host) {
                        SizeWarning(text: warning)
                    }
                }
                Picker(selection: Binding(get: { settings.memMiB == 0 },
                                          set: { settings.memMiB = $0 ? 0 : min(AdvancedTab.maxGiB, AdvancedTab.autoGiB) * 1024 })) {
                    Text("Automatic (\(AdvancedTab.autoGiB) GB for this Mac)").tag(true)
                    Text("Custom").tag(false)
                } label: {
                    Label2(title: "Memory", detail: String(localized: "Automatic: half of this Mac's RAM (4 to 16 GB). The Mac's GPU memory comes from the same RAM, so the rest stays with macOS and the games' graphics."),
                           now: false, key: .memMiB)
                }
                Text("GPU budget: \(VMSizing.gpuBudgetMiB(memMiB: settings.memMiB > 0 ? settings.memMiB : AdvancedTab.autoGiB * 1024, host: AdvancedTab.host)) MiB. macOS and driver reserve: \(VMSizing.hostReserveMiB(AdvancedTab.host)) MiB.")
                    .font(.caption).foregroundStyle(.secondary)
                if settings.memMiB > 0 {
                    Stepper(value: Binding(get: { settings.memMiB / 1024 },
                                           set: { settings.memMiB = min(AdvancedTab.maxGiB, max(2, $0)) * 1024 }),
                            in: 2...AdvancedTab.maxGiB) {
                        HStack {
                            Text("Custom memory")
                            Spacer()
                            Text("\(settings.memMiB / 1024) GB").monospacedDigit()
                        }
                    }
                    if let warning = VMSizing.memWarning(memMiB: settings.memMiB, host: AdvancedTab.host) {
                        SizeWarning(text: warning)
                    }
                }
            }
            Section {
                Toggle(isOn: Binding(get: { settings.sshEnabled }, set: { on in
                    settings.sshEnabled = on
                    if on { password.ensure() }
                })) {
                    Label2(title: "Enable SSH", detail: String(localized: "Off: no port on the Mac and sshd masked in SteamOS. Turning it on generates a password for the user steamos (kept on, but unused, when SSH is off)."),
                           now: false, key: .sshEnabled)
                }
                HStack {
                    Label2(title: "SSH port", now: false, key: .sshPort)
                    Spacer()
                    TextField("", value: Binding(get: { settings.sshPort },
                                                 set: { if (1024...65535).contains($0) { settings.sshPort = $0 } }),
                              format: .number.grouping(.never))
                        .frame(width: 70).multilineTextAlignment(.trailing)
                }
                .disabled(!settings.sshEnabled)
                if password.disk == nil {
                    LabeledContent("Login") { Text("no disk image").foregroundStyle(.secondary) }
                } else if let state = password.state {
                    LabeledContent("User") { Text(verbatim: GuestPassword.user).textSelection(.enabled) }
                    LabeledContent("Password") {
                        HStack {
                            Text(verbatim: password.shown ?? "••••••••••••••••••••").font(.body.monospaced()).textSelection(.enabled)
                            Button { password.toggleShown() } label: {
                                Text(verbatim: password.shown == nil ? String(localized: "Show", comment: "Reveal the SSH password") : String(localized: "Hide", comment: "Conceal the SSH password"))
                            }
                            Button("Copy") { password.copy(password: true, port: settings.sshPort) }
                        }
                    }
                    LabeledContent("Command") {
                        HStack {
                            Text(verbatim: "ssh -p \(settings.sshPort) \(GuestPassword.user)@127.0.0.1").font(.callout.monospaced())
                                .textSelection(.enabled)
                            Button("Copy") { password.copy(password: false, port: settings.sshPort) }
                        }
                    }
                    HStack {
                        Text(verbatim: state == .applied ? String(localized: "Password applied in SteamOS") : String(localized: "Password will apply on next start"))
                            .font(.caption).foregroundStyle(state == .applied ? Color.secondary : Color.orange)
                        Spacer()
                        Button("Regenerate Password") { password.regenerate() }
                    }
                } else {
                    HStack {
                        Text("No generated password for this disk (disks built with Docker use steamos).")
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("Generate Password") { password.ensure() }
                    }
                }
                if let error = password.error { Text(verbatim: error).font(.caption).foregroundStyle(.red) }
                Toggle(isOn: $settings.network) {
                    Label2(title: "Network", detail: String(localized: "Off: no virtio-net / gvproxy (offline guest, also no SSH)."),
                           now: false, key: .network)
                }
                Toggle(isOn: $settings.lanRemotePlay) {
                    Label2(title: "LAN Remote Play",
                           detail: String(localized: "Let Steam Link discover this VM on the same subnet. Opens UDP 27031–27036 and TCP 27036–27037 on the Mac. Allow Local Network access; quit Mac Steam if it uses these ports."),
                           now: false, key: .lanRemotePlay)
                }
                .disabled(!settings.network)
            }
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Label2(title: "Disk image", detail: String(localized: "SteamOS raw GPT disk, used in place (never copied). If Steam reports not enough space, Grow Disk… adds room for games without recreating it. Shrink Disk… lowers home capacity when used space fits (one-shot boot to shrink ext4, then GPT/truncate). After uninstalling games, Reclaim Disk Space… can reduce the image's allocated size only on APFS (capacity stays the same). Clones and snapshots may retain space on the Mac. Free space on the Mac does not automatically increase SteamOS's capacity."),
                           now: false, key: .diskImage)
                    HStack {
                        Text(verbatim: diskStatus.0)
                            .font(.callout).foregroundStyle(diskStatus.1 ? Color.secondary : Color.red)
                            .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                        Spacer()
                    }
                    HStack {
                        Spacer()
                        Button("Create New Disk…") { CreateDiskWindowController.show(settings: settings) }
                        Button("Grow Disk…") { growDisk() }.disabled(nextDisk == nil)
                        Button("Shrink Disk…") { shrinkDisk() }.disabled(nextDisk == nil)
                        Button("Use Existing Disk…") { chooseDisk() }
                        Button("Use Default") { settings.diskImage = "" }.disabled(settings.diskImage.isEmpty)
                    }
                    HStack {
                        Spacer()
                        Button("Reclaim Disk Space…") { reclaimDiskSpace() }
                            .disabled(context.compactDisk == nil || context.diskPath == nil || context.diskPath != nextDisk)
                    }
                }
                VStack(alignment: .leading, spacing: 6) {
                    Label2(title: "Shared folder",
                           detail: String(localized: "A Mac folder SteamOS reads and writes in place (virtio-fs, no copy), mounted at the path below on every boot. Games stored there load at the Mac disk's speed. Security: virtio-fs does not confine SteamOS to this folder; with a share set, root in SteamOS can potentially read anything your Mac user can. Share only with a SteamOS you trust."),
                           now: false, key: .sharedFolder)
                    HStack {
                        Text(verbatim: shareStatus.0)
                            .font(.callout).foregroundStyle(shareStatus.1 ? Color.secondary : Color.red)
                            .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                        Spacer()
                        Button("Choose Folder…") { chooseSharedFolder() }
                        Button("None") { settings.sharedFolder = "" }.disabled(settings.sharedFolder.isEmpty)
                    }
                    Toggle(isOn: $settings.sharedLibrary) {
                        Label2(title: "Use as a Steam library",
                               detail: String(localized: "Creates SteamLibrary in the shared folder on the next start and adds it to Steam once per path, so you can remove it later in Steam. Proton requires symbolic link support: APFS is recommended; exFAT is unsupported. Shares without symbolic link support are not registered automatically."),
                               now: false, key: .sharedLibrary)
                    }
                    .disabled(settings.sharedFolder.isEmpty)
                    HStack {
                        Label2(title: "Mount point in SteamOS",
                               detail: String(localized: "A new subdirectory of /home/steamos/ (letters, digits, / _ . -). Saved when you press Return or leave the field."),
                               now: false, key: .sharedMount)
                        Spacer()
                        VStack(alignment: .trailing, spacing: 2) {
                            TextField("", text: $mountText)
                                .font(.body.monospaced()).frame(width: 260).multilineTextAlignment(.trailing)
                                .focused($mountFocused)
                                .onSubmit(commitMount)
                                .onChange(of: mountFocused) { if !mountFocused { commitMount(); mountText = settings.sharedMount } }
                                .onChange(of: settings.sharedMount) { if !mountFocused { mountText = settings.sharedMount } }
                                .onAppear { mountText = settings.sharedMount }
                            if !mountTextValid {
                                Text("Not a valid mount point; not saved").font(.caption).foregroundStyle(.red)
                            }
                        }
                    }
                    .disabled(settings.sharedFolder.isEmpty)
                }
                Picker(selection: $settings.steamClient) {
                    ForEach(LauncherSettings.SteamClient.allCases) { Text(verbatim: SteamClientPicker.itemTitle($0)).tag($0) }
                } label: {
                    Label2(title: "Steam client",
                           detail: settings.steamClient.detail + " " + LauncherSettings.SteamClient.switchNote,
                           now: false, key: .steamClient)
                }
                Picker(selection: $settings.vulkanDriver) {
                    ForEach(LauncherSettings.VulkanDriver.allCases) { d in
                        Text(verbatim: d.title).tag(d)
                            .disabled(d.unavailableReason != nil && d != settings.vulkanDriver)
                    }
                } label: {
                    Label2(title: "Vulkan driver",
                           detail: settings.vulkanDriver.detail + " " + LauncherSettings.VulkanDriver.switchNote
                               + (settings.vulkanDriver.localizedUnavailableReason.map {
                                   " " + String(localized: "Not available here: \($0); MoltenVK is used.") } ?? ""),
                           now: false, key: .vulkanDriver)
                }
            }
            Section {
                Toggle(isOn: $settings.wmtr) {
                    Label2(title: "Allow DXMT (D3D11 on the Mac's Metal)",
                           detail: GameProfile.securityText,
                           now: false, key: .wmtr, experimental: true)
                }
                if settings.wmtr {
                    VStack(alignment: .leading, spacing: 6) {
                        Label2(title: "Executor library",
                               detail: String(localized: "The bundled libwmtr_host.dylib runs DXMT's Metal calls on the Mac. Choose another executor library only if you trust it."),
                               now: false, key: .wmtrLibrary)
                        HStack {
                            Text(verbatim: wmtrStatus.0)
                                .font(.callout).foregroundStyle(wmtrStatus.1 ? Color.secondary : Color.red)
                                .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                            Spacer()
                        }
                        HStack {
                            Spacer()
                            Button("Choose Library…") { chooseWmtrLibrary() }
                            Button("Use Bundled") { settings.wmtrLibrary = "" }.disabled(settings.wmtrLibrary.isEmpty)
                        }
                    }
                }
            }
            Section {
                HStack {
                    Spacer()
                    Button("Reset All Settings…", role: .destructive) { confirmReset = true }
                }
            }
        }
        .onAppear { password.load(disk: nextDisk) }
        .onChange(of: settings.diskImage) { password.load(disk: nextDisk) }
        .confirmationDialog("Reset all FX Steam Launcher settings to their defaults?", isPresented: $confirmReset) {
            Button("Reset", role: .destructive) { settings.resetAll() }
        } message: {
            Text("Per-game mouse settings and the chosen disk image are forgotten too.")
        }
    }

    private func growDisk() {
        guard let path = nextDisk else { return }
        do {
            let table = try GPT.read(path: path)
            guard let home = table.entries.last, home.name == "home" else { throw OptionError("not a SteamOS disk", localized: String(localized: "not a SteamOS disk")) }
            let current = Double(home.sectors * 512) / Double(1 << 30)
            let alert = NSAlert()
            alert.messageText = String(localized: "Grow SteamOS Disk")
            let running = context.diskPath == path && context.restart != nil
            let capacity = String(format: "%.1f", current)
            alert.informativeText = String(localized: "Games currently have \(capacity) GiB. Enter a larger home capacity in GiB (up to 4096). This never shrinks or deletes your disk. APFS / Mac OS Extended use space only as SteamOS writes; exFAT takes the full added size immediately and needs that much free space.")
                + " " + (running ? String(localized: "SteamOS will shut down normally, the image will be enlarged while it is stopped, then restart.")
                   : String(localized: "SteamOS must be stopped. The partition and filesystem grow on its next boot."))
            let field = NSTextField(string: String(min(4096, Int(ceil(current)) + 64)))
            field.frame = NSRect(x: 0, y: 0, width: 180, height: 24)
            alert.accessoryView = field
            alert.addButton(withTitle: running ? String(localized: "Grow and Restart") : String(localized: "Grow Disk"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            guard let size = Int(field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                throw OptionError("enter a whole number of GiB", localized: String(localized: "enter a whole number of GiB"))
            }
            let request = try DiskGrower.request(path: path, homeGiB: size)
            if running, let runDir = Supervisor.runDir {
                try DiskGrower.queue(request, runDir: runDir)
                context.restart?()
            } else {
                try DiskGrower.grow(request)
                let done = NSAlert()
                done.messageText = String(localized: "SteamOS disk enlarged")
                done.informativeText = String(localized: "Start SteamOS to finish growing the home partition and filesystem.")
                done.runModal()
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = String(localized: "SteamOS disk could not be grown")
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }

    private func shrinkDisk() {
        guard let path = nextDisk else { return }
        do {
            let table = try GPT.read(path: path)
            guard let home = table.entries.last, home.name == "home" else { throw OptionError("not a SteamOS disk", localized: String(localized: "not a SteamOS disk")) }
            let current = Double(home.sectors * 512) / Double(1 << 30)
            let alert = NSAlert()
            alert.messageText = String(localized: "Shrink SteamOS Disk")
            let running = context.diskPath == path && context.restart != nil
            let capacity = String(format: "%.1f", current)
            alert.informativeText = String(localized: "Games currently have \(capacity) GiB of capacity. Enter a smaller home size in GiB (at least 8). Shrink refuses when the data already on /home would not fit. This rewrites the disk image; keep a backup if the games matter.")
                + " " + (running
                   ? String(localized: "SteamOS will shut down, run a one-shot boot to shrink the filesystem if needed, then truncate the image and restart.")
                   : String(localized: "SteamOS must be stopped. A one-shot boot shrinks the filesystem when needed, then the image is truncated."))
            let field = NSTextField(string: String(max(8, Int(floor(current)) - 64)))
            field.frame = NSRect(x: 0, y: 0, width: 180, height: 24)
            alert.accessoryView = field
            alert.addButton(withTitle: running ? String(localized: "Shrink and Restart") : String(localized: "Shrink Disk"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            guard let size = Int(field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                throw OptionError("enter a whole number of GiB", localized: String(localized: "enter a whole number of GiB"))
            }
            let request = try DiskShrinker.request(path: path, homeGiB: size)
            if running, let runDir = Supervisor.runDir {
                // The running VM holds the disk, whether or not the ext4 already fits: only the request
                // is queued; the launcher writes the journal once the VM has stopped (as Grow does).
                try DiskShrinker.queue(request, runDir: runDir)
                context.restart?()
                return
            }
            switch try DiskShrinker.apply(request) {
            case .completed:
                let done = NSAlert()
                done.messageText = String(localized: "SteamOS disk shrunk")
                done.informativeText = String(localized: "Home capacity is now \(size) GiB.")
                done.runModal()
            case .guestPass, .idle:
                let next = NSAlert()
                next.messageText = String(localized: "Shrink boot queued")
                next.informativeText = String(localized: "Start SteamOS. It will shrink the filesystem in a one-shot boot and power off, then the launcher finishes the partition table. If anything interrupts it, the next start continues.")
                next.runModal()
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = String(localized: "SteamOS disk could not be shrunk")
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }

    private func reclaimDiskSpace() {
        guard let compact = context.compactDisk, let path = context.diskPath, path == nextDisk else { return }
        let parent = NSApp.keyWindow
        if let error = DiskCompact.filesystemError(path) {
            let alert = NSAlert()
            alert.messageText = String(localized: "Could not reclaim disk space")
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: String(localized: "OK"))
            DiskCompactAlert.present(alert, for: parent)
            return
        }
        let before = DiskCompact.allocatedBytes(path).map(DiskCompact.gb) ?? "?"
        let confirm = NSAlert()
        confirm.messageText = String(localized: "Reclaim Disk Space")
        confirm.informativeText = String(localized: "Trim free blocks inside SteamOS to reduce the sparse disk image's allocated size. Games and saves are not deleted. Capacity stays the same. This works only when the image is on APFS; clones and snapshots may retain space on the Mac. Currently \(before) allocated. This can take several minutes.")
        confirm.addButton(withTitle: String(localized: "Reclaim"))
        confirm.addButton(withTitle: String(localized: "Cancel"))
        DiskCompactAlert.present(confirm, for: parent) { response in
            guard response == .alertFirstButtonReturn else { return }
            let waiting = NSAlert()
            waiting.messageText = String(localized: "Reclaiming disk space…")
            waiting.informativeText = String(localized: "SteamOS is trimming free blocks. Keep SteamOS running until this finishes.")
            if let parent {
                // Non-blocking: the sheet stays until the guest replies (or times out).
                waiting.beginSheetModal(for: parent) { _ in }
            }
            compact.request(path: path) { result in
                if let parent {
                    let sheet = waiting.window
                    parent.endSheet(sheet)
                    sheet.orderOut(nil)
                }
                DiskCompactAlert.present(DiskCompactAlert.result(result), for: parent)
            }
        }
    }

    private func chooseDisk() {
        let panel = NSOpenPanel()
        AppBundle.configureDiskPanel(panel)
        if !settings.diskImage.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: (settings.diskImage as NSString).deletingLastPathComponent)
        }
        if panel.runModal() == .OK, let url = panel.url, AppBundle.acceptDiskSelection(url.path) {
            settings.diskImage = url.path
        }
    }

    private func chooseSharedFolder() {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Choose a folder to share with SteamOS")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if !settings.sharedFolder.isEmpty { panel.directoryURL = URL(fileURLWithPath: settings.sharedFolder) }
        if panel.runModal() == .OK, let url = panel.url { settings.sharedFolder = url.path }
    }

    private func chooseWmtrLibrary() {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Choose a wmtr executor library")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if !settings.wmtrLibrary.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: (settings.wmtrLibrary as NSString).deletingLastPathComponent)
        }
        if panel.runModal() == .OK, let url = panel.url { settings.wmtrLibrary = url.path }
    }
}

/// Advanced tab: an inline warning under a custom VM size.
struct SizeWarning: View {
    let text: String
    var body: some View {
        Label { Text(verbatim: text) } icon: { Image(systemName: "exclamationmark.triangle") }
            .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
    }
}

/// System Settings › Privacy & Security › Input Monitoring (Sequoia URL first, older fallback).
 func openInputMonitoringSettings() {
    let candidates = [
        "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_ListenEvent",
        "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent",
    ]
    for s in candidates {
        if let url = URL(string: s), NSWorkspace.shared.open(url) { return }
    }
}

/// Settings > Advanced view of the next-start disk's generated SSH password (GuestPassword).
/// The plaintext is read from the Keychain only for Show/Copy.
final class GuestPasswordModel: ObservableObject {
    @Published private(set) var disk: String?
    @Published private(set) var state: GuestPassword.State?
    @Published private(set) var shown: String?
    @Published private(set) var error: String?

    func load(disk path: String?) {
        disk = path.flatMap { GuestPassword.identity(ofDisk: $0) }
        shown = nil
        error = nil
        refresh()
    }

    private func refresh() { state = disk.flatMap { GuestPassword.state(disk: $0) } }

    /// SSH switched on: a disk without a generated password gets one.
    func ensure() {
        guard let disk, GuestPassword.state(disk: disk) == nil else { return }
        regenerate()
    }

    func regenerate() {
        guard let disk else { return }
        do {
            let pw = try GuestPassword.generate(disk: disk)
            if shown != nil { shown = pw }
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
        refresh()
    }

    func toggleShown() {
        if shown != nil { shown = nil; return }
        guard let disk else { return }
        shown = GuestPassword.password(disk: disk)
        if shown == nil { error = String(localized: "The password could not be read from the Keychain.") }
    }

    func copy(password: Bool, port: Int) {
        let text: String?
        if password { text = disk.flatMap { GuestPassword.password(disk: $0) } }
        else { text = "ssh -p \(port) \(GuestPassword.user)@127.0.0.1" }
        guard let text else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
