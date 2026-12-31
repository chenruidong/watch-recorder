import SwiftUI
import WatchKit

struct WatchContentView: View {
    @ObservedObject var recorder: WatchAudioRecorder
    @ObservedObject var syncCoordinator: WatchSyncCoordinator
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced

    var body: some View {
        TabView {
            monitorPage
            syncPage
            powerSettingsPage
        }
        .tabViewStyle(.verticalPage)
        .background(Color.black)
    }

    // MARK: - Page 1: Minimal OLED Monitor / Record

    private var monitorPage: some View {
        VStack(spacing: 10) {
            Spacer(minLength: 4)

            ZStack {
                Circle()
                    .stroke(ringColor.opacity(isLuminanceReduced ? 0.35 : 0.85), lineWidth: 5)
                    .frame(width: 96, height: 96)

                Image(systemName: iconName)
                    .font(.system(size: 32, weight: .medium))
                    .foregroundStyle(ringColor)
            }
            .contentShape(Circle())
            .onTapGesture {
                if recorder.state.isActive {
                    recorder.addMark()
                } else {
                    recorder.startMonitoring()
                }
            }
            .onLongPressGesture(minimumDuration: 1.0) {
                if recorder.state.isActive {
                    WKInterfaceDevice.current().play(.stop)
                    recorder.stopMonitoring(reason: .manualStop)
                }
            }

            Text(primaryHeadline)
                .font(.headline)
                .foregroundStyle(.white)
                .lineLimit(1)

            Text(secondaryHint)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineLimit(2)

            if !isLuminanceReduced {
                HStack(spacing: 10) {
                    Label("\(recorder.pendingSegmentCount)", systemImage: "tray.full")
                    Label(DurationFormatting.short(recorder.speechSecondsCapturedToday), systemImage: "waveform")
                    if recorder.state.isActive {
                        Text("\(Int(recorder.currentLevelDb.rounded()))dB")
                            .monospacedDigit()
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }

            Spacer(minLength: 2)
        }
        .padding(.horizontal, 8)
    }

    // MARK: - Page 2: Nighttime Local Sync

    private var syncPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Image(systemName: syncCoordinator.isCharging ? "bolt.fill" : "wifi")
                        .foregroundStyle(syncCoordinator.isCharging ? .green : .blue)
                    Text("Local Mac Sync")
                        .font(.headline)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text("\(recorder.pendingSegmentCount) clip\(recorder.pendingSegmentCount == 1 ? "" : "s") on Watch")
                        .font(.subheadline)
                    Text(DurationFormatting.bytes(recorder.pendingBytes))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Text(syncCoordinator.syncStatusMessage)
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                Button {
                    Task {
                        let dest: WatchSyncDestination = syncCoordinator.isCharging ? .macFirst : .phoneOnly
                        await syncCoordinator.syncNow(destination: dest, triggeredByCharger: false)
                    }
                } label: {
                    if syncCoordinator.isSyncing {
                        ProgressView()
                    } else if syncCoordinator.isCharging {
                        Label("Sync to Mac", systemImage: "laptopcomputer.and.arrow.down")
                    } else if syncCoordinator.inFlightRelayCount > 0 {
                        Label("Reset iPhone Sync", systemImage: "arrow.clockwise")
                    } else {
                        Label("Sync to iPhone", systemImage: "iphone.and.arrow.forward")
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(syncCoordinator.isCharging ? .green : (syncCoordinator.inFlightRelayCount > 0 ? .orange : .blue))
                .disabled(syncCoordinator.isSyncing || recorder.pendingSegmentCount == 0)

                if !syncCoordinator.isCharging && recorder.pendingSegmentCount > 0 {
                    Button {
                        Task { await syncCoordinator.syncNow(destination: .macFirst, triggeredByCharger: false) }
                    } label: {
                        Label("Sync to Mac", systemImage: "wifi")
                    }
                    .buttonStyle(.bordered)
                    .disabled(syncCoordinator.isSyncing)
                }

                if let lastSync = syncCoordinator.lastSyncDate {
                    Text("Last sync \(lastSync, style: .relative) ago")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Divider()

                Label("100% Local · No Cloud", systemImage: "lock.shield")
                    .font(.caption2)
                    .foregroundStyle(.green)
            }
            .padding(.horizontal, 6)
        }
    }

    // MARK: - Page 3: Battery & VAD Tuning

    private var powerSettingsPage: some View {
        List {
            Section("Battery Mode") {
                Picker("Power", selection: $recorder.settings.powerProfile) {
                    ForEach(PowerProfile.allCases) { profile in
                        Text(profile.displayName).tag(profile)
                    }
                }
                Toggle("Auto-sync on charger", isOn: $recorder.settings.autoSyncWhileCharging)
            }

            Section("Conversation Filter") {
                Picker("Sensitivity", selection: $recorder.settings.vadSensitivity) {
                    ForEach(VADSensitivity.allCases) { level in
                        Text(level.shortLabel).tag(level)
                    }
                }
            }
        }
    }

    // MARK: - Display Helpers

    private var ringColor: Color {
        switch recorder.state {
        case .idle: return .gray
        case .listening: return .teal
        case .recordingConversation: return .red
        case .interrupted: return .orange
        case .pausedLowBattery: return .yellow
        case .error: return .red
        }
    }

    private var iconName: String {
        switch recorder.state {
        case .idle: return "mic"
        case .listening: return "ear"
        case .recordingConversation: return "waveform"
        case .interrupted: return "pause.circle"
        case .pausedLowBattery: return "battery.25"
        case .error: return "exclamationmark.triangle"
        }
    }

    private var primaryHeadline: String {
        switch recorder.state {
        case .idle: return "Tap to Monitor"
        case .listening: return "Listening"
        case .recordingConversation: return "Recording Speech"
        case .interrupted: return "Interrupted"
        case .pausedLowBattery: return "Low Battery"
        case .error: return "Error"
        }
    }

    private var secondaryHint: String {
        switch recorder.state {
        case .idle:
            return "Saves only clear speech"
        case .listening:
            return "Silence skipped · Hold to stop"
        case .recordingConversation:
            return recorder.activeMarksCount > 0
                ? "Tap to mark (\(recorder.activeMarksCount)) · Hold to stop"
                : "Tap to mark · Hold to stop"
        case .interrupted:
            return "Will resume automatically"
        case .pausedLowBattery:
            return "Charge to resume & sync"
        case .error(let msg):
            return msg
        }
    }
}
