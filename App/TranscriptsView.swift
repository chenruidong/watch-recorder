import SwiftUI

enum CompanionTranscriptFilter: String, CaseIterable, Identifiable {
    case needsReview
    case kept
    case all

    var id: String { rawValue }

    var label: String {
        switch self {
        case .needsReview: return "Needs Review"
        case .kept: return "Kept"
        case .all: return "All"
        }
    }
}

enum TranscriptSource: Equatable {
    case phone
    case mac
}

private struct PendingDeleteTarget: Identifiable {
    let source: TranscriptSource
    let conversation: ConversationRecord
    var id: UUID { conversation.id }
}

struct TranscriptsListView: View {
    @ObservedObject var model: CompanionSyncModel
    @StateObject private var player = CompanionAudioPlayer()
    let onOpenSetup: () -> Void

    @State private var filter: CompanionTranscriptFilter = .needsReview
    @State private var searchText: String = ""
    @State private var pendingDelete: PendingDeleteTarget?

    private var filteredPhoneConversations: [ConversationRecord] {
        let base: [ConversationRecord]
        switch filter {
        case .needsReview:
            base = model.phoneConversations.filter { $0.reviewStatus == .unreviewed }
        case .kept:
            base = model.phoneConversations.filter { $0.reviewStatus == .kept }
        case .all:
            base = model.phoneConversations
        }
        return base
            .filter { ConversationOrganizer.matchesSearch($0, query: searchText) }
            .sorted { $0.startedAt > $1.startedAt }
    }

    private var filteredConversations: [ConversationRecord] {
        let visible = model.visibleMacConversations
        let base: [ConversationRecord]
        switch filter {
        case .needsReview:
            base = visible.filter { $0.reviewStatus == .unreviewed }
        case .kept:
            base = visible.filter { $0.reviewStatus == .kept }
        case .all:
            base = visible
        }
        return base.filter { ConversationOrganizer.matchesSearch($0, query: searchText) }
    }

    private var groupedDays: [(day: Date, items: [ConversationRecord])] {
        let cal = Calendar.current
        let grouped = Dictionary(grouping: filteredConversations) { conv in
            cal.startOfDay(for: conv.startedAt)
        }
        return grouped.keys.sorted(by: >).map { day in
            (day: day, items: (grouped[day] ?? []).sorted { $0.startedAt > $1.startedAt })
        }
    }

    var body: some View {
        NavigationStack {
            listContent
            .navigationTitle("Transcripts")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task {
                            model.updatePhoneChargingState(autoTrigger: false)
                            model.requestWatchStatus(force: true)
                            if model.phonePendingTranscriptionCount > 0 {
                                await model.transcribePendingPhoneConversations(isBackground: false)
                            }
                            if model.shouldAutoUploadAllToMac && !model.phoneConversations.isEmpty {
                                await model.uploadPhoneConversationsToMac(includeUnreviewed: true)
                            } else if model.phoneKeptWaitingCount > 0 {
                                await model.uploadKeptPhoneConversationsToMac()
                            }
                            if model.settings.isSyncConfigured {
                                await model.refreshConversations()
                            }
                        }
                    } label: {
                        if model.isLoadingLibrary || model.isTranscribingOnPhone || model.isRelaying {
                            ProgressView()
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .disabled(model.isLoadingLibrary && model.isTranscribingOnPhone)
                    .accessibilityLabel("Refresh transcripts")
                }
            }
            .confirmationDialog(
                "Permanently delete this recording?",
                isPresented: Binding(
                    get: { pendingDelete != nil },
                    set: { if !$0 { pendingDelete = nil } }
                ),
                titleVisibility: .visible
            ) {
                if let target = pendingDelete {
                    Button(
                        target.source == .phone
                            ? "Delete Permanently on iPhone"
                            : "Delete Transcript & Audio on Mac",
                        role: .destructive
                    ) {
                        if player.activeConversationID == target.conversation.id {
                            player.stop()
                        }
                        pendingDelete = nil
                        switch target.source {
                        case .phone:
                            model.deletePhoneConversation(id: target.conversation.id)
                        case .mac:
                            Task { await model.deleteConversation(id: target.conversation.id) }
                        }
                    }
                }
                Button("Cancel", role: .cancel) {
                    pendingDelete = nil
                }
            } message: {
                if let target = pendingDelete {
                    let c = target.conversation
                    if target.source == .phone {
                        if model.isUploadedToMac(c) || model.matchingMacConversation(for: c) != nil {
                            Text("This permanently deletes \"\(c.title)\" (\(DurationFormatting.bytes(c.totalAudioBytes))) from your iPhone, cancels its Mac transcription job, and deletes it from your Mac.")
                        } else {
                            Text("This permanently deletes \"\(c.title)\" and its \(c.segments.count) audio file(s) (\(DurationFormatting.bytes(c.totalAudioBytes))) from your iPhone. It will not be sent to your Mac.")
                        }
                    } else {
                        Text("This permanently deletes \"\(c.title)\" and its \(c.segments.count) audio file(s) (\(DurationFormatting.bytes(c.totalAudioBytes))) from your Mac (and cancels transcription if running).")
                    }
                }
            }
        }
    }

    private var listContent: some View {
        List {
            Section {
                WatchStatusMirrorRow(model: model)
            }

            Section {
                Picker("Filter", selection: $filter) {
                    Text("Review (\(model.unreviewedCount))").tag(CompanionTranscriptFilter.needsReview)
                    Text("Kept (\(model.keptCount))").tag(CompanionTranscriptFilter.kept)
                    Text("All (\(model.totalConversationsCount))").tag(CompanionTranscriptFilter.all)
                }
                .pickerStyle(.segmented)
                .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                .listRowBackground(Color.clear)
            }

            if !filteredPhoneConversations.isEmpty {
                Section {
                    ForEach(filteredPhoneConversations) { conversation in
                        NavigationLink {
                            TranscriptDetailView(
                                conversationID: conversation.id,
                                source: .phone,
                                model: model,
                                player: player
                            )
                        } label: {
                            CompanionConversationRow(
                                conversation: conversation,
                                source: .phone,
                                progress: model.phoneTranscriptionProgress[conversation.id],
                                isUploadedToMac: model.isUploadedToMac(conversation),
                                matchingMacConversation: model.matchingMacConversation(for: conversation)
                            )
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                pendingDelete = PendingDeleteTarget(source: .phone, conversation: conversation)
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                        .swipeActions(edge: .leading, allowsFullSwipe: true) {
                            if conversation.reviewStatus == .unreviewed && model.hasUnuploadedSegments(conversation) {
                                Button {
                                    Task { await model.keepPhoneConversationForMac(id: conversation.id) }
                                } label: {
                                    Label("Send to Mac", systemImage: "laptopcomputer.and.arrow.down")
                                }
                                .tint(.green)
                            }
                        }
                    }
                } header: {
                    HStack {
                        Text("On iPhone · Local Triage")
                        Spacer()
                        if model.isRelaying {
                            HStack(spacing: 4) {
                                ProgressView()
                                    .controlSize(.mini)
                                Text("Sending to Mac…")
                                    .font(.caption2)
                                    .textCase(nil)
                            }
                        } else if model.settings.isSyncConfigured && model.phoneUnuploadedConversationsCount > 0 {
                            Button {
                                Task { await model.uploadAllPhoneConversationsToMac() }
                            } label: {
                                Label("Send All to Mac", systemImage: "laptopcomputer.and.arrow.down")
                                    .font(.caption.weight(.medium))
                                    .textCase(nil)
                            }
                        } else if model.isTranscribingOnPhone {
                            ProgressView()
                                .controlSize(.mini)
                        }
                    }
                } footer: {
                    Text("iPhone always transcribes with tinyasr right away while Mac transcribes with Whisper in parallel. Deleting here also cancels and deletes the Mac copy.")
                }
            }

            if let error = model.libraryError {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.subheadline)
                            .foregroundStyle(.orange)
                        HStack {
                            Button("Retry") {
                                Task { await model.refreshConversations() }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Button("Open Setup") {
                                onOpenSetup()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }

            if !model.settings.isSyncConfigured && filteredPhoneConversations.isEmpty {
                Section {
                    ContentUnavailableView {
                        Label("Connect to Your Mac", systemImage: "laptopcomputer.and.iphone")
                    } description: {
                        Text("Clips synced from Apple Watch will appear above with instant on-iPhone transcripts. Configure your Mac in Setup to send Kept recordings for Whisper transcription and browse your Mac archive.")
                    } actions: {
                        Button("Open Setup") {
                            onOpenSetup()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .listRowBackground(Color.clear)
                }
            } else if groupedDays.isEmpty && filteredPhoneConversations.isEmpty {
                Section {
                    if model.isLoadingLibrary && model.conversations.isEmpty {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text("Loading transcripts from Mac…")
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 24)
                    } else {
                        ContentUnavailableView(
                            emptyTitle,
                            systemImage: filter == .needsReview ? "checkmark.seal" : "waveform",
                            description: Text(emptyDescription)
                        )
                        .listRowBackground(Color.clear)
                    }
                }
            } else {
                ForEach(groupedDays, id: \.day) { group in
                    Section("\(Self.dayHeader(group.day)) · Mac") {
                        ForEach(group.items) { conversation in
                            NavigationLink {
                                TranscriptDetailView(
                                    conversationID: conversation.id,
                                    source: .mac,
                                    model: model,
                                    player: player
                                )
                            } label: {
                                CompanionConversationRow(
                                    conversation: conversation,
                                    source: .mac,
                                    progress: nil,
                                    isUploadedToMac: true,
                                    matchingMacConversation: nil
                                )
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) {
                                    pendingDelete = PendingDeleteTarget(source: .mac, conversation: conversation)
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                            .swipeActions(edge: .leading, allowsFullSwipe: true) {
                                if conversation.reviewStatus == .unreviewed {
                                    Button {
                                        Task { await model.setReviewStatus(id: conversation.id, status: .kept) }
                                    } label: {
                                        Label("Keep", systemImage: "checkmark.circle")
                                    }
                                    .tint(.green)
                                } else {
                                    Button {
                                        Task { await model.setReviewStatus(id: conversation.id, status: .unreviewed) }
                                    } label: {
                                        Label("Review", systemImage: "tray.and.arrow.down")
                                    }
                                    .tint(.orange)
                                }
                            }
                        }
                    }
                }
            }

            if let macName = model.connectedMacName {
                Section {
                    HStack(spacing: 8) {
                        Image(systemName: "lock.shield.fill")
                            .foregroundStyle(.green)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(macName) · \(DurationFormatting.bytes(model.totalMacAudioBytes)) on Mac")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if let synced = model.lastLibrarySyncAt {
                                Text("Updated \(synced.formatted(date: .omitted, time: .shortened)) · Local Wi-Fi / Tailscale")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .searchable(text: $searchText, prompt: "Search transcripts & marks")
        .refreshable {
            model.updatePhoneChargingState(autoTrigger: false)
            model.requestWatchStatus(force: true)
            if model.phonePendingTranscriptionCount > 0 {
                await model.transcribePendingPhoneConversations(isBackground: false)
            }
            if model.shouldAutoUploadAllToMac && !model.phoneConversations.isEmpty {
                await model.uploadPhoneConversationsToMac(includeUnreviewed: true)
            } else if model.phoneKeptWaitingCount > 0 {
                await model.uploadKeptPhoneConversationsToMac()
            }
            await model.refreshConversations()
        }
        .task {
            if model.phonePendingTranscriptionCount > 0 {
                await model.transcribePendingPhoneConversations(isBackground: false)
            }
            if model.conversations.isEmpty && model.settings.isSyncConfigured {
                await model.refreshConversations()
            }
        }
    }

    private var emptyTitle: String {
        if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "No Matching Transcripts"
        }
        switch filter {
        case .needsReview: return "Inbox Clear"
        case .kept: return "No Kept Conversations"
        case .all: return "No Recordings Yet"
        }
    }

    private var emptyDescription: String {
        if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Try a different keyword or switch filters."
        }
        switch filter {
        case .needsReview:
            return "All synced recordings on your Mac have been reviewed. Pull down to refresh after your Watch syncs."
        case .kept:
            return "Conversations you mark as Kept on iPhone or Mac will appear here."
        case .all:
            return "Record on Apple Watch and sync to your Mac to read transcripts here."
        }
    }

    private static func dayHeader(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) { return "Today" }
        if Calendar.current.isDateInYesterday(date) { return "Yesterday" }
        let fmt = DateFormatter()
        fmt.dateStyle = .full
        fmt.timeStyle = .none
        return fmt.string(from: date)
    }
}

private struct WatchStatusMirrorRow: View {
    @ObservedObject var model: CompanionSyncModel
    @State private var isPressing: Bool = false

    private var isMonitoring: Bool {
        model.watchStatus?.mode.isMonitoring == true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                HStack(spacing: 12) {
                    ZStack {
                        Circle()
                            .fill(statusColor.opacity(isPressing ? 0.30 : 0.16))
                            .frame(width: 38, height: 38)
                            .overlay(
                                Circle()
                                    .stroke(statusColor.opacity(isPressing ? 0.9 : 0), lineWidth: 2)
                            )
                        if model.isTogglingWatchMonitoring {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: statusIcon)
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(statusColor)
                        }
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(model.isTogglingWatchMonitoring
                                 ? (isMonitoring ? "Stopping Watch…" : "Starting Watch…")
                                 : headline)
                                .font(.subheadline.weight(.semibold))
                            if let status = model.watchStatus, status.isCharging {
                                Image(systemName: "bolt.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.green)
                            }
                        }

                        Text(primaryDetail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)

                        HStack(spacing: 8) {
                            if let status = model.watchStatus {
                                if let battery = status.batteryPercent {
                                    Label("\(battery)%", systemImage: status.isCharging ? "battery.100.bolt" : "battery.75")
                                }
                                Text("Updated \(status.updatedAt, style: .relative) ago")
                            }
                            if model.watchPaired {
                                Text(isMonitoring ? "· Hold to stop" : "· Hold to start")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    }

                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
                .scaleEffect(isPressing ? 0.97 : 1.0)
                .animation(.easeInOut(duration: 0.15), value: isPressing)
                .onLongPressGesture(minimumDuration: 0.6, maximumDistance: 20, perform: {
                    guard model.watchPaired, !model.isTogglingWatchMonitoring else { return }
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    model.toggleWatchMonitoring()
                }, onPressingChanged: { pressing in
                    isPressing = pressing && model.watchPaired && !model.isTogglingWatchMonitoring
                })
                .accessibilityHint(isMonitoring ? "Long press to stop Apple Watch recording mode" : "Long press to start Apple Watch recording mode")

                if let status = model.watchStatus, status.pendingSegmentCount > 0 {
                    Menu {
                        Button {
                            model.requestWatchSync(to: .mac)
                        } label: {
                            Label("Transfer All → Mac (via iPhone)", systemImage: "laptopcomputer.and.arrow.down")
                        }
                        Button {
                            model.requestWatchSync(to: .phone)
                        } label: {
                            Label("Sync Watch → iPhone (tinyasr)", systemImage: "iphone.and.arrow.forward")
                        }
                    } label: {
                        if model.isRequestingWatchSync || status.isSyncing {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Text("Sync")
                                .font(.caption.weight(.semibold))
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(model.isRequestingWatchSync || status.isSyncing)
                } else if model.watchReachable {
                    Button {
                        model.requestWatchStatus(force: true)
                    } label: {
                        if model.isCheckingWatchStatus {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "applewatch.radiowaves.left.and.right")
                                .font(.subheadline)
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(model.isCheckingWatchStatus)
                    .accessibilityLabel("Check Apple Watch status now")
                } else if model.watchStatus != nil {
                    Text("Low-power")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }

            if let notice = model.watchControlNotice {
                Label(notice, systemImage: "info.circle")
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .padding(.top, 2)
            }
        }
        .padding(.vertical, 2)
    }

    private var headline: String {
        guard let status = model.watchStatus else {
            return model.watchPaired ? "Watch Status Pending" : "Apple Watch Not Paired"
        }
        return status.mode.headline
    }

    private var primaryDetail: String {
        guard let status = model.watchStatus else {
            return "Open WatchRecorder on Apple Watch once to begin low-power status mirroring."
        }
        var parts: [String] = []
        if status.mode == .error, let err = status.errorMessage, !err.isEmpty {
            parts.append(err)
        } else if status.isSyncing {
            parts.append(status.syncStatusMessage)
        } else if status.pendingSegmentCount > 0 {
            let clipWord = status.pendingSegmentCount == 1 ? "clip" : "clips"
            parts.append("\(status.pendingSegmentCount) \(clipWord) on Watch (\(DurationFormatting.bytes(status.pendingBytes))) → iPhone")
        } else if status.mode == .idle {
            parts.append("Not recording · 0 clips queued")
        } else if status.segmentsRecordedToday > 0 {
            parts.append("Today: \(DurationFormatting.short(status.speechSecondsCapturedToday)) · 0 queued")
        } else {
            parts.append("0 clips queued on Watch")
        }
        return parts.joined(separator: " · ")
    }

    private var statusColor: Color {
        guard let status = model.watchStatus else { return .secondary }
        switch status.mode {
        case .idle: return .gray
        case .listening: return .teal
        case .recordingConversation: return .red
        case .interrupted: return .orange
        case .pausedLowBattery: return .yellow
        case .error: return .red
        }
    }

    private var statusIcon: String {
        guard let status = model.watchStatus else { return "applewatch" }
        switch status.mode {
        case .idle: return "mic.slash"
        case .listening: return "ear"
        case .recordingConversation: return "waveform"
        case .interrupted: return "pause.circle"
        case .pausedLowBattery: return "battery.25"
        case .error: return "exclamationmark.triangle"
        }
    }
}

private struct CompanionConversationRow: View {
    let conversation: ConversationRecord
    let source: TranscriptSource
    let progress: PhoneTranscriptionProgress?
    let isUploadedToMac: Bool
    let matchingMacConversation: ConversationRecord?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(conversation.title)
                    .font(.headline)
                    .lineLimit(1)
                Spacer()
                Text(Self.timeRange(conversation.startedAt, conversation.endedAt))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Text(conversation.snippet)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(2)

            HStack(spacing: 10) {
                Label(DurationFormatting.short(conversation.totalAudioDuration), systemImage: "waveform")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Text(DurationFormatting.bytes(conversation.totalAudioBytes))
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if conversation.segments.count > 1 {
                    Text("\(conversation.segments.count) clips")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if !conversation.allMarks.isEmpty {
                    Label("\(conversation.allMarks.count)", systemImage: "bookmark.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                Spacer()

                statusBadge
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var statusBadge: some View {
        switch conversation.transcriptionState {
        case .pending:
            Text(source == .phone ? "Tap to transcribe" : "Queued")
                .font(.caption2.weight(.medium))
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Color.purple.opacity(0.15))
                .foregroundStyle(.purple)
                .clipShape(Capsule())
        case .transcribing:
            HStack(spacing: 4) {
                ProgressView()
                    .controlSize(.mini)
                if source == .phone, let progress, progress.totalSegments > 1 {
                    let clipNum = min(progress.totalSegments, progress.completedSegments + 1)
                    let pct = Int((progress.overallFraction * 100).rounded())
                    Text("Clip \(clipNum)/\(progress.totalSegments) · \(pct)%")
                        .font(.caption2.monospacedDigit())
                } else if source == .phone, let progress {
                    let pct = Int((progress.overallFraction * 100).rounded())
                    Text("tinyasr \(pct)%")
                        .font(.caption2.monospacedDigit())
                } else if source == .mac && conversation.segments.count > 1 {
                    Text("Mac \(conversation.transcribedSegmentIDs.count)/\(conversation.segments.count)")
                        .font(.caption2.monospacedDigit())
                } else {
                    Text(source == .phone ? "tinyasr…" : "Transcribing")
                        .font(.caption2)
                }
            }
            .foregroundStyle(.blue)
        case .failed:
            Text("Retry")
                .font(.caption2.weight(.medium))
                .foregroundStyle(.red)
        case .completed:
            if source == .phone {
                if let macConv = matchingMacConversation {
                    switch macConv.transcriptionState {
                    case .transcribing:
                        HStack(spacing: 4) {
                            ProgressView()
                                .controlSize(.mini)
                            if macConv.segments.count > 1 {
                                Text("Mac \(macConv.transcribedSegmentIDs.count)/\(macConv.segments.count)")
                                    .font(.caption2.monospacedDigit())
                            } else {
                                Text("Mac Whisper…")
                                    .font(.caption2)
                            }
                        }
                        .foregroundStyle(.teal)
                    case .pending:
                        Label("Mac queued", systemImage: "laptopcomputer")
                            .font(.caption2)
                            .foregroundStyle(.teal)
                    case .completed:
                        Label("On Mac", systemImage: "checkmark.circle")
                            .font(.caption2)
                            .foregroundStyle(.green)
                    case .failed:
                        Text("On iPhone")
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.indigo.opacity(0.15))
                            .foregroundStyle(.indigo)
                            .clipShape(Capsule())
                    }
                } else if isUploadedToMac {
                    Label("Sent to Mac", systemImage: "laptopcomputer")
                        .font(.caption2)
                        .foregroundStyle(.teal)
                } else if conversation.reviewStatus == .kept {
                    Label("Queued for Mac", systemImage: "laptopcomputer.and.arrow.down")
                        .font(.caption2)
                        .foregroundStyle(.teal)
                } else {
                    Text("On iPhone")
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.indigo.opacity(0.15))
                        .foregroundStyle(.indigo)
                        .clipShape(Capsule())
                }
            } else if conversation.reviewStatus == .kept {
                Label("Kept", systemImage: "checkmark.circle.fill")
                    .font(.caption2)
                    .foregroundStyle(.green)
            } else {
                Text("Review")
                    .font(.caption2.weight(.medium))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.accentColor.opacity(0.15))
                    .clipShape(Capsule())
            }
        }
    }

    private static func timeRange(_ start: Date, _ end: Date) -> String {
        let fmt = DateFormatter()
        fmt.timeStyle = .short
        fmt.dateStyle = .none
        return "\(fmt.string(from: start))–\(fmt.string(from: end))"
    }
}

struct TranscriptDetailView: View {
    let conversationID: UUID
    let source: TranscriptSource
    @ObservedObject var model: CompanionSyncModel
    @ObservedObject var player: CompanionAudioPlayer
    @Environment(\.dismiss) private var dismiss

    @State private var confirmDelete: Bool = false
    @State private var isDeleting: Bool = false

    private var conversation: ConversationRecord? {
        switch source {
        case .phone:
            return model.phoneConversations.first(where: { $0.id == conversationID })
        case .mac:
            return model.conversations.first(where: { $0.id == conversationID })
        }
    }

    private var isMutating: Bool {
        isDeleting || model.mutatingConversationIDs.contains(conversationID)
    }

    var body: some View {
        Group {
            if let conversation {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if source == .mac, let error = model.libraryError {
                            Label(error, systemImage: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(.orange)
                                .padding(10)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.orange.opacity(0.12))
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                        }

                        headerSection(conversation)
                        audioPlayerCard(conversation)

                        if !conversation.allMarks.isEmpty {
                            marksSection(conversation)
                        }

                        transcriptSection(conversation)

                        if !conversation.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            notesSection(conversation)
                        }
                    }
                    .padding()
                }
                .safeAreaInset(edge: .bottom) {
                    reviewActionBar(conversation)
                }
                .toolbar {
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        ShareLink(item: conversation.exportMarkdown()) {
                            Image(systemName: "square.and.arrow.up")
                        }
                        if source == .phone {
                            Menu {
                                ForEach(PhoneTranscriptionLanguageOverride.allCases) { mode in
                                    Button("Re-transcribe: \(mode.displayName)") {
                                        Task {
                                            await model.transcribePhoneConversation(
                                                id: conversationID,
                                                languageOverride: mode,
                                                isBackground: false,
                                                forceRestart: true
                                            )
                                        }
                                    }
                                }
                            } label: {
                                Image(systemName: "waveform.badge.magnifyingglass")
                            }
                        } else {
                            Button {
                                Task { await model.refreshConversation(id: conversationID) }
                            } label: {
                                Image(systemName: "arrow.clockwise")
                            }
                        }
                    }
                }
                .onAppear {
                    player.prepare(conversation: conversation) { segmentID in
                        switch source {
                        case .phone:
                            return try model.localAudioData(for: segmentID)
                        case .mac:
                            return try await model.fetchSegmentAudio(segmentID: segmentID)
                        }
                    }
                    // Prioritize this conversation immediately when opened if not finished yet.
                    if source == .phone, !conversation.transcriptionState.isFinished {
                        model.prioritizePhoneConversation(id: conversationID, isBackground: false)
                    }
                }
                .confirmationDialog(
                    "Permanently delete this recording?",
                    isPresented: $confirmDelete,
                    titleVisibility: .visible
                ) {
                    Button(
                        source == .phone
                            ? "Delete Permanently on iPhone"
                            : "Delete Transcript & Audio on Mac",
                        role: .destructive
                    ) {
                        performDelete()
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    if source == .phone {
                        if model.isUploadedToMac(conversation) || model.matchingMacConversation(for: conversation) != nil {
                            Text("This permanently deletes the transcript and all \(conversation.segments.count) audio file(s) (\(DurationFormatting.bytes(conversation.totalAudioBytes))) from your iPhone, cancels its Mac transcription job, and deletes it from your Mac.")
                        } else {
                            Text("This permanently deletes the transcript and all \(conversation.segments.count) audio file(s) (\(DurationFormatting.bytes(conversation.totalAudioBytes))) from your iPhone. It will never be sent to your Mac.")
                        }
                    } else {
                        Text("This permanently deletes the transcript and all \(conversation.segments.count) audio file(s) (\(DurationFormatting.bytes(conversation.totalAudioBytes))) from your Mac (and cancels transcription if running).")
                    }
                }
            } else {
                ContentUnavailableView(
                    source == .phone ? "Moved or Deleted" : "Recording Deleted",
                    systemImage: source == .phone ? "checkmark.circle" : "trash",
                    description: Text(
                        source == .phone
                            ? "This recording was either sent to your Mac for Whisper transcription or deleted."
                            : "This conversation is no longer on your Mac."
                    )
                )
            }
        }
        .navigationTitle(source == .phone ? "iPhone Triage" : "Conversation")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear {
            if player.activeConversationID == conversationID {
                player.stop()
            }
        }
    }

    private func headerSection(_ conversation: ConversationRecord) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(conversation.title)
                .font(.title2.bold())
                .textSelection(.enabled)

            VStack(alignment: .leading, spacing: 4) {
                Label(Self.fullDateRange(conversation.startedAt, conversation.endedAt), systemImage: "clock")
                HStack(spacing: 14) {
                    Label(DurationFormatting.short(conversation.totalAudioDuration), systemImage: "waveform")
                    Label(DurationFormatting.bytes(conversation.totalAudioBytes), systemImage: "internaldrive")
                }
                Label("Local (\(conversation.languageIdentifier))", systemImage: "lock.shield")
                    .foregroundStyle(.green)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    private func audioPlayerCard(_ conversation: ConversationRecord) -> some View {
        VStack(spacing: 10) {
            HStack(spacing: 14) {
                Button {
                    player.togglePlayPause()
                } label: {
                    if player.isLoading {
                        ProgressView()
                            .frame(width: 34, height: 34)
                    } else {
                        Image(systemName: player.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                            .font(.system(size: 34))
                    }
                }
                .disabled(player.isLoading || conversation.segments.isEmpty)

                Button {
                    player.skip(by: -10)
                } label: {
                    Image(systemName: "gobackward.10")
                        .font(.title3)
                }
                .disabled(player.isLoading)

                Button {
                    player.skip(by: 10)
                } label: {
                    Image(systemName: "goforward.10")
                        .font(.title3)
                }
                .disabled(player.isLoading)

                Spacer()

                if conversation.segments.count > 1 {
                    Text("Clip \(player.activeSegmentIndex + 1)/\(conversation.segments.count)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Menu {
                    ForEach([Float(1.0), 1.25, 1.5, 2.0], id: \.self) { rate in
                        Button {
                            player.playbackRate = rate
                        } label: {
                            HStack {
                                Text(Self.rateLabel(rate))
                                if player.playbackRate == rate {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    Text(Self.rateLabel(player.playbackRate))
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.secondary.opacity(0.15))
                        .clipShape(Capsule())
                }
            }

            HStack(spacing: 8) {
                Text(DurationFormatting.clock(player.currentTime))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 44, alignment: .trailing)

                Slider(
                    value: Binding(
                        get: { player.currentTime },
                        set: { player.seek(to: $0) }
                    ),
                    in: 0...max(player.duration, 0.1)
                )

                Text(DurationFormatting.clock(player.duration))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 44, alignment: .leading)
            }

            if let error = player.errorMessage {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(12)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private func marksSection(_ conversation: ConversationRecord) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Watch Marks")
                .font(.headline)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(conversation.allMarks, id: \.mark.id) { item in
                        Button {
                            player.jumpTo(
                                segmentID: item.segment.id,
                                offsetSeconds: item.mark.offsetSeconds,
                                autoPlay: true
                            )
                        } label: {
                            Label(
                                "\(DurationFormatting.clock(item.mark.offsetSeconds)) · \(item.mark.label)",
                                systemImage: "bookmark.fill"
                            )
                            .font(.caption)
                        }
                        .buttonStyle(.bordered)
                        .tint(.orange)
                    }
                }
            }
        }
    }

    private func transcriptSection(_ conversation: ConversationRecord) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Transcript")
                    .font(.headline)
                Spacer()
                Text(conversation.transcriptionState.label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            switch conversation.transcriptionState {
            case .pending:
                VStack(alignment: .leading, spacing: 10) {
                    let doneClips = conversation.segments.count - conversation.pendingSegmentsForTranscription.count
                    HStack(spacing: 10) {
                        ProgressView()
                        if source == .phone && doneClips > 0 && conversation.segments.count > 1 {
                            Text("Queued · \(doneClips)/\(conversation.segments.count) clips already transcribed…")
                                .foregroundStyle(.secondary)
                        } else {
                            Text(source == .phone ? "Queued for on-iPhone tinyasr…" : "Queued for local transcription on Mac…")
                                .foregroundStyle(.secondary)
                        }
                    }
                    if source == .phone {
                        Button {
                            model.prioritizePhoneConversation(id: conversationID, isBackground: false)
                        } label: {
                            Label("Transcribe Now on iPhone", systemImage: "waveform")
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .padding(.vertical, 12)

                if !conversation.utterances.isEmpty {
                    utteranceList(conversation)
                }

            case .transcribing:
                VStack(alignment: .leading, spacing: 8) {
                    let progress = source == .phone ? model.phoneTranscriptionProgress[conversation.id] : nil
                    HStack(spacing: 10) {
                        ProgressView()
                        if let progress {
                            let clipNum = min(progress.totalSegments, progress.completedSegments + 1)
                            let pct = Int((progress.overallFraction * 100).rounded())
                            if progress.totalSegments > 1 {
                                Text("Transcribing clip \(clipNum) of \(progress.totalSegments) (\(pct)%)…")
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            } else {
                                Text("Transcribing locally on iPhone (\(pct)%)…")
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                        } else if source == .mac && conversation.segments.count > 1 {
                            Text("Transcribing locally on Mac — \(conversation.transcribedSegmentIDs.count)/\(conversation.segments.count) clips saved…")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        } else {
                            Text(source == .phone ? "Transcribing locally on iPhone (tinyasr)…" : "Transcribing locally on Mac…")
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let progress {
                        ProgressView(value: progress.overallFraction)
                            .tint(.accentColor)
                    }
                }
                .padding(.vertical, 8)

                if !conversation.utterances.isEmpty {
                    utteranceList(conversation)
                }

            case .failed(let message):
                VStack(alignment: .leading, spacing: 8) {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .font(.subheadline)
                        .foregroundStyle(.red)
                    if source == .phone {
                        Button("Retry on iPhone") {
                            Task {
                                await model.transcribePhoneConversation(
                                    id: conversationID,
                                    isBackground: false,
                                    forceRestart: true
                                )
                            }
                        }
                        .buttonStyle(.bordered)
                    }
                }

            case .completed:
                if conversation.utterances.isEmpty {
                    Text("No clear speech words were recognized in this recording.")
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 8)
                } else {
                    utteranceList(conversation)
                }
            }
        }
    }

    private func utteranceList(_ conversation: ConversationRecord) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(conversation.utterances.sorted { $0.absoluteStart < $1.absoluteStart }) { utterance in
                HStack(alignment: .top, spacing: 10) {
                    Button {
                        player.jumpTo(
                            segmentID: utterance.segmentID,
                            offsetSeconds: utterance.startOffsetSeconds,
                            autoPlay: true
                        )
                    } label: {
                        Text(Self.clockFormatter.string(from: utterance.absoluteStart))
                            .font(.caption.monospacedDigit())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(Color.accentColor.opacity(0.14))
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                    }
                    .buttonStyle(.plain)

                    Text(utterance.text)
                        .font(.body)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(10)
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    private func notesSection(_ conversation: ConversationRecord) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Notes")
                .font(.headline)
            Text(conversation.notes)
                .font(.body)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 10))
        }
    }

    private func reviewActionBar(_ conversation: ConversationRecord) -> some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 12) {
                if source == .phone {
                    if model.isUploadedToMac(conversation) {
                        let macConv = model.matchingMacConversation(for: conversation)
                        let label: String = {
                            if let macConv, case .transcribing = macConv.transcriptionState, macConv.segments.count > 1 {
                                return "Mac Whisper \(macConv.transcribedSegmentIDs.count)/\(macConv.segments.count)"
                            }
                            if let macConv, case .transcribing = macConv.transcriptionState {
                                return "Mac Whisper Running…"
                            }
                            return "On Mac · Queued"
                        }()
                        Button {
                            Task { await model.refreshConversations() }
                        } label: {
                            Label(label, systemImage: "laptopcomputer")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .tint(.teal)
                        .disabled(isMutating || model.isLoadingLibrary)
                    } else if conversation.reviewStatus == .unreviewed {
                        Button {
                            Task {
                                await model.keepPhoneConversationForMac(id: conversation.id)
                            }
                        } label: {
                            Label("Send to Mac", systemImage: "laptopcomputer.and.arrow.down")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.green)
                        .disabled(isMutating || model.isRelaying)
                    } else {
                        Button {
                            Task { await model.uploadKeptPhoneConversationsToMac() }
                        } label: {
                            Label(model.isRelaying ? "Sending to Mac…" : "Queued · Send to Mac", systemImage: "arrow.up.circle")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .tint(.teal)
                        .disabled(isMutating || model.isRelaying)
                    }
                } else if conversation.reviewStatus == .unreviewed {
                    Button {
                        Task { await model.setReviewStatus(id: conversation.id, status: .kept) }
                    } label: {
                        Label("Keep", systemImage: "checkmark.circle.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                    .disabled(isMutating)
                } else {
                    Button {
                        Task { await model.setReviewStatus(id: conversation.id, status: .unreviewed) }
                    } label: {
                        Label("Kept · Unreview", systemImage: "checkmark.seal.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .tint(.green)
                    .disabled(isMutating)
                }

                Button(role: .destructive) {
                    confirmDelete = true
                } label: {
                    if isDeleting {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                    } else {
                        Label("Delete", systemImage: "trash")
                            .frame(maxWidth: .infinity)
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(isMutating)
            }
            .padding(.horizontal)
            .padding(.vertical, 10)
            .background(.bar)
        }
    }

    private func performDelete() {
        isDeleting = true
        player.stop()
        if source == .phone {
            model.deletePhoneConversation(id: conversationID)
            isDeleting = false
            dismiss()
            return
        }
        Task {
            let deleted = await model.deleteConversation(id: conversationID)
            isDeleting = false
            if deleted {
                dismiss()
            }
        }
    }

    private static func rateLabel(_ rate: Float) -> String {
        if rate == 1.0 { return "1×" }
        if rate == 2.0 { return "2×" }
        return String(format: "%.2g×", rate)
    }

    private static func fullDateRange(_ start: Date, _ end: Date) -> String {
        let dateFmt = DateFormatter()
        dateFmt.dateStyle = .medium
        dateFmt.timeStyle = .short
        let endFmt = DateFormatter()
        endFmt.dateStyle = .none
        endFmt.timeStyle = .short
        return "\(dateFmt.string(from: start)) – \(endFmt.string(from: end))"
    }

    private static let clockFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()
}
