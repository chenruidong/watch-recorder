import SwiftUI
import AppKit

struct ConversationDetailView: View {
    let conversation: ConversationRecord
    @ObservedObject var store: ConversationLibraryStore
    @ObservedObject var player: ConversationAudioPlayer
    let onKeep: () -> Void
    let onDelete: () -> Void

    @State private var editableTitle: String = ""
    @State private var editableNotes: String = ""
    @State private var confirmDelete: Bool = false

    var body: some View {
        VStack(spacing: 0) {
            reviewHeaderBar
            Divider()
            audioPlayerBar
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    titleAndMetadataSection

                    if !conversation.allMarks.isEmpty {
                        marksSection
                    }

                    transcriptSection
                    notesSection
                }
                .padding(20)
            }
        }
        .onAppear {
            syncLocalFields()
            player.load(conversation: conversation) { store.audioURL(for: $0) }
        }
        .onChange(of: conversation.id) { _, _ in
            syncLocalFields()
            player.load(conversation: conversation) { store.audioURL(for: $0) }
        }
        .confirmationDialog(
            "Permanently delete this conversation?",
            isPresented: $confirmDelete,
            titleVisibility: .visible
        ) {
            Button("Delete Transcript & Audio Files", role: .destructive) {
                onDelete()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This permanently deletes the transcript and all \(conversation.segments.count) recorded audio file(s) (\(DurationFormatting.bytes(conversation.totalAudioBytes))) from your Mac.")
        }
    }

    private var reviewHeaderBar: some View {
        HStack(spacing: 12) {
            if conversation.reviewStatus == .unreviewed {
                Button {
                    onKeep()
                } label: {
                    Label("Keep Conversation", systemImage: "checkmark.circle.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .keyboardShortcut("k", modifiers: [.command])
            } else {
                Label("Kept", systemImage: "checkmark.seal.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.green)

                Button("Mark Unreviewed") {
                    store.markUnreviewed(id: conversation.id)
                }
                .buttonStyle(.bordered)
            }

            Button(role: .destructive) {
                confirmDelete = true
            } label: {
                Label("Delete", systemImage: "trash")
            }
            .buttonStyle(.bordered)
            .keyboardShortcut(.delete, modifiers: [.command])

            Spacer()

            Menu {
                ForEach(TranscriptionLanguageMode.allCases) { mode in
                    Button("Re-transcribe: \(mode.displayName)") {
                        store.enqueueTranscription(conversationID: conversation.id, overrideLanguageMode: mode, forceRestart: true)
                    }
                }
            } label: {
                Label("Re-transcribe", systemImage: "arrow.clockwise")
            }

            Button {
                exportMarkdown()
            } label: {
                Label("Export MD", systemImage: "square.and.arrow.up")
            }

            if let firstSeg = conversation.segments.first {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([store.audioURL(for: firstSeg)])
                } label: {
                    Label("Show Audio", systemImage: "folder")
                }
                .help("Reveal local audio file in Finder")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private var audioPlayerBar: some View {
        HStack(spacing: 12) {
            Button {
                player.togglePlayPause()
            } label: {
                Image(systemName: player.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 28))
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.space, modifiers: [])

            Button {
                player.skip(by: -10)
            } label: {
                Image(systemName: "gobackward.10")
            }
            .buttonStyle(.borderless)

            Button {
                player.skip(by: 10)
            } label: {
                Image(systemName: "goforward.10")
            }
            .buttonStyle(.borderless)

            Text(DurationFormatting.clock(player.currentTime))
                .font(.caption.monospacedDigit())
                .frame(width: 46, alignment: .trailing)

            Slider(
                value: Binding(
                    get: { player.currentTime },
                    set: { player.seek(to: $0) }
                ),
                in: 0...max(player.duration, 0.1)
            )

            Text(DurationFormatting.clock(player.duration))
                .font(.caption.monospacedDigit())
                .frame(width: 46, alignment: .leading)

            Picker("Speed", selection: $player.playbackRate) {
                Text("1×").tag(Float(1.0))
                Text("1.25×").tag(Float(1.25))
                Text("1.5×").tag(Float(1.5))
                Text("2×").tag(Float(2.0))
            }
            .labelsHidden()
            .frame(width: 68)

            if conversation.segments.count > 1 {
                Text("Clip \(player.activeSegmentIndex + 1)/\(conversation.segments.count)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var titleAndMetadataSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Conversation title", text: $editableTitle)
                .textFieldStyle(.plain)
                .font(.title2.bold())
                .onSubmit {
                    store.updateTitle(id: conversation.id, title: editableTitle)
                }

            HStack(spacing: 14) {
                Label(Self.fullDateRange(conversation.startedAt, conversation.endedAt), systemImage: "clock")
                Label(DurationFormatting.short(conversation.totalAudioDuration), systemImage: "waveform")
                Label(DurationFormatting.bytes(conversation.totalAudioBytes), systemImage: "internaldrive")
                Label("Local (\(conversation.languageIdentifier))", systemImage: "lock.shield")
                    .foregroundStyle(.green)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    private var marksSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Watch Marks")
                .font(.headline)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(conversation.allMarks, id: \.mark.id) { item in
                        Button {
                            player.jumpTo(segmentID: item.segment.id, offsetSeconds: item.mark.offsetSeconds, autoPlay: true)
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

    private var transcriptSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Local Transcript")
                    .font(.headline)
                Spacer()
                Text(conversation.transcriptionState.label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            switch conversation.transcriptionState {
            case .pending, .transcribing:
                let total = conversation.segments.count
                let done = conversation.transcribedSegmentIDs.count
                HStack(spacing: 10) {
                    ProgressView()
                    if total > 1 && done > 0 {
                        Text("Transcribing locally on Mac — \(done)/\(total) clips saved…")
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Transcribing locally on Mac (\(store.settings.transcription.engine.displayName))…")
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 8)

                if !conversation.utterances.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(conversation.utterances) { utterance in
                            UtteranceRowView(
                                utterance: utterance,
                                onSeek: {
                                    player.jumpTo(
                                        segmentID: utterance.segmentID,
                                        offsetSeconds: utterance.startOffsetSeconds,
                                        autoPlay: true
                                    )
                                },
                                onCommitText: { newText in
                                    store.updateUtteranceText(
                                        conversationID: conversation.id,
                                        utteranceID: utterance.id,
                                        text: newText
                                    )
                                }
                            )
                        }
                    }
                }

            case .failed(let message):
                VStack(alignment: .leading, spacing: 8) {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                    Button("Retry Local Transcription") {
                        store.enqueueTranscription(conversationID: conversation.id, forceRestart: true)
                    }
                }
                .padding(.vertical, 8)

            case .completed:
                if conversation.utterances.isEmpty {
                    Text("No clear speech words were recognized in this clip.")
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 12)
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(conversation.utterances) { utterance in
                            UtteranceRowView(
                                utterance: utterance,
                                onSeek: {
                                    player.jumpTo(
                                        segmentID: utterance.segmentID,
                                        offsetSeconds: utterance.startOffsetSeconds,
                                        autoPlay: true
                                    )
                                },
                                onCommitText: { newText in
                                    store.updateUtteranceText(
                                        conversationID: conversation.id,
                                        utteranceID: utterance.id,
                                        text: newText
                                    )
                                }
                            )
                        }
                    }
                }
            }
        }
    }

    private var notesSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Personal Notes")
                .font(.headline)
            TextEditor(text: $editableNotes)
                .font(.body)
                .frame(minHeight: 80)
                .padding(6)
                .background(Color(nsColor: .textBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
                )
                .onChange(of: editableNotes) { _, newValue in
                    store.updateNotes(id: conversation.id, notes: newValue)
                }
        }
    }

    private func syncLocalFields() {
        editableTitle = conversation.title
        editableNotes = conversation.notes
    }

    private var availableRetranscribeLocales: [String] {
        let base = store.installedLocales.isEmpty ? ["en_US", "zh_CN", "zh_HK", "ja_JP", "ko_KR"] : store.installedLocales
        var set = base
        for extra in ["en_US", "zh_CN"] where !set.contains(extra) {
            set.append(extra)
        }
        return set.sorted()
    }

    private func localeDisplayName(_ id: String) -> String {
        Locale.current.localizedString(forIdentifier: id) ?? id
    }

    private func exportMarkdown() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        let safeTitle = conversation.title
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        panel.nameFieldStringValue = "\(safeTitle).md"
        if panel.runModal() == .OK, let url = panel.url {
            try? conversation.exportMarkdown().write(to: url, atomically: true, encoding: .utf8)
        }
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
}

private struct UtteranceRowView: View {
    let utterance: TranscriptUtterance
    let onSeek: () -> Void
    let onCommitText: (String) -> Void

    @State private var isEditing = false
    @State private var draft = ""

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Button(action: onSeek) {
                Text(Self.clockFormatter.string(from: utterance.absoluteStart))
                    .font(.caption.monospacedDigit())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Color.accentColor.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: 5))
            }
            .buttonStyle(.plain)
            .help("Jump audio playback to this line")

            if isEditing {
                VStack(alignment: .leading, spacing: 4) {
                    TextField("Transcript line", text: $draft, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                    HStack {
                        Button("Save") {
                            onCommitText(draft)
                            isEditing = false
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        Button("Cancel") {
                            isEditing = false
                        }
                        .controlSize(.small)
                    }
                }
            } else {
                Text(utterance.text)
                    .font(.body)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onTapGesture(count: 2) {
                        draft = utterance.text
                        isEditing = true
                    }
            }
        }
        .padding(8)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.6))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private static let clockFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()
}
