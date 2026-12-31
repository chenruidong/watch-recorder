import SwiftUI

enum CompanionTab: Hashable {
    case transcripts
    case setup
}

struct CompanionContentView: View {
    @ObservedObject var model: CompanionSyncModel
    @State private var selectedTab: CompanionTab

    init(model: CompanionSyncModel) {
        self.model = model
        _selectedTab = State(initialValue: model.settings.isSyncConfigured ? .transcripts : .setup)
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            TranscriptsListView(model: model) {
                selectedTab = .setup
            }
            .tabItem {
                Label("Transcripts", systemImage: "text.bubble")
            }
            .badge(model.unreviewedCount)
            .tag(CompanionTab.transcripts)

            NavigationStack {
                Form {
                    privacySection
                    watchStatusSection
                    macPairingSection
                    watchRecorderTuningSection
                    relaySection
                }
                .navigationTitle("Setup & Relay")
            }
            .tabItem {
                Label("Setup", systemImage: "applewatch.radiowaves.left.and.right")
            }
            .badge(model.relayQueueCount)
            .tag(CompanionTab.setup)
        }
    }

    private var privacySection: some View {
        Section {
            HStack(spacing: 12) {
                Image(systemName: "lock.shield.fill")
                    .font(.title2)
                    .foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 2) {
                    Text("100% Local · Zero Cloud Upload")
                        .font(.headline)
                    Text("Watch records only clear conversations and transfers them in the background to iPhone for instant tinyasr triage. iPhone uploads to your Mac over local Wi-Fi or Tailscale whenever charging or on demand.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)
        }
    }

    private var watchStatusSection: some View {
        Section {
            LabeledContent("Paired") {
                Image(systemName: model.watchPaired ? "checkmark.circle.fill" : "xmark.circle")
                    .foregroundStyle(model.watchPaired ? .green : .secondary)
            }
            LabeledContent("Watch App Installed") {
                Image(systemName: model.watchAppInstalled ? "checkmark.circle.fill" : "exclamationmark.circle")
                    .foregroundStyle(model.watchAppInstalled ? .green : .orange)
            }
            LabeledContent("Connection") {
                Text(model.watchReachable ? "Live reachable" : "Low-power background")
                    .foregroundStyle(.secondary)
            }

            if let status = model.watchStatus {
                LabeledContent("Recorder State") {
                    Text(status.mode.headline)
                        .fontWeight(.medium)
                        .foregroundStyle(watchModeColor(status.mode))
                }
                LabeledContent("Queued on Watch") {
                    Text("\(status.pendingSegmentCount) clip\(status.pendingSegmentCount == 1 ? "" : "s") (\(DurationFormatting.bytes(status.pendingBytes)))")
                        .foregroundStyle(.secondary)
                }
                if status.segmentsRecordedToday > 0 {
                    LabeledContent("Captured Today") {
                        Text("\(status.segmentsRecordedToday) clip\(status.segmentsRecordedToday == 1 ? "" : "s") · \(DurationFormatting.short(status.speechSecondsCapturedToday))")
                            .foregroundStyle(.secondary)
                    }
                }
                if let battery = status.batteryPercent {
                    LabeledContent("Watch Battery") {
                        Text(status.isCharging ? "\(battery)% (Charging)" : "\(battery)%")
                            .foregroundStyle(status.isCharging ? .green : .secondary)
                    }
                }
                if !status.syncStatusMessage.isEmpty {
                    LabeledContent("Watch Sync") {
                        Text(status.syncStatusMessage)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.trailing)
                    }
                }
                LabeledContent("Last Updated") {
                    Text("\(status.updatedAt, style: .relative) ago")
                        .foregroundStyle(.secondary)
                }
            }

            if model.watchPaired {
                let isMonitoring = (model.watchStatus?.mode.isMonitoring == true)
                Button {
                    model.toggleWatchMonitoring()
                } label: {
                    HStack {
                        Label(
                            isMonitoring ? "Stop Watch Recording Mode" : "Start Watch Recording Mode",
                            systemImage: isMonitoring ? "stop.circle.fill" : "mic.circle.fill"
                        )
                        .foregroundStyle(isMonitoring ? .red : .teal)
                        if model.isTogglingWatchMonitoring {
                            Spacer()
                            ProgressView()
                        }
                    }
                }
                .disabled(model.isTogglingWatchMonitoring)
            }

            if let notice = model.watchControlNotice {
                Text(notice)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            if let status = model.watchStatus, status.pendingSegmentCount > 0 {
                Button {
                    model.requestWatchSync(to: .mac)
                } label: {
                    HStack {
                        Label("Transfer Watch → iPhone → Mac (\(status.pendingSegmentCount))", systemImage: "laptopcomputer.and.arrow.down")
                        if model.isRequestingWatchSync {
                            Spacer()
                            ProgressView()
                        }
                    }
                }
                .disabled(model.isRequestingWatchSync)

                Button {
                    model.requestWatchSync(to: .phone)
                } label: {
                    Label("Sync Watch → iPhone (tinyasr)", systemImage: "iphone.and.arrow.forward")
                }
                .disabled(model.isRequestingWatchSync)
            }

            if model.watchReachable {
                Button {
                    model.requestWatchStatus(force: true)
                } label: {
                    HStack {
                        Text("Check Watch Status Now")
                        if model.isCheckingWatchStatus {
                            Spacer()
                            ProgressView()
                        }
                    }
                }
                .disabled(model.isCheckingWatchStatus)
            }
        } header: {
            Text("Apple Watch")
        } footer: {
            Text("Watch mirrors status to iPhone via low-power Bluetooth updates only on state changes, charging, and syncs (throttled to preserve battery).")
        }
    }

    private func watchModeColor(_ mode: WatchRecorderMode) -> Color {
        switch mode {
        case .idle: return .secondary
        case .listening: return .teal
        case .recordingConversation: return .red
        case .interrupted: return .orange
        case .pausedLowBattery: return .yellow
        case .error: return .red
        }
    }

    private var macPairingSection: some View {
        Section("Local Mac Receiver") {
            if !model.discoveredMacs.isEmpty {
                ForEach(model.discoveredMacs) { mac in
                    Button {
                        model.selectDiscoveredMac(mac)
                    } label: {
                        HStack {
                            VStack(alignment: .leading) {
                                Text(mac.name)
                                    .foregroundStyle(.primary)
                                Text("\(mac.host):\(mac.port)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if model.settings.macHost == mac.host && model.settings.macPort == mac.port {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.blue)
                            }
                        }
                    }
                }
            } else {
                Label("Searching local Wi-Fi for WatchRecorderMac…", systemImage: "bonjour")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            TextField("Mac local host (e.g. my-mac.local)", text: $model.settings.macHost)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)

            HStack {
                Text("Port")
                Spacer()
                TextField("8787", value: $model.settings.macPort, format: .number)
                    .multilineTextAlignment(.trailing)
                    .keyboardType(.numberPad)
                    .frame(width: 90)
            }

            TextField("Pairing token (from Mac app)", text: $model.settings.pairingToken)
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
                .font(.system(.body, design: .monospaced))

            if !model.settings.macHost.isEmpty && !LocalNetworkPolicy.isLocalOnlyHost(model.settings.macHost) {
                Label("Non-local host blocked for privacy. Use .local, LAN IP, or .ts.net.", systemImage: "hand.raised.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                Button("Test Local Mac") {
                    Task { await model.testMacConnection() }
                }
                .disabled(model.isTestingConnection || model.settings.macHost.isEmpty)

                Spacer()

                Button("Push to Watch") {
                    model.pushSettingsToWatch()
                }
                .buttonStyle(.borderedProminent)
            }

            if let connectionStatus = model.connectionStatus {
                Text(connectionStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var watchRecorderTuningSection: some View {
        Section("Watch Battery & Voice Filter") {
            Picker("Battery Profile", selection: $model.settings.powerProfile) {
                ForEach(PowerProfile.allCases) { profile in
                    Text("\(profile.displayName) (~\(Int(profile.approxMBPerHour.rounded())) MB/hr)")
                        .tag(profile)
                }
            }

            Picker("Conversation Filter", selection: $model.settings.vadSensitivity) {
                ForEach(VADSensitivity.allCases) { sens in
                    Text(sens.displayName).tag(sens)
                }
            }

            Text(model.settings.vadSensitivity.summary)
                .font(.caption)
                .foregroundStyle(.secondary)

            Toggle("Auto-send to Mac when Watch or iPhone charges", isOn: $model.settings.autoSyncWhileCharging)

            Text("Apple Watch always transfers clips in the background to iPhone. iPhone transcribes locally with tinyasr and uploads to your Mac over local Wi-Fi or Tailscale whenever either device is charging or when you tap Send to Mac.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Stepper("Pause below \(model.settings.autoPauseBelowBatteryPercent)% battery",
                    value: $model.settings.autoPauseBelowBatteryPercent,
                    in: 5...40,
                    step: 5)

            Button("Apply Settings to Watch") {
                model.pushSettingsToWatch()
            }
        }
    }

    private var relaySection: some View {
        Section("On-iPhone Triage & Mac Queue") {
            LabeledContent("On-iPhone tinyasr") {
                Text(OnDeviceTinyASRService.isAvailable ? "Bundled (Offline EN/ZH)" : "Not bundled")
                    .foregroundStyle(OnDeviceTinyASRService.isAvailable ? .green : .secondary)
            }
            LabeledContent("On iPhone (Unreviewed)") {
                Text("\(model.phoneUnreviewedCount) conversation\(model.phoneUnreviewedCount == 1 ? "" : "s")")
            }
            LabeledContent("Queued for Mac") {
                Text("\(model.relayQueueCount) clip\(model.relayQueueCount == 1 ? "" : "s") (\(DurationFormatting.bytes(model.relayQueueBytes)))")
            }
            LabeledContent("iPhone Power") {
                Text(model.isPhoneCharging ? "Charging (Auto-sync active)" : "On Battery")
                    .foregroundStyle(model.isPhoneCharging ? .green : .secondary)
            }
            if model.phonePendingTranscriptionCount > 0 {
                Button("Transcribe Pending on iPhone Now (\(model.phonePendingTranscriptionCount))") {
                    Task { await model.transcribePendingPhoneConversations(isBackground: false) }
                }
                .disabled(model.isTranscribingOnPhone)
            }
            if model.phoneUnuploadedConversationsCount > 0 {
                Button("Send All to Mac Now (\(model.phoneUnuploadedConversationsCount))") {
                    Task { await model.uploadAllPhoneConversationsToMac() }
                }
                .disabled(model.isRelaying)
            }
            Text(model.statusBanner)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
