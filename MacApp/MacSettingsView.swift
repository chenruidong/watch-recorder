import SwiftUI
import AppKit

struct SyncServerStatusView: View {
    @ObservedObject var store: ConversationLibraryStore

    var body: some View {
        List {
            Section("Receiver Status") {
                LabeledContent("Status") {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(store.serverRunning ? Color.green : Color.red)
                            .frame(width: 8, height: 8)
                        Text(store.serverRunning ? "Listening on local Wi-Fi" : "Stopped")
                    }
                }
                LabeledContent("Bonjour Name") {
                    Text(LocalSyncServer.localMDNSHostname())
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                }
                LabeledContent("Port") {
                    Text("\(store.serverPort == 0 ? store.settings.serverPort : store.serverPort)")
                        .font(.system(.body, design: .monospaced))
                }
                let ips = LocalSyncServer.localIPv4Addresses()
                if !ips.isEmpty {
                    LabeledContent("LAN IP(s)") {
                        Text(ips.joined(separator: ", "))
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                    }
                }
                if let err = store.serverError {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            Section("Pairing Token") {
                HStack {
                    Text(store.settings.pairingToken)
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                    Spacer()
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(store.settings.pairingToken, forType: .string)
                    }
                }
                Button("Regenerate Token") {
                    store.regeneratePairingToken()
                }
                .foregroundStyle(.orange)
            }

            Section("Recent Activity") {
                if store.syncLog.isEmpty {
                    Text("Waiting for Apple Watch to charge and sync on local Wi-Fi.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(store.syncLog) { item in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.message)
                                .font(.caption)
                            Text(item.timestamp, style: .time)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .navigationTitle("Local Wi-Fi Receiver")
    }
}

struct SyncPairingGuideView: View {
    @ObservedObject var store: ConversationLibraryStore

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Label("Zero-Cloud Nighttime Sync", systemImage: "bolt.horizontal.circle.fill")
                    .font(.title2.bold())

                Text("Keep WatchRecorder open on your Mac (or launch it at login). When you place your Apple Watch on its charger at night on the same Wi-Fi network:")
                    .foregroundStyle(.secondary)

                VStack(alignment: .leading, spacing: 10) {
                    stepRow(1, "Open the WatchRecorder companion app on iPhone (once) to discover this Mac via Bonjour (\(LocalSyncServer.localMDNSHostname())) and paste the Pairing Token.")
                    stepRow(2, "Tap \"Push to Watch\" in the iPhone app to transfer your local Mac address, token, and battery settings over local Bluetooth.")
                    stepRow(3, "During the day, Apple Watch monitors with minimal battery (16 kHz mono, 256 ms IO buffer, no HKWorkoutSession) and saves ONLY clear conversations locally.")
                    stepRow(4, "At night on the charger, Apple Watch connects directly to this Mac over local Wi-Fi, uploads each audio chunk with SHA-256 verification, and deletes its copy only after Mac confirms receipt.")
                    stepRow(5, "Your Mac immediately transcribes each conversation locally using Apple's on-device Neural Engine and organizes them into your Review Queue.")
                }

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    Label("Local Storage Path (Excluded from Cloud Backups)", systemImage: "lock.shield.fill")
                        .font(.headline)
                        .foregroundStyle(.green)
                    Text(store.rootDirectory.path)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                    Button("Reveal Archive Folder in Finder") {
                        NSWorkspace.shared.open(store.rootDirectory)
                    }
                }
            }
            .padding(24)
        }
    }

    private func stepRow(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(number)")
                .font(.caption.bold())
                .frame(width: 22, height: 22)
                .background(Color.accentColor.opacity(0.18))
                .clipShape(Circle())
            Text(text)
                .font(.body)
        }
    }
}

struct MacSettingsView: View {
    @ObservedObject var store: ConversationLibraryStore
    @State private var downloadingLocale: String?
    @State private var downloadMessage: String?

    var body: some View {
        Form {
            Section("Local Transcription Model") {
                Picker("Engine", selection: $store.settings.transcription.engine) {
                    ForEach(LocalTranscriptionEngineKind.allCases) { kind in
                        Text(kind.displayName).tag(kind)
                    }
                }

                if store.settings.transcription.engine == .whisperLocal {
                    Picker("Language", selection: $store.settings.transcription.languageMode) {
                        ForEach(TranscriptionLanguageMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }

                    let installed = LocalWhisperDiscovery.installedModels()
                    if !installed.isEmpty {
                        Picker("Discovered Models", selection: $store.settings.transcription.cliModelPath) {
                            ForEach(installed, id: \.path) { url in
                                Text(url.lastPathComponent).tag(url.path)
                            }
                        }
                    }
                    TextField("Local GGML Model Path", text: $store.settings.transcription.cliModelPath)
                        .font(.system(.caption, design: .monospaced))

                    TextField("whisper-cli Binary", text: $store.settings.transcription.cliBinaryPath)
                        .font(.system(.caption, design: .monospaced))

                    let ready = FileManager.default.isExecutableFile(atPath: store.settings.transcription.cliBinaryPath)
                        && FileManager.default.fileExists(atPath: store.settings.transcription.cliModelPath)
                    Label(
                        ready
                            ? "Ready · Local whisper.cpp on Apple Silicon Metal (100% offline)"
                            : "Binary or model file missing — check paths above or switch to Apple On-Device",
                        systemImage: ready ? "checkmark.seal.fill" : "exclamationmark.triangle"
                    )
                    .font(.caption)
                    .foregroundStyle(ready ? .green : .orange)
                } else {
                    Picker("Language", selection: $store.settings.transcription.localeIdentifier) {
                        ForEach(localeChoices, id: \.self) { id in
                            let installed = store.installedLocales.contains(id)
                            Text("\(Locale.current.localizedString(forIdentifier: id) ?? id) (\(id))\(installed ? " · Installed" : "")")
                                .tag(id)
                        }
                    }

                    HStack {
                        Button("Install Selected On-Device Model") {
                            let target = store.settings.transcription.localeIdentifier
                            downloadingLocale = target
                            downloadMessage = "Downloading Apple on-device model for \(target)…"
                            Task {
                                do {
                                    try await store.downloadLocale(target)
                                    downloadMessage = "Installed local model for \(target)."
                                } catch {
                                    downloadMessage = "Download failed: \(error.localizedDescription)"
                                }
                                downloadingLocale = nil
                            }
                        }
                        .disabled(downloadingLocale != nil)

                        if let msg = downloadMessage {
                            Text(msg)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            Section("Conversation Organization & Review") {
                Stepper("Merge clips within \(store.settings.mergeGapMinutes) minutes",
                        value: $store.settings.mergeGapMinutes,
                        in: 1...30)
                Toggle("Auto-advance to next unreviewed conversation after Keep/Delete",
                       isOn: $store.settings.autoAdvanceOnReview)
            }

            Section("Local Sync Server") {
                HStack {
                    Text("Port")
                    Spacer()
                    TextField("8787", value: $store.settings.serverPort, format: .number)
                        .frame(width: 90)
                    Button("Restart Server") {
                        store.startSyncServer()
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 540, height: 420)
        .padding()
    }

    private var localeChoices: [String] {
        var choices = Set(store.supportedLocales)
        choices.formUnion(["en_US", "zh_CN", "zh_HK", "zh_TW", "ja_JP", "ko_KR"])
        return choices.sorted()
    }
}
