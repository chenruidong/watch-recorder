import SwiftUI
import UniformTypeIdentifiers
import AppKit

enum MacSidebarSection: Hashable {
    case needsReview
    case kept
    case all
    case syncServer
}

@main
struct WatchRecorderMacApp: App {
    @StateObject private var store = ConversationLibraryStore()

    var body: some Scene {
        WindowGroup("WatchRecorder") {
            MacContentView(store: store)
                .frame(minWidth: 960, minHeight: 620)
        }
        .commands {
            CommandGroup(replacing: .newItem) {}
        }

        Settings {
            MacSettingsView(store: store)
        }
    }
}

struct MacContentView: View {
    @ObservedObject var store: ConversationLibraryStore
    @StateObject private var player = ConversationAudioPlayer()

    @State private var sidebarSection: MacSidebarSection = .needsReview
    @State private var selectedConversationID: UUID?
    @State private var searchText: String = ""
    @State private var showingImporter: Bool = false
    @State private var showingSettings: Bool = false
    @State private var importError: String?

    private var filteredConversations: [ConversationRecord] {
        let base: [ConversationRecord]
        switch sidebarSection {
        case .needsReview:
            base = store.conversations.filter { $0.reviewStatus == .unreviewed }
        case .kept:
            base = store.conversations.filter { $0.reviewStatus == .kept }
        case .all, .syncServer:
            base = store.conversations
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

    private var selectedConversation: ConversationRecord? {
        guard let id = selectedConversationID else { return nil }
        return store.conversations.first(where: { $0.id == id })
    }

    var body: some View {
        NavigationSplitView {
            sidebarView
        } content: {
            if sidebarSection == .syncServer {
                SyncServerStatusView(store: store)
            } else {
                conversationListView
            }
        } detail: {
            if sidebarSection == .syncServer {
                SyncPairingGuideView(store: store)
            } else if let conversation = selectedConversation {
                ConversationDetailView(
                    conversation: conversation,
                    store: store,
                    player: player,
                    onKeep: { handleKeep(conversation.id) },
                    onDelete: { handleDelete(conversation.id) }
                )
            } else {
                emptyDetailView
            }
        }
        .fileImporter(
            isPresented: $showingImporter,
            allowedContentTypes: [.audio, .mpeg4Audio, .wav, .aiff, .mp3],
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .success(let urls):
                Task {
                    for url in urls {
                        let scoped = url.startAccessingSecurityScopedResource()
                        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                        do {
                            let id = try await store.importLocalAudioFile(url: url)
                            sidebarSection = .needsReview
                            selectedConversationID = id
                        } catch {
                            importError = error.localizedDescription
                        }
                    }
                }
            case .failure(let error):
                importError = error.localizedDescription
            }
        }
        .sheet(isPresented: $showingSettings) {
            MacSettingsView(store: store)
        }
        .alert("Import Failed", isPresented: Binding(
            get: { importError != nil },
            set: { if !$0 { importError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(importError ?? "")
        }
        .onChange(of: sidebarSection) { _, newValue in
            if newValue != .syncServer {
                if let current = selectedConversationID,
                   !filteredConversations.contains(where: { $0.id == current }) {
                    selectedConversationID = filteredConversations.first?.id
                } else if selectedConversationID == nil {
                    selectedConversationID = filteredConversations.first?.id
                }
            }
        }
        .onChange(of: store.conversations.map(\.id)) { _, ids in
            if let activeID = player.activeConversationID, !ids.contains(activeID) {
                player.stop()
            }
            if let selectedID = selectedConversationID, !ids.contains(selectedID) {
                selectedConversationID = filteredConversations.first?.id
            }
        }
    }

    // MARK: - Sidebar

    private var sidebarView: some View {
        List(selection: $sidebarSection) {
            Section("Review Queue") {
                NavigationLink(value: MacSidebarSection.needsReview) {
                    Label("Needs Review", systemImage: "tray.and.arrow.down")
                }
                .badge(store.unreviewedCount)

                NavigationLink(value: MacSidebarSection.kept) {
                    Label("Kept", systemImage: "checkmark.circle")
                }
                .badge(store.keptCount)

                NavigationLink(value: MacSidebarSection.all) {
                    Label("All Conversations", systemImage: "text.bubble")
                }
                .badge(store.conversations.count)
            }

            Section("Apple Watch Sync") {
                NavigationLink(value: MacSidebarSection.syncServer) {
                    HStack {
                        Label("Local Wi-Fi Receiver", systemImage: "wifi")
                        Spacer()
                        Circle()
                            .fill(store.serverRunning ? Color.green : Color.orange)
                            .frame(width: 8, height: 8)
                    }
                }
            }

            Section("Local Privacy") {
                VStack(alignment: .leading, spacing: 6) {
                    Label("100% On-Device", systemImage: "lock.shield.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.green)
                    Text("Audio never leaves your local Wi-Fi. Transcribed locally on Mac and excluded from cloud backups.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text("Archive: \(DurationFormatting.bytes(store.totalAudioBytes))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            }
        }
        .listStyle(.sidebar)
        .navigationSplitViewColumnWidth(min: 200, ideal: 230, max: 280)
        .toolbar {
            ToolbarItem(placement: .automatic) {
                Button {
                    showingSettings = true
                } label: {
                    Label("Settings", systemImage: "gearshape")
                }
            }
        }
    }

    // MARK: - Conversation List

    private var conversationListView: some View {
        List(selection: $selectedConversationID) {
            if groupedDays.isEmpty {
                ContentUnavailableView(
                    sidebarSection == .needsReview ? "Inbox Clear" : "No Conversations Yet",
                    systemImage: sidebarSection == .needsReview ? "checkmark.seal" : "waveform",
                    description: Text(
                        sidebarSection == .needsReview
                        ? "All synced conversations have been reviewed. Place your Apple Watch on its charger at night to sync new clips, or import a local audio file."
                        : "Sync recordings from your Apple Watch over local Wi-Fi or import a local audio file to transcribe."
                    )
                )
            } else {
                ForEach(groupedDays, id: \.day) { group in
                    Section(Self.dayHeader(group.day)) {
                        ForEach(group.items) { conversation in
                            ConversationRowView(conversation: conversation)
                                .tag(conversation.id)
                                .contextMenu {
                                    if conversation.reviewStatus == .unreviewed {
                                        Button("Keep Conversation") {
                                            handleKeep(conversation.id)
                                        }
                                    } else {
                                        Button("Move Back to Needs Review") {
                                            store.markUnreviewed(id: conversation.id)
                                        }
                                    }
                                    Button("Re-transcribe Locally") {
                                        store.enqueueTranscription(conversationID: conversation.id, forceRestart: true)
                                    }
                                    Divider()
                                    Button("Delete Permanently", role: .destructive) {
                                        handleDelete(conversation.id)
                                    }
                                }
                        }
                    }
                }
            }
        }
        .searchable(text: $searchText, prompt: "Search transcripts & notes")
        .navigationTitle(sectionTitle)
        .navigationSplitViewColumnWidth(min: 290, ideal: 340, max: 430)
        .toolbar {
            ToolbarItemGroup(placement: .automatic) {
                Button {
                    showingImporter = true
                } label: {
                    Label("Import Local Audio", systemImage: "square.and.arrow.down")
                }
                .help("Import a local audio file to transcribe and review")
            }
        }
    }

    private var emptyDetailView: some View {
        VStack(spacing: 12) {
            Image(systemName: "waveform.and.magnifyingglass")
                .font(.system(size: 42))
                .foregroundStyle(.secondary)
            Text("Select a Conversation to Review")
                .font(.title3.weight(.medium))
            Text("Listen to synced Watch audio, read the local transcript, then Keep or Delete permanently.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
            Button {
                showingImporter = true
            } label: {
                Label("Import Local Audio File…", systemImage: "plus.circle")
            }
            .buttonStyle(.borderedProminent)
            .padding(.top, 6)
        }
        .padding()
    }

    // MARK: - Review Transitions (Keep / Delete + Auto-Advance)

    private func handleKeep(_ id: UUID) {
        let nextID = nextSelectionAfterRemoving(id)
        store.keepConversation(id: id)
        if store.settings.autoAdvanceOnReview && sidebarSection == .needsReview {
            player.stop()
            selectedConversationID = nextID
        }
    }

    private func handleDelete(_ id: UUID) {
        let nextID = nextSelectionAfterRemoving(id)
        if player.activeConversationID == id {
            player.stop()
        }
        store.deleteConversation(id: id)
        selectedConversationID = nextID
    }

    private func nextSelectionAfterRemoving(_ id: UUID) -> UUID? {
        let items = filteredConversations
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return items.first?.id }
        if idx + 1 < items.count {
            return items[idx + 1].id
        } else if idx > 0 {
            return items[idx - 1].id
        }
        return nil
    }

    private var sectionTitle: String {
        switch sidebarSection {
        case .needsReview: return "Needs Review"
        case .kept: return "Kept Conversations"
        case .all: return "All Conversations"
        case .syncServer: return "Local Wi-Fi Receiver"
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

struct ConversationRowView: View {
    let conversation: ConversationRecord

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline) {
                Text(conversation.title)
                    .font(.headline)
                    .lineLimit(1)
                Spacer()
                Text(Self.timeRange(conversation.startedAt, conversation.endedAt))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Text(conversation.snippet)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(2)

            HStack(spacing: 8) {
                Label(DurationFormatting.short(conversation.totalAudioDuration), systemImage: "waveform")
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                if conversation.segments.count > 1 {
                    Text("\(conversation.segments.count) clips")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                if !conversation.allMarks.isEmpty {
                    Label("\(conversation.allMarks.count)", systemImage: "bookmark.fill")
                        .font(.caption2)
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
            Text("Queued")
                .font(.caption2)
                .foregroundStyle(.secondary)
        case .transcribing:
            HStack(spacing: 4) {
                ProgressView()
                    .controlSize(.mini)
                if conversation.segments.count > 1 {
                    Text("\(conversation.transcribedSegmentIDs.count)/\(conversation.segments.count)")
                        .font(.caption2.monospacedDigit())
                } else {
                    Text("Transcribing")
                        .font(.caption2)
                }
            }
            .foregroundStyle(.blue)
        case .failed:
            Text("Retry needed")
                .font(.caption2)
                .foregroundStyle(.red)
        case .completed:
            if conversation.reviewStatus == .kept {
                Label("Kept", systemImage: "checkmark.circle.fill")
                    .font(.caption2)
                    .foregroundStyle(.green)
            } else {
                Text("Review")
                    .font(.caption2.weight(.medium))
                    .padding(.horizontal, 6)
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
