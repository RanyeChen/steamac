import AppKit
import Combine
import CoreAudio
import GameController
import SwiftUI
// MARK: - shared bits

struct SettingsTabRoot: View {
    let tab: SettingsWindowController.Tab
    @EnvironmentObject var settings: LauncherSettings

    var body: some View {
        VStack(spacing: 0) {
            Group {
                switch tab {
                case .general: GeneralTab()
                case .display: DisplayTab()
                case .mouse: MouseTab()
                case .controller: ControllerTab()
                case .sound: SoundTab()
                case .streaming: StreamingTab()
                case .games: GamesTab()
                case .shaders: ShadersTab()
                case .advanced: AdvancedTab()
                }
            }
            .formStyle(.grouped)
            RestartBar()
        }
        .frame(width: SettingsWindowController.width, height: tab.height)
    }
}

/// "applies now" / "applies on next start" + the command-line override note.
struct Applies: View {
    let now: Bool
    var key: LauncherSettings.Key? = nil
    @EnvironmentObject var settings: LauncherSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(verbatim: now ? String(localized: "applies now") : String(localized: "applies on next start"))
                .font(.caption)
                .foregroundStyle(now ? Color.secondary : Color.orange.opacity(0.9))
            if let key, let flag = settings.overrides[key] {
                Text("overridden by command line (\(flag))")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }
}

/// A labelled row: title, optional explanation, the "applies" tag.
struct Label2: View {
    let title: LocalizedStringResource
    var detail: String? = nil
    let now: Bool
    var key: LauncherSettings.Key? = nil
    /// Unfinished feature: an "Experimental" badge next to the title.
    var experimental = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(title)
                if experimental { ExperimentalBadge() }
            }
            if let detail { Text(verbatim: detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            Applies(now: now, key: key)
        }
    }
}

/// Marks a setting whose feature is not finished (may not work, may stop the VM).
struct ExperimentalBadge: View {
    var body: some View {
        Text("Experimental", comment: "Badge next to a setting whose feature is not finished")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.orange)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .overlay(Capsule().strokeBorder(Color.orange.opacity(0.7)))
    }
}

struct StreamingTab: View {
    @EnvironmentObject var context: SettingsContext

    var body: some View {
        if let host = context.streamHost {
            StreamingHostForm(host: host)
        } else {
            Form {
                Section {
                    Text("Moonlight streaming is available while SteamOS is running in a window. It is unavailable in headless mode or without a running VM.")
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}

struct StreamingHostForm: View {
    @ObservedObject var host: GameStreamHost
    @EnvironmentObject var settings: LauncherSettings
    @State private var revokeClient: StreamClient?

    private var status: String {
        switch host.status {
        case .off: return String(localized: "Off")
        case .listening: return String(localized: "Listening as \(StreamPairingPrompt.hostName)")
        case .failed(let reason): return String(localized: "Failed: \(reason)")
        case .streaming(let session):
            let codec = session.codec == .h264 ? "H.264" : "HEVC"
            return String(localized: "Streaming to \(session.clientName) at \(session.width)×\(session.height)@\(session.fps) \(codec)")
        }
    }

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $settings.streamingHost) {
                    Label2(title: "Enable Moonlight streaming",
                           detail: String(localized: "Stream SteamOS and its games directly from this Mac. Off by default; only enabled hosts listen on the network."),
                           now: true)
                }
                LabeledContent("Status") { Text(verbatim: status).textSelection(.enabled) }
                if case .streaming = host.status {
                    Button("End stream") { host.endSession() }
                }
            }
            Section("Pair a device") {
                Text("Open Moonlight on your device and select this Mac. Enter the four-digit PIN Moonlight shows in the pairing window on this Mac, then choose SteamOS.")
                Text("Allow Local Network access when macOS asks. Streaming stops while SteamOS is suspended or asleep and can be started again after it resumes.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Paired clients") {
                if host.clients.isEmpty {
                    Text("No paired clients").foregroundStyle(.secondary)
                }
                ForEach(host.clients) { client in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(verbatim: client.name)
                            Text("Paired \(client.pairedAt.formatted(date: .abbreviated, time: .shortened))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Revoke", role: .destructive) { revokeClient = client }
                    }
                }
            }
        }
        .confirmationDialog("Revoke this client's access?", isPresented: Binding(
            get: { revokeClient != nil }, set: { if !$0 { revokeClient = nil } }
        ), titleVisibility: .visible) {
            Button("Revoke", role: .destructive) {
                if let client = revokeClient { host.revoke(fingerprint: client.fingerprint) }
                revokeClient = nil
            }
            Button("Cancel", role: .cancel) { revokeClient = nil }
        } message: {
            Text("The device must pair again to connect. Its current stream will end.")
        }
    }
}

/// Kept with the Settings views so the launcher's string extraction includes the pairing UI.
struct StreamPairingView: View {
    let request: StreamPairingRequest
    @State private var pin = ""
    @FocusState private var pinFocused: Bool

    private var validPIN: Bool { pin.utf8.count == 4 && pin.utf8.allSatisfy { (48...57).contains($0) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Pair Moonlight").font(.headline)
            Text("Enter the four-digit PIN shown by Moonlight on \(request.clientName).")
            TextField("PIN", text: $pin)
                .textFieldStyle(.roundedBorder)
                .focused($pinFocused)
                .onChange(of: pin) { _, value in
                    pin = String(value.filter { $0.isASCII && $0.isNumber }.prefix(4))
                }
                .onSubmit { if validPIN { request.submit(pin: pin) } }
            HStack {
                Spacer()
                Button("Cancel") { request.cancel() }.keyboardShortcut(.cancelAction)
                Button("Pair") { request.submit(pin: pin) }
                    .keyboardShortcut(.defaultAction).disabled(!validPIN)
            }
        }
        .padding(24)
        .frame(width: 360)
        .onAppear { pinFocused = true }
    }
}

struct RestartBar: View {
    @EnvironmentObject var settings: LauncherSettings
    @EnvironmentObject var context: SettingsContext

    var body: some View {
        if settings.restartPending || context.restartRequested {
            HStack(spacing: 10) {
                Image(systemName: "arrow.clockwise.circle.fill").foregroundStyle(.orange).font(.title2)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: context.restartRequested ? String(localized: "Restarting the VM…") : String(localized: "Some changes apply on the next start."))
                        .font(.callout.weight(.medium))
                    Text(verbatim: context.restart == nil ? String(localized: "No VM is running in this window.")
                         : String(localized: "SteamOS shuts down cleanly and boots again with the new settings."))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Restart VM to apply") {
                    context.restartRequested = true
                    context.restart?()
                }
                .disabled(context.restart == nil || context.restartRequested)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            .background(.bar)
        }
    }
}

func intBinding(_ b: Binding<Int>, _ range: ClosedRange<Int>) -> Binding<Int> {
    Binding(get: { b.wrappedValue }, set: { b.wrappedValue = min(range.upperBound, max(range.lowerBound, $0)) })
}
