import Foundation
import AVFAudio
import Combine

public struct MacAppSettings: Codable, Equatable, Sendable {
    public var pairingToken: String
    public var serverPort: UInt16
    public var mergeGapMinutes: Int
    public var autoAdvanceOnReview: Bool
    public var transcription: LocalTranscriptionConfig

    public init(
        pairingToken: String = LocalNetworkPolicy.generatePairingToken(),
        serverPort: UInt16 = SyncProtocol.defaultPort,
        mergeGapMinutes: Int = 5,
        autoAdvanceOnReview: Bool = true,
        transcription: LocalTranscriptionConfig = LocalTranscriptionConfig()
    ) {
        self.pairingToken = pairingToken
        self.serverPort = serverPort
        self.mergeGapMinutes = mergeGapMinutes
        self.autoAdvanceOnReview = autoAdvanceOnReview
        self.transcription = transcription
    }

    public var mergeGapSeconds: TimeInterval {
        TimeInterval(max(1, mergeGapMinutes) * 60)
    }
}

public struct SyncEventLogItem: Identifiable, Sendable {
    public let id = UUID()
    public let timestamp: Date
    public let message: String
}

/// Central Mac library store:
/// - Stores all audio and transcripts strictly locally (`isExcludedFromBackup = true`).
/// - Runs `LocalSyncServer` to receive nighttime Apple Watch uploads over local Wi-Fi.
/// - Runs `LocalTranscriptionService` automatically as segments arrive.
/// - Organizes segments into conversations and powers Keep / Permanent Delete review.
@MainActor
public final class ConversationLibraryStore: ObservableObject {
    @Published public private(set) var conversations: [ConversationRecord] = []
    @Published public var settings: MacAppSettings {
        didSet {
            saveSettings()
            syncServer?.updatePairingToken(settings.pairingToken)
        }
    }
    @Published public private(set) var serverRunning: Bool = false
    @Published public private(set) var serverPort: UInt16 = 0
    @Published public private(set) var serverError: String?
    @Published public private(set) var installedLocales: [String] = []
    @Published public private(set) var supportedLocales: [String] = []
    @Published public private(set) var syncLog: [SyncEventLogItem] = []

    public let rootDirectory: URL
    public let audioDirectory: URL
    private let libraryFileURL: URL
    private let settingsFileURL: URL

    private struct PendingTranscriptionJob {
        let conversationID: UUID
        var overrideLanguageMode: TranscriptionLanguageMode?
        var overrideLocale: String?
    }

    private let fm = FileManager.default
    private let transcriber: LocalTranscriptionService
    private var syncServer: LocalSyncServer?
    private var transcriptionQueue: [PendingTranscriptionJob] = []
    private var activeTranscriptionConversationID: UUID?
    private var activeTranscriptionJobTask: Task<Void, Never>?
    private var transcriptionWorkerTask: Task<Void, Never>?

    public init(
        rootURL: URL? = nil,
        transcriber: LocalTranscriptionService = LocalTranscriptionService(),
        autoStartServer: Bool = true
    ) {
        if let rootURL {
            self.rootDirectory = rootURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.rootDirectory = appSupport.appendingPathComponent("WatchRecorder", isDirectory: true)
        }
        self.audioDirectory = self.rootDirectory.appendingPathComponent("Audio", isDirectory: true)
        self.libraryFileURL = self.rootDirectory.appendingPathComponent("library.json")
        self.settingsFileURL = self.rootDirectory.appendingPathComponent("server-config.json")
        self.transcriber = transcriber
        self.settings = MacAppSettings()

        ensureDirectories()
        loadSettings()
        loadLibrary()

        if autoStartServer {
            startSyncServer()
        }
        Task {
            await refreshLocales()
            resumePendingTranscriptions()
        }
    }

    public var unreviewedCount: Int {
        conversations.filter { $0.reviewStatus == .unreviewed }.count
    }

    public var keptCount: Int {
        conversations.filter { $0.reviewStatus == .kept }.count
    }

    public var totalAudioBytes: Int64 {
        conversations.reduce(0) { $0 + $1.totalAudioBytes }
    }

    public func audioURL(for segment: AudioSegmentMetadata) -> URL {
        audioDirectory.appendingPathComponent(segment.fileName)
    }

    // MARK: - Local Server Lifecycle

    public func startSyncServer(portOverride: UInt16? = nil, advertiseBonjour: Bool = true) {
        stopSyncServer()
        let portToUse = portOverride ?? settings.serverPort

        let server = LocalSyncServer(
            pairingToken: settings.pairingToken,
            ingestHandler: { [weak self] audioData, metadata in
                guard let self else {
                    throw NSError(domain: "WatchRecorder", code: 500, userInfo: [NSLocalizedDescriptionKey: "Store unavailable"])
                }
                return try await self.ingestUploadedSegment(audioData: audioData, metadata: metadata)
            },
            listConversationsHandler: { [weak self] in
                guard let self else {
                    return SyncProtocol.ConversationListResponse(
                        conversations: [],
                        totalAudioBytes: 0,
                        serverHostName: Host.current().localizedName ?? ProcessInfo.processInfo.hostName
                    )
                }
                return await MainActor.run {
                    SyncProtocol.ConversationListResponse(
                        conversations: self.conversations,
                        totalAudioBytes: self.totalAudioBytes,
                        serverHostName: Host.current().localizedName ?? ProcessInfo.processInfo.hostName
                    )
                }
            },
            getConversationHandler: { [weak self] id in
                guard let self else { return nil }
                return await MainActor.run {
                    self.conversations.first(where: { $0.id == id })
                }
            },
            setReviewStatusHandler: { [weak self] id, status in
                guard let self else { return nil }
                return await MainActor.run {
                    self.setReviewStatus(id: id, status: status, source: "iPhone")
                }
            },
            deleteConversationHandler: { [weak self] id in
                guard let self else { return false }
                return await MainActor.run {
                    self.deleteConversation(id: id, source: "iPhone")
                }
            },
            segmentAudioHandler: { [weak self] segmentID in
                guard let self else { return nil }
                let resolvedURL: URL? = await MainActor.run {
                    for conv in self.conversations {
                        if let seg = conv.segments.first(where: { $0.id == segmentID }) {
                            return self.audioURL(for: seg)
                        }
                    }
                    return nil
                }
                guard let url = resolvedURL, let data = try? Data(contentsOf: url) else { return nil }
                return (data: data, contentType: Self.audioContentType(for: url))
            }
        )

        server.onStateChanged = { [weak self] running, port, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.serverRunning = running
                self.serverPort = port
                self.serverError = error
                if running {
                    self.appendLog("Local Wi-Fi receiver listening on port \(port) (Bonjour \(SyncProtocol.bonjourServiceType))")
                } else if let error {
                    self.appendLog("Server error: \(error)")
                }
            }
        }

        do {
            try server.start(port: portToUse, advertiseBonjour: advertiseBonjour)
            self.syncServer = server
        } catch {
            self.serverRunning = false
            self.serverError = error.localizedDescription
            appendLog("Failed to start local server: \(error.localizedDescription)")
        }
    }

    public func stopSyncServer() {
        syncServer?.stop()
        syncServer = nil
        serverRunning = false
        serverPort = 0
    }

    public func regeneratePairingToken() {
        settings.pairingToken = LocalNetworkPolicy.generatePairingToken()
        appendLog("Regenerated local pairing token")
    }

    // MARK: - Segment Ingest & Local Audio Import

    /// Receives an audio segment uploaded over local Wi-Fi from Apple Watch or iPhone relay,
    /// saves it locally (excluded from cloud backup), groups it into a conversation, and starts local transcription.
    public func ingestUploadedSegment(
        audioData: Data,
        metadata: AudioSegmentMetadata
    ) async throws -> SyncProtocol.SegmentUploadReceipt {
        ensureDirectories()

        let sha = LocalNetworkPolicy.sha256Hex(of: audioData)
        var enriched = metadata
        enriched.sha256 = sha
        enriched.fileSizeBytes = Int64(audioData.count)
        if enriched.fileName.isEmpty {
            enriched.fileName = "\(enriched.id.uuidString).m4a"
        }

        let targetURL = audioURL(for: enriched)
        if !fm.fileExists(atPath: targetURL.path) {
            try audioData.write(to: targetURL, options: .atomic)
            LocalNetworkPolicy.excludeFromBackup(url: targetURL)
        }

        let wasActiveID = activeTranscriptionConversationID
        let (conversationID, isNew) = ConversationOrganizer.ingestSegment(
            enriched,
            into: &conversations,
            mergeGapSeconds: settings.mergeGapSeconds,
            defaultLanguage: settings.transcription.engine == .whisperLocal
                ? settings.transcription.languageMode.displayName
                : settings.transcription.localeIdentifier
        )
        if isNew, wasActiveID == conversationID,
           let idx = conversations.firstIndex(where: { $0.id == conversationID }) {
            conversations[idx].transcriptionState = .transcribing
        }
        saveLibrary()

        if isNew {
            appendLog("Received \(DurationFormatting.short(enriched.durationSeconds)) clip (\(DurationFormatting.bytes(enriched.fileSizeBytes))) from \(enriched.deviceName)")
            enqueueTranscription(conversationID: conversationID)
        } else {
            appendLog("Verified duplicate clip \(enriched.id.uuidString.prefix(8)) (already stored)")
        }

        return SyncProtocol.SegmentUploadReceipt(
            accepted: true,
            segmentID: enriched.id,
            verifiedSHA256: sha,
            conversationID: conversationID,
            duplicate: !isNew
        )
    }

    /// Imports any local audio file (`.m4a`, `.wav`, `.aiff`, `.mp3`, `.caf`) directly on Mac
    /// without leaving the machine, then transcribes & groups it for review.
    @discardableResult
    public func importLocalAudioFile(url: URL, startedAt: Date? = nil) async throws -> UUID {
        ensureDirectories()
        let audioData = try Data(contentsOf: url)
        let sha = LocalNetworkPolicy.sha256Hex(of: audioData)

        let audioFile = try AVAudioFile(forReading: url)
        let duration = Double(audioFile.length) / max(1.0, audioFile.processingFormat.sampleRate)
        let ext = url.pathExtension.isEmpty ? "m4a" : url.pathExtension.lowercased()
        let id = UUID()
        let fileName = "\(id.uuidString).\(ext)"

        let attrs = try? fm.attributesOfItem(atPath: url.path)
        let fileDate = startedAt ?? (attrs?[.creationDate] as? Date) ?? Date().addingTimeInterval(-duration)

        let meta = AudioSegmentMetadata(
            id: id,
            startedAt: fileDate,
            endedAt: fileDate.addingTimeInterval(duration),
            durationSeconds: duration,
            sampleRate: audioFile.processingFormat.sampleRate,
            bitrateBps: 32_000,
            fileSizeBytes: Int64(audioData.count),
            sha256: sha,
            averageSNRDb: 15,
            speechRatio: 1.0,
            marks: [],
            deviceName: "Local Import (\(url.lastPathComponent))",
            fileName: fileName
        )

        let receipt = try await ingestUploadedSegment(audioData: audioData, metadata: meta)
        return receipt.conversationID
    }

    // MARK: - Local Transcription Pipeline (Strictly Serial FIFO Queue)

    public func enqueueTranscription(
        conversationID: UUID,
        overrideLanguageMode: TranscriptionLanguageMode? = nil,
        overrideLocale: String? = nil,
        forceRestart: Bool = false
    ) {
        let shouldResetProgress = forceRestart || overrideLanguageMode != nil || overrideLocale != nil
        if shouldResetProgress, let idx = conversations.firstIndex(where: { $0.id == conversationID }) {
            conversations[idx].transcribedSegmentIDs = []
            conversations[idx].utterances = []
            conversations[idx].updatedAt = Date()
        }

        if let existingIdx = transcriptionQueue.firstIndex(where: { $0.conversationID == conversationID }) {
            if let overrideLanguageMode {
                transcriptionQueue[existingIdx].overrideLanguageMode = overrideLanguageMode
            }
            if let overrideLocale {
                transcriptionQueue[existingIdx].overrideLocale = overrideLocale
            }
        } else if activeTranscriptionConversationID != conversationID || shouldResetProgress {
            transcriptionQueue.append(
                PendingTranscriptionJob(
                    conversationID: conversationID,
                    overrideLanguageMode: overrideLanguageMode,
                    overrideLocale: overrideLocale
                )
            )
        }

        if activeTranscriptionConversationID == conversationID && shouldResetProgress {
            activeTranscriptionJobTask?.cancel()
        }

        if let idx = conversations.firstIndex(where: { $0.id == conversationID }) {
            if activeTranscriptionConversationID != conversationID {
                conversations[idx].transcriptionState = .pending
            }
            if let overrideLanguageMode {
                conversations[idx].languageIdentifier = overrideLanguageMode.displayName
            } else if let overrideLocale {
                conversations[idx].languageIdentifier = overrideLocale
            }
            saveLibrary()
        }

        startTranscriptionWorkerIfNeeded()
    }

    private func startTranscriptionWorkerIfNeeded() {
        guard transcriptionWorkerTask == nil else { return }
        transcriptionWorkerTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while !self.transcriptionQueue.isEmpty {
                let job = self.transcriptionQueue.removeFirst()
                guard let idx = self.conversations.firstIndex(where: { $0.id == job.conversationID }) else {
                    continue
                }
                self.activeTranscriptionConversationID = job.conversationID
                self.conversations[idx].transcriptionState = .transcribing
                self.saveLibrary()

                let jobTask = Task { @MainActor [weak self] in
                    guard let self else { return }
                    await self.runLocalTranscription(
                        conversationID: job.conversationID,
                        overrideLanguageMode: job.overrideLanguageMode,
                        overrideLocale: job.overrideLocale
                    )
                }
                self.activeTranscriptionJobTask = jobTask
                await jobTask.value
                self.activeTranscriptionJobTask = nil
                self.activeTranscriptionConversationID = nil
            }
            self.transcriptionWorkerTask = nil
        }
    }

    public func runLocalTranscription(
        conversationID: UUID,
        overrideLanguageMode: TranscriptionLanguageMode? = nil,
        overrideLocale: String? = nil
    ) async {
        guard conversations.contains(where: { $0.id == conversationID }) else { return }
        var config = settings.transcription
        if let overrideLanguageMode {
            config.languageMode = overrideLanguageMode
            config.localeIdentifier = overrideLanguageMode.appleLocaleIdentifier
        }
        if let overrideLocale {
            config.localeIdentifier = overrideLocale
        }

        var lastDetectedLabel = config.languageMode.displayName
        do {
            while !Task.isCancelled {
                guard let idx = conversations.firstIndex(where: { $0.id == conversationID }) else {
                    // Conversation was deleted while transcribing.
                    return
                }
                guard let segment = conversations[idx].pendingSegmentsForTranscription.first else {
                    break
                }

                let url = audioURL(for: segment)
                guard fm.fileExists(atPath: url.path) else {
                    conversations[idx].transcribedSegmentIDs.insert(segment.id)
                    saveLibrary()
                    continue
                }

                let outcome = try await transcriber.transcribeSegment(
                    audioURL: url,
                    segment: segment,
                    config: config
                )

                if Task.isCancelled { return }
                guard let postIdx = conversations.firstIndex(where: { $0.id == conversationID }) else {
                    return
                }

                // Incrementally merge and checkpoint after every single clip so long conversations
                // stream live to both Mac and iPhone UI and resume cleanly without losing work.
                conversations[postIdx].utterances.removeAll { $0.segmentID == segment.id }
                conversations[postIdx].utterances.append(contentsOf: outcome.utterances)
                conversations[postIdx].utterances.sort { $0.absoluteStart < $1.absoluteStart }
                conversations[postIdx].transcribedSegmentIDs.insert(segment.id)
                lastDetectedLabel = outcome.detectedLanguageLabel
                conversations[postIdx].languageIdentifier = lastDetectedLabel
                conversations[postIdx].updatedAt = Date()
                if !conversations[postIdx].isCustomTitle, !conversations[postIdx].utterances.isEmpty {
                    conversations[postIdx].title = ConversationOrganizer.generateTitle(
                        startedAt: conversations[postIdx].startedAt,
                        utterances: conversations[postIdx].utterances
                    )
                }
                saveLibrary()
            }

            if Task.isCancelled { return }
            guard let latestIndex = conversations.firstIndex(where: { $0.id == conversationID }) else { return }
            conversations[latestIndex].transcriptionState = .completed
            if conversations[latestIndex].utterances.isEmpty && conversations[latestIndex].languageIdentifier.isEmpty {
                conversations[latestIndex].languageIdentifier = lastDetectedLabel
            }
            conversations[latestIndex].updatedAt = Date()
            if !conversations[latestIndex].isCustomTitle {
                conversations[latestIndex].title = ConversationOrganizer.generateTitle(
                    startedAt: conversations[latestIndex].startedAt,
                    utterances: conversations[latestIndex].utterances
                )
            }
            saveLibrary()
            appendLog("Transcribed locally (\(conversations[latestIndex].languageIdentifier)): \"\(conversations[latestIndex].title)\" (\(conversations[latestIndex].utterances.count) lines)")
        } catch is CancellationError {
            // Cancelled intentionally because conversation was deleted or restarted.
            return
        } catch {
            if Task.isCancelled { return }
            if let latestIndex = conversations.firstIndex(where: { $0.id == conversationID }) {
                conversations[latestIndex].transcriptionState = .failed(error.localizedDescription)
                conversations[latestIndex].updatedAt = Date()
                saveLibrary()
            }
            appendLog("Local transcription failed: \(error.localizedDescription)")
        }
    }

    private func resumePendingTranscriptions() {
        for conv in conversations {
            if conv.id == activeTranscriptionConversationID
                || transcriptionQueue.contains(where: { $0.conversationID == conv.id }) {
                continue
            }
            switch conv.transcriptionState {
            case .pending, .transcribing:
                enqueueTranscription(conversationID: conv.id)
            case .completed, .failed:
                break
            }
        }
    }

    public func refreshLocales() async {
        installedLocales = await transcriber.installedLocales()
        supportedLocales = await transcriber.supportedLocales()
    }

    public func downloadLocale(_ localeID: String) async throws {
        try await transcriber.ensureLocaleInstalled(localeID)
        await refreshLocales()
    }

    // MARK: - Review Actions (Keep / Permanent Delete / Edit)

    @discardableResult
    public func setReviewStatus(id: UUID, status: ReviewStatus, source: String? = nil) -> ConversationRecord? {
        guard let idx = conversations.firstIndex(where: { $0.id == id }) else { return nil }
        conversations[idx].reviewStatus = status
        conversations[idx].updatedAt = Date()
        let updated = conversations[idx]
        saveLibrary()
        if let source {
            let label = status == .kept ? "Kept" : "Moved to Needs Review"
            appendLog("\(label) \"\(updated.title)\" (from \(source))")
        }
        return updated
    }

    public func keepConversation(id: UUID) {
        _ = setReviewStatus(id: id, status: .kept)
    }

    public func markUnreviewed(id: UUID) {
        _ = setReviewStatus(id: id, status: .unreviewed)
    }

    /// Permanently deletes the conversation AND all of its local audio files on disk.
    /// If the conversation is currently transcribing, cancels its active job (`whisper-cli`) immediately.
    @discardableResult
    public func deleteConversation(id: UUID, source: String? = nil) -> Bool {
        transcriptionQueue.removeAll { $0.conversationID == id }
        let cancelledActive = (activeTranscriptionConversationID == id)
        if cancelledActive {
            activeTranscriptionJobTask?.cancel()
        }
        guard let idx = conversations.firstIndex(where: { $0.id == id }) else { return false }
        let removed = conversations.remove(at: idx)
        for segment in removed.segments {
            let url = audioURL(for: segment)
            try? fm.removeItem(at: url)
        }
        saveLibrary()
        let suffix = source.map { " (from \($0))" } ?? ""
        let cancelNote = cancelledActive ? " and cancelled active transcription" : ""
        appendLog("Deleted conversation \"\(removed.title)\" (\(removed.segments.count) audio file(s))\(cancelNote)\(suffix)")
        return true
    }

    private nonisolated static func audioContentType(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "m4a", "mp4": return "audio/mp4"
        case "wav": return "audio/wav"
        case "mp3": return "audio/mpeg"
        case "aif", "aiff": return "audio/aiff"
        case "caf": return "audio/x-caf"
        default: return "application/octet-stream"
        }
    }

    public func updateTitle(id: UUID, title: String) {
        guard let idx = conversations.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        conversations[idx].title = trimmed.isEmpty
            ? ConversationOrganizer.generateTitle(startedAt: conversations[idx].startedAt, utterances: conversations[idx].utterances)
            : trimmed
        conversations[idx].isCustomTitle = !trimmed.isEmpty
        conversations[idx].updatedAt = Date()
        saveLibrary()
    }

    public func updateNotes(id: UUID, notes: String) {
        guard let idx = conversations.firstIndex(where: { $0.id == id }) else { return }
        conversations[idx].notes = notes
        conversations[idx].updatedAt = Date()
        saveLibrary()
    }

    public func updateUtteranceText(conversationID: UUID, utteranceID: UUID, text: String) {
        guard let cIdx = conversations.firstIndex(where: { $0.id == conversationID }),
              let uIdx = conversations[cIdx].utterances.firstIndex(where: { $0.id == utteranceID }) else { return }
        conversations[cIdx].utterances[uIdx].text = text
        conversations[cIdx].updatedAt = Date()
        saveLibrary()
    }

    // MARK: - Persistence (Strictly Local, Excluded from Backup)

    private func ensureDirectories() {
        for dir in [rootDirectory, audioDirectory] {
            if !fm.fileExists(atPath: dir.path) {
                try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            LocalNetworkPolicy.excludeFromBackup(url: dir)
        }
    }

    private func loadLibrary() {
        guard let data = try? Data(contentsOf: libraryFileURL),
              let decoded = try? SyncProtocol.makeJSONDecoder().decode([ConversationRecord].self, from: data) else {
            return
        }
        conversations = decoded.sorted { $0.startedAt > $1.startedAt }
    }

    private func saveLibrary() {
        ensureDirectories()
        guard let data = try? SyncProtocol.makeJSONEncoder().encode(conversations) else { return }
        try? data.write(to: libraryFileURL, options: .atomic)
        LocalNetworkPolicy.excludeFromBackup(url: libraryFileURL)
    }

    private func loadSettings() {
        if let data = try? Data(contentsOf: settingsFileURL),
           let decoded = try? SyncProtocol.makeJSONDecoder().decode(MacAppSettings.self, from: data) {
            settings = decoded
        } else {
            saveSettings()
        }
    }

    private func saveSettings() {
        ensureDirectories()
        guard let data = try? SyncProtocol.makeJSONEncoder().encode(settings) else { return }
        try? data.write(to: settingsFileURL, options: .atomic)
        LocalNetworkPolicy.excludeFromBackup(url: settingsFileURL)
    }

    private func appendLog(_ message: String) {
        syncLog.insert(SyncEventLogItem(timestamp: Date(), message: message), at: 0)
        if syncLog.count > 60 {
            syncLog.removeLast(syncLog.count - 60)
        }
    }
}
