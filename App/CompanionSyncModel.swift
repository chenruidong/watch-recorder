import Foundation
import WatchConnectivity
import Combine
import UIKit
import BackgroundTasks

public struct PhoneTranscriptionProgress: Equatable, Sendable {
    public let completedSegments: Int
    public let totalSegments: Int
    public let currentSegmentFraction: Double

    public var overallFraction: Double {
        guard totalSegments > 0 else { return 1.0 }
        return min(1.0, max(0.0, (Double(completedSegments) + currentSegmentFraction) / Double(totalSegments)))
    }
}

/// Thread-safe cooperative stop signal shared between `@MainActor` lifecycle handlers,
/// iOS background expiration handlers, and the dedicated `tinyasr` worker queue.
public final class TranscriptionStopSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var _stopped: Bool = false

    public init() {}

    public var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _stopped
    }

    public func trigger() {
        lock.lock()
        _stopped = true
        lock.unlock()
    }
}

/// iOS Companion coordinator:
/// - Discovers `WatchRecorderMac` on local Wi-Fi via Bonjour.
/// - Pushes Mac host/port, pairing token, VAD sensitivity, and battery profile to Apple Watch.
/// - Receives local peer-to-peer WatchConnectivity audio transfers from Apple Watch (including in background),
///   runs on-iPhone `tinyasr` transcription in the background (or on tap) for quick Keep/Delete triage,
///   and uploads Kept clips directly to the Mac over local Wi-Fi / Tailscale with SHA-256 verification (zero cloud).
@MainActor
public final class CompanionSyncModel: NSObject, ObservableObject {
    public static var backgroundTranscribeTaskIdentifier: String {
        let bundleID = Bundle.main.bundleIdentifier ?? "com.example.WatchRecorder"
        return "\(bundleID).transcribe"
    }

    @Published public var settings: RecorderSettings {
        didSet {
            RecorderSettingsStore.save(settings)
            if settings.macHost != oldValue.macHost || settings.macPort != oldValue.macPort {
                cachedReachableMac = nil
            }
        }
    }
    @Published public private(set) var discoveredMacs: [DiscoveredMacServer] = []
    @Published public private(set) var watchPaired: Bool = false
    @Published public private(set) var watchAppInstalled: Bool = false
    @Published public private(set) var watchReachable: Bool = false
    @Published public private(set) var watchStatus: WatchStatusSnapshot?
    @Published public private(set) var isCheckingWatchStatus: Bool = false
    @Published public private(set) var isRequestingWatchSync: Bool = false
    @Published public private(set) var isTogglingWatchMonitoring: Bool = false
    @Published public private(set) var watchControlNotice: String?
    @Published public private(set) var relayQueueCount: Int = 0
    @Published public private(set) var relayQueueBytes: Int64 = 0
    @Published public private(set) var isTestingConnection: Bool = false
    @Published public private(set) var isRelaying: Bool = false
    @Published public private(set) var isTranscribingOnPhone: Bool = false
    @Published public private(set) var phoneTranscriptionProgress: [UUID: PhoneTranscriptionProgress] = [:]
    @Published public private(set) var statusBanner: String = "Local-only mode active"
    @Published public private(set) var connectionStatus: String?

    /// Local on-iPhone conversations received from Watch for instant `tinyasr` triage.
    /// - `.unreviewed`: stays on iPhone until user Deletes or taps "Keep for Mac".
    /// - `.kept`: queued to upload to Mac for full Whisper Large v3 Turbo transcription.
    @Published public private(set) var phoneConversations: [ConversationRecord] = []

    // Mac transcript library state (loaded strictly over local Wi-Fi / Tailscale, never persisted to cloud)
    @Published public private(set) var conversations: [ConversationRecord] = []
    @Published public private(set) var totalMacAudioBytes: Int64 = 0
    @Published public private(set) var connectedMacName: String?
    @Published public private(set) var lastLibrarySyncAt: Date?
    @Published public private(set) var isLoadingLibrary: Bool = false
    @Published public private(set) var libraryError: String?
    @Published public private(set) var mutatingConversationIDs: Set<UUID> = []

    private let store: LocalSegmentStore
    private let browser = LocalMacBrowser()
    private let client = LocalSyncClient(timeout: 20, allowsCellularAccess: true)
    private let tinyASR = OnDeviceTinyASRService()
    private let phoneLibraryFileURL: URL
    private var cachedReachableMac: DiscoveredMacServer?
    private var lastWatchStatusPollAt: Date = .distantPast
    private var transcriptionLoopTask: Task<Void, Never>?
    private var activeTranscriptionConversationID: UUID?
    private var currentSegmentStopSignal: TranscriptionStopSignal?
    private var activeBatchStopSignal: TranscriptionStopSignal?
    private var transcriptionDesiredBackground: Bool = false
    private var prioritizedPhoneConversationID: UUID?
    private var pendingLanguageOverrides: [UUID: PhoneTranscriptionLanguageOverride] = [:]
    private var memoryWarningObserver: NSObjectProtocol?
    private static let watchStatusDefaultsKey = "WatchRecorder.LastWatchStatus.v1"

    public var phoneUnreviewedCount: Int {
        phoneConversations.filter { $0.reviewStatus == .unreviewed }.count
    }

    public var phoneKeptWaitingCount: Int {
        phoneConversations.filter { $0.reviewStatus == .kept }.count
    }

    public var phonePendingTranscriptionCount: Int {
        phoneConversations.filter { !$0.transcriptionState.isFinished }.count
    }

    public var totalPhoneAudioBytes: Int64 {
        phoneConversations.reduce(0) { $0 + $1.totalAudioBytes }
    }

    public var unreviewedCount: Int {
        phoneUnreviewedCount + conversations.filter { $0.reviewStatus == .unreviewed }.count
    }

    public var keptCount: Int {
        phoneKeptWaitingCount + conversations.filter { $0.reviewStatus == .kept }.count
    }

    public var totalConversationsCount: Int {
        phoneConversations.count + conversations.count
    }

    public init(store: LocalSegmentStore = LocalSegmentStore(directoryName: "WatchRecorderRelayQueue")) {
        self.store = store
        self.phoneLibraryFileURL = store.baseDirectory.appendingPathComponent("phone-triage-library.json")
        self.settings = RecorderSettingsStore.load()
        self.watchStatus = Self.loadCachedWatchStatus()
        super.init()

        loadPhoneLibrary()
        reconcileOrphanedSegmentsIntoPhoneLibrary()
        refreshRelayStats()
        installMemoryWarningObserver()
        startBonjour()
        activateWatchConnectivity()

        if phonePendingTranscriptionCount > 0 && OnDeviceTinyASRService.isAvailable {
            Task { await transcribePendingPhoneConversations(isBackground: false) }
        }
        if phoneKeptWaitingCount > 0 || (!settings.preferPhoneTriage && relayQueueCount > 0) {
            Task { await relayPendingToMac() }
        }
        if settings.isSyncConfigured {
            Task { await refreshConversations() }
        }
    }

    deinit {
        browser.stop()
        if let obs = memoryWarningObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    public func startBonjour() {
        browser.onServersChanged = { [weak self] servers in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.discoveredMacs = servers
                if self.settings.macHost.isEmpty, let first = servers.first {
                    self.settings.macHost = first.host
                    self.settings.macPort = first.port
                }
            }
        }
        browser.start()
    }

    public func selectDiscoveredMac(_ server: DiscoveredMacServer) {
        settings.macHost = server.host
        settings.macPort = server.port
        cachedReachableMac = server
        connectionStatus = "Selected \(server.name) (\(server.host):\(server.port))"
    }

    public func testMacConnection() async {
        isTestingConnection = true
        defer { isTestingConnection = false }

        do {
            let health = try await client.checkHealth(host: settings.macHost, port: settings.macPort)
            if let ips = health.localIPs, !ips.isEmpty {
                settings.macFallbackHosts = ips
            }
            cachedReachableMac = DiscoveredMacServer(name: health.hostName, host: settings.macHost, port: settings.macPort)
            connectedMacName = health.hostName
            connectionStatus = "Connected locally to \(health.hostName) (v\(health.version))"
            if settings.isSyncConfigured {
                await refreshConversations()
            }
        } catch {
            connectionStatus = error.localizedDescription
        }
    }

    public func pushSettingsToWatch() {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated else {
            statusBanner = "Apple Watch session not active"
            return
        }
        guard settings.macHost.isEmpty || LocalNetworkPolicy.isLocalOnlyHost(settings.macHost) else {
            statusBanner = "Blocked non-local Mac host"
            return
        }
        do {
            let data = try SyncProtocol.makeJSONEncoder().encode(settings)
            try WCSession.default.updateApplicationContext(["settingsJSON": data])
            statusBanner = "Synced settings to Apple Watch"
        } catch {
            statusBanner = "Watch sync failed: \(error.localizedDescription)"
        }
    }

    /// Uploads either Kept phone-triage conversations (when `preferPhoneTriage == true`)
    /// or all raw relay clips (when `preferPhoneTriage == false`) to the Mac over local Wi-Fi / Tailscale.
    public func relayPendingToMac() async {
        guard !isRelaying else { return }

        if settings.preferPhoneTriage {
            await uploadKeptPhoneConversationsToMac()
            return
        }

        let pending = store.pendingSegments()
        guard !pending.isEmpty else {
            statusBanner = "All clips synced to Mac"
            return
        }
        guard settings.isSyncConfigured else {
            statusBanner = "Configure pairing token first"
            return
        }

        let bgTaskID = UIApplication.shared.beginBackgroundTask(withName: "WatchRecorderLocalRelay") {}
        isRelaying = true
        defer {
            isRelaying = false
            refreshRelayStats()
            if bgTaskID != .invalid {
                UIApplication.shared.endBackgroundTask(bgTaskID)
            }
        }

        guard let target = await resolveReachableMac() else {
            statusBanner = "Mac not reachable on local Wi-Fi yet (\(pending.count) queued)"
            store.appendDiagnostic("Relay deferred: Mac not reachable on local Wi-Fi")
            return
        }

        var relayed = 0
        var encounteredError = false
        while !encounteredError {
            let batch = store.pendingSegments()
            if batch.isEmpty { break }
            var progressedInBatch = false
            for segment in batch {
                let audioURL = localAudioURL(for: segment)
                guard FileManager.default.fileExists(atPath: audioURL.path) else {
                    store.removeSegment(id: segment.id)
                    progressedInBatch = true
                    continue
                }
                do {
                    _ = try await client.uploadSegment(
                        audioURL: audioURL,
                        metadata: segment,
                        host: target.host,
                        port: target.port,
                        pairingToken: settings.pairingToken
                    )
                    store.removeSegment(id: segment.id)
                    try? FileManager.default.removeItem(at: audioURL)
                    relayed += 1
                    progressedInBatch = true
                    refreshRelayStats()
                    store.appendDiagnostic("Relayed segment \(segment.id.uuidString.prefix(8)) -> \(target.host):\(target.port)")
                } catch {
                    statusBanner = error.localizedDescription
                    store.appendDiagnostic("Relay upload failed: \(error.localizedDescription)")
                    encounteredError = true
                    break
                }
            }
            if !progressedInBatch { break }
        }
        if relayed > 0 {
            statusBanner = "Relayed \(relayed) clip\(relayed == 1 ? "" : "s") locally to \(target.name)"
            await refreshConversations()
        }
    }

    // MARK: - On-iPhone Local Triage (`tinyasr`) & Selective Upload to Mac

    public func localAudioURL(for segment: AudioSegmentMetadata) -> URL {
        let named = store.baseDirectory.appendingPathComponent(segment.fileName)
        if FileManager.default.fileExists(atPath: named.path) {
            return named
        }
        return store.audioURL(for: segment.id)
    }

    public func localAudioData(for segmentID: UUID) throws -> Data {
        for conv in phoneConversations {
            if let seg = conv.segments.first(where: { $0.id == segmentID }) {
                return try Data(contentsOf: localAudioURL(for: seg))
            }
        }
        return try Data(contentsOf: store.audioURL(for: segmentID))
    }

    /// Marks an On-iPhone conversation as Kept for full Whisper transcription on Mac,
    /// and uploads immediately if Mac is reachable (or queues safely until Mac is reachable).
    @discardableResult
    public func keepPhoneConversationForMac(id: UUID) async -> Bool {
        guard let idx = phoneConversations.firstIndex(where: { $0.id == id }) else { return false }
        phoneConversations[idx].reviewStatus = .kept
        phoneConversations[idx].updatedAt = Date()
        savePhoneLibrary()
        refreshRelayStats()
        statusBanner = "Kept for Mac Whisper — uploading when Mac is reachable"
        await uploadKeptPhoneConversationsToMac()
        return true
    }

    /// Permanently deletes an On-iPhone conversation and all of its local audio files.
    /// Never uploaded to Mac.
    public func deletePhoneConversation(id: UUID) {
        guard let idx = phoneConversations.firstIndex(where: { $0.id == id }) else { return }
        if activeTranscriptionConversationID == id {
            currentSegmentStopSignal?.trigger()
        }
        if prioritizedPhoneConversationID == id {
            prioritizedPhoneConversationID = nil
        }
        pendingLanguageOverrides.removeValue(forKey: id)
        phoneTranscriptionProgress.removeValue(forKey: id)
        let removed = phoneConversations.remove(at: idx)
        for seg in removed.segments {
            let url = localAudioURL(for: seg)
            store.removeSegment(id: seg.id)
            try? FileManager.default.removeItem(at: url)
        }
        savePhoneLibrary()
        refreshRelayStats()
        store.appendDiagnostic("Deleted on-iPhone conversation \"\(removed.title)\" (\(removed.segments.count) clip(s)) without sending to Mac")
        statusBanner = "Deleted recording on iPhone"
    }

    /// Uploads all Kept On-iPhone conversations to Mac with SHA-256 verification,
    /// removing local iPhone copies once Mac confirms receipt.
    public func uploadKeptPhoneConversationsToMac() async {
        guard !isRelaying else { return }
        let keptList = phoneConversations.filter { $0.reviewStatus == .kept }
        guard !keptList.isEmpty else { return }
        guard settings.isSyncConfigured else {
            statusBanner = "\(keptList.count) kept clip(s) waiting — configure Mac pairing in Setup"
            return
        }

        let bgTaskID = UIApplication.shared.beginBackgroundTask(withName: "WatchRecorderUploadKeptToMac") {}
        isRelaying = true
        defer {
            isRelaying = false
            refreshRelayStats()
            if bgTaskID != .invalid {
                UIApplication.shared.endBackgroundTask(bgTaskID)
            }
        }

        guard let target = await resolveMacTarget() else {
            statusBanner = "\(keptList.count) kept conversation\(keptList.count == 1 ? "" : "s") waiting for Mac on Wi-Fi / Tailscale"
            return
        }

        var uploadedConversations = 0
        var uploadedSegments = 0
        for conv in keptList {
            var allSegmentsAccepted = true
            for seg in conv.segments {
                let url = localAudioURL(for: seg)
                guard FileManager.default.fileExists(atPath: url.path) else {
                    store.removeSegment(id: seg.id)
                    continue
                }
                do {
                    _ = try await client.uploadSegment(
                        audioURL: url,
                        metadata: seg,
                        host: target.host,
                        port: target.port,
                        pairingToken: settings.pairingToken
                    )
                    store.removeSegment(id: seg.id)
                    try? FileManager.default.removeItem(at: url)
                    uploadedSegments += 1
                    store.appendDiagnostic("Sent kept segment \(seg.id.uuidString.prefix(8)) -> \(target.host):\(target.port)")
                } catch {
                    allSegmentsAccepted = false
                    cachedReachableMac = nil
                    statusBanner = "Mac upload paused: \(error.localizedDescription)"
                    store.appendDiagnostic("Kept upload failed: \(error.localizedDescription)")
                    break
                }
            }
            if allSegmentsAccepted {
                phoneConversations.removeAll { $0.id == conv.id }
                savePhoneLibrary()
                uploadedConversations += 1
                refreshRelayStats()
            } else {
                break
            }
        }

        if uploadedConversations > 0 {
            statusBanner = "Sent \(uploadedConversations) kept conversation\(uploadedConversations == 1 ? "" : "s") (\(uploadedSegments) clip\(uploadedSegments == 1 ? "" : "s")) to \(target.name) for Whisper"
            await refreshConversations()
        }
    }

    /// Transcribes all pending On-iPhone conversations locally using streaming `tinyasr`.
    /// - Schedules tapped/prioritized conversations first, then shortest remaining duration first (SJF).
    /// - Checkpoints utterances and `transcribedSegmentIDs` after every single segment so backgrounding
    ///   or app termination never loses progress.
    /// - Uses a single serial worker task to prevent race conditions or stuck `.transcribing` states.
    public func transcribePendingPhoneConversations(
        isBackground: Bool,
        externalStopSignal: TranscriptionStopSignal? = nil
    ) async {
        guard OnDeviceTinyASRService.isAvailable else { return }

        if !isBackground {
            transcriptionDesiredBackground = false
        }

        // If a worker loop is already running, promote it if we entered foreground and await its completion.
        if let existing = transcriptionLoopTask {
            if !isBackground && activeBatchStopSignal != nil {
                // If the currently running segment was started in single-threaded background mode,
                // cancel that segment cleanly so it immediately restarts at foreground P-core speed.
                if activeTranscriptionConversationID != nil && transcriptionDesiredBackground == false {
                    // Let the next segment (or preempt) pick up foreground QoS.
                }
            }
            await existing.value
            return
        }

        healOrphanedTranscribingStates()
        guard hasPendingPhoneTranscription else { return }

        transcriptionDesiredBackground = isBackground
        let batchStop = externalStopSignal ?? TranscriptionStopSignal()
        activeBatchStopSignal = batchStop

        var bgTaskID: UIBackgroundTaskIdentifier = .invalid
        if externalStopSignal == nil {
            bgTaskID = UIApplication.shared.beginBackgroundTask(withName: "WatchRecorderTinyASR") { [weak self] in
                batchStop.trigger()
                Task { @MainActor [weak self] in
                    self?.currentSegmentStopSignal?.trigger()
                    self?.scheduleBackgroundTranscriptionTask()
                }
            }
        }

        isTranscribingOnPhone = true
        let loopTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.transcriptionLoopTask = nil
                self.activeTranscriptionConversationID = nil
                self.currentSegmentStopSignal = nil
                self.activeBatchStopSignal = nil
                self.isTranscribingOnPhone = false
                self.phoneTranscriptionProgress.removeAll()
                self.healOrphanedTranscribingStates()
                Task { await self.tinyASR.unloadModels() }
                if self.phonePendingTranscriptionCount > 0 {
                    self.scheduleBackgroundTranscriptionTask()
                }
                if bgTaskID != .invalid {
                    UIApplication.shared.endBackgroundTask(bgTaskID)
                }
            }

            while !batchStop.isStopped {
                guard let nextID = self.nextPendingPhoneConversationID() else {
                    break
                }
                await self.runSinglePhoneConversation(id: nextID, batchStop: batchStop)
            }
        }
        transcriptionLoopTask = loopTask
        await loopTask.value
    }

    /// Promotes any active or pending on-iPhone transcription to foreground P-core speed when the app becomes active.
    public func promotePhoneTranscriptionToForeground() {
        guard OnDeviceTinyASRService.isAvailable else { return }
        let wasBackground = transcriptionDesiredBackground
        transcriptionDesiredBackground = false

        if transcriptionLoopTask != nil {
            if wasBackground {
                // Abort the current slow 1-thread background chunk so it immediately restarts at full foreground P-core speed.
                currentSegmentStopSignal?.trigger()
            }
            return
        }

        healOrphanedTranscribingStates()
        if hasPendingPhoneTranscription {
            Task { await transcribePendingPhoneConversations(isBackground: false) }
        }
    }

    /// Called when the app moves to `.background`: switches subsequent segments to low-RAM background mode
    /// and schedules a `BGProcessingTask` fallback if work remains.
    public func handleDidEnterBackground() {
        transcriptionDesiredBackground = true
        scheduleBackgroundTranscriptionTask()
    }

    /// Prioritizes a specific On-iPhone conversation (e.g. when the user opens it in `TranscriptDetailView`),
    /// cleanly pausing any different conversation at the next 2-second chunk without losing its progress.
    public func prioritizePhoneConversation(id: UUID, isBackground: Bool = false) {
        guard OnDeviceTinyASRService.isAvailable else { return }
        guard let idx = phoneConversations.firstIndex(where: { $0.id == id }) else { return }
        guard !phoneConversations[idx].transcriptionState.isFinished else { return }

        prioritizedPhoneConversationID = id
        if !isBackground {
            transcriptionDesiredBackground = false
        }
        if let activeID = activeTranscriptionConversationID, activeID != id {
            // Pause the other conversation cleanly within <200 ms so the tapped one starts immediately.
            currentSegmentStopSignal?.trigger()
        }
        if transcriptionLoopTask == nil {
            Task { await transcribePendingPhoneConversations(isBackground: isBackground) }
        }
    }

    /// Transcribes (or force re-transcribes) a single On-iPhone conversation locally on tap, retry, or language override.
    public func transcribePhoneConversation(
        id: UUID,
        languageOverride: PhoneTranscriptionLanguageOverride = .auto,
        isBackground: Bool = false,
        forceRestart: Bool = false
    ) async {
        guard OnDeviceTinyASRService.isAvailable else { return }
        guard let idx = phoneConversations.firstIndex(where: { $0.id == id }) else { return }

        let shouldReset = forceRestart
            || languageOverride != .auto
            || {
                if case .failed = phoneConversations[idx].transcriptionState { return true }
                return false
            }()

        if shouldReset {
            phoneConversations[idx].transcribedSegmentIDs = []
            phoneConversations[idx].utterances = []
            phoneConversations[idx].transcriptionState = .pending
            phoneConversations[idx].updatedAt = Date()
            pendingLanguageOverrides[id] = languageOverride
            savePhoneLibrary()
        } else if case .completed = phoneConversations[idx].transcriptionState {
            // Explicit re-transcribe on an already-completed conversation with `.auto`.
            phoneConversations[idx].transcribedSegmentIDs = []
            phoneConversations[idx].utterances = []
            phoneConversations[idx].transcriptionState = .pending
            phoneConversations[idx].updatedAt = Date()
            pendingLanguageOverrides[id] = .auto
            savePhoneLibrary()
        }

        prioritizedPhoneConversationID = id
        if !isBackground {
            transcriptionDesiredBackground = false
        }
        if let activeID = activeTranscriptionConversationID {
            if activeID != id || shouldReset {
                currentSegmentStopSignal?.trigger()
            }
        }
        await transcribePendingPhoneConversations(isBackground: isBackground)
    }

    private var hasPendingPhoneTranscription: Bool {
        phoneConversations.contains { conv in
            if case .pending = conv.transcriptionState { return true }
            return false
        }
    }

    private func healOrphanedTranscribingStates() {
        var changed = false
        for i in phoneConversations.indices {
            if case .transcribing = phoneConversations[i].transcriptionState,
               activeTranscriptionConversationID != phoneConversations[i].id {
                phoneConversations[i].transcriptionState = .pending
                changed = true
            }
        }
        if changed { savePhoneLibrary() }
    }

    /// Picks the next `.pending` conversation: prioritized conversation first, otherwise shortest remaining duration first (SJF).
    private func nextPendingPhoneConversationID() -> UUID? {
        if let prio = prioritizedPhoneConversationID,
           let conv = phoneConversations.first(where: { $0.id == prio }) {
            if case .pending = conv.transcriptionState {
                return prio
            }
            if conv.transcriptionState.isFinished {
                prioritizedPhoneConversationID = nil
            }
        }

        let pending = phoneConversations.filter {
            if case .pending = $0.transcriptionState { return true }
            return false
        }
        guard !pending.isEmpty else { return nil }

        return pending.min { lhs, rhs in
            let lDur = lhs.remainingTranscriptionDuration
            let rDur = rhs.remainingTranscriptionDuration
            if abs(lDur - rDur) > 1.0 {
                return lDur < rDur
            }
            return lhs.startedAt > rhs.startedAt
        }?.id
    }

    private func runSinglePhoneConversation(id: UUID, batchStop: TranscriptionStopSignal) async {
        guard let startIdx = phoneConversations.firstIndex(where: { $0.id == id }) else { return }

        let languageOverride = pendingLanguageOverrides.removeValue(forKey: id) ?? .auto
        activeTranscriptionConversationID = id
        defer {
            if activeTranscriptionConversationID == id {
                activeTranscriptionConversationID = nil
            }
            currentSegmentStopSignal = nil
            phoneTranscriptionProgress.removeValue(forKey: id)
        }

        phoneConversations[startIdx].transcriptionState = .transcribing
        savePhoneLibrary()

        let startedAtClock = CFAbsoluteTimeGetCurrent()
        var stickyModelKey: String? = nil
        var hadAnyError: Error? = nil
        var pausedOrPreempted = false

        while !batchStop.isStopped {
            // Yield immediately if the user tapped a different conversation.
            if let prio = prioritizedPhoneConversationID, prio != id,
               let prioConv = phoneConversations.first(where: { $0.id == prio }),
               case .pending = prioConv.transcriptionState {
                pausedOrPreempted = true
                break
            }

            guard let idx = phoneConversations.firstIndex(where: { $0.id == id }) else {
                // Conversation was deleted while transcribing.
                return
            }

            let conv = phoneConversations[idx]
            if case .pending = conv.transcriptionState {
                // Explicitly reset for force-restart / language override; let outer loop re-enter cleanly.
                pausedOrPreempted = true
                break
            }
            let totalSegments = conv.segments.count
            let pendingSegments = conv.pendingSegmentsForTranscription
            let completedCount = totalSegments - pendingSegments.count

            guard let seg = pendingSegments.first else {
                break
            }

            phoneTranscriptionProgress[id] = PhoneTranscriptionProgress(
                completedSegments: completedCount,
                totalSegments: totalSegments,
                currentSegmentFraction: 0.0
            )

            let url = localAudioURL(for: seg)
            guard FileManager.default.fileExists(atPath: url.path) else {
                phoneConversations[idx].transcribedSegmentIDs.insert(seg.id)
                savePhoneLibrary()
                continue
            }

            let segStop = TranscriptionStopSignal()
            currentSegmentStopSignal = segStop
            let runInBackground = transcriptionDesiredBackground

            do {
                let outcome = try await tinyASR.transcribeSegment(
                    audioURL: url,
                    segment: seg,
                    languageOverride: languageOverride,
                    isBackground: runInBackground,
                    beamWidth: 1,
                    preferredModelKey: stickyModelKey,
                    shouldStop: { batchStop.isStopped || segStop.isStopped },
                    onProgress: { [weak self] frac in
                        Task { @MainActor [weak self] in
                            guard let self, self.activeTranscriptionConversationID == id else { return }
                            self.phoneTranscriptionProgress[id] = PhoneTranscriptionProgress(
                                completedSegments: completedCount,
                                totalSegments: totalSegments,
                                currentSegmentFraction: frac
                            )
                        }
                    }
                )

                guard let postIdx = phoneConversations.firstIndex(where: { $0.id == id }) else {
                    return
                }

                // Replace any stale utterances for this segment and merge chronologically.
                phoneConversations[postIdx].utterances.removeAll { $0.segmentID == seg.id }
                phoneConversations[postIdx].utterances.append(contentsOf: outcome.utterances)
                phoneConversations[postIdx].utterances.sort { $0.absoluteStart < $1.absoluteStart }
                phoneConversations[postIdx].transcribedSegmentIDs.insert(seg.id)

                if outcome.hasSpeech {
                    phoneConversations[postIdx].languageIdentifier = outcome.languageLabel
                } else if phoneConversations[postIdx].languageIdentifier == "tinyasr" {
                    phoneConversations[postIdx].languageIdentifier = outcome.languageLabel
                }

                if let key = outcome.detectedModelKey {
                    stickyModelKey = key
                }

                if !phoneConversations[postIdx].isCustomTitle, !phoneConversations[postIdx].utterances.isEmpty {
                    phoneConversations[postIdx].title = ConversationOrganizer.generateTitle(
                        startedAt: phoneConversations[postIdx].startedAt,
                        utterances: phoneConversations[postIdx].utterances
                    )
                }

                phoneConversations[postIdx].updatedAt = Date()
                phoneTranscriptionProgress[id] = PhoneTranscriptionProgress(
                    completedSegments: phoneConversations[postIdx].segments.count - phoneConversations[postIdx].pendingSegmentsForTranscription.count,
                    totalSegments: phoneConversations[postIdx].segments.count,
                    currentSegmentFraction: 0.0
                )
                savePhoneLibrary()
            } catch is CancellationError {
                // Clean interruption from background expiration, foreground promotion, or user preemption.
                if batchStop.isStopped {
                    pausedOrPreempted = true
                    break
                }
                // Check if user prioritized another conversation; if not (e.g. foreground promotion),
                // keep going on this same conversation!
                if let prio = prioritizedPhoneConversationID, prio != id {
                    pausedOrPreempted = true
                    break
                }
                // Otherwise (foreground promotion or reset), loop immediately to re-evaluate this conversation.
                if let curIdx = phoneConversations.firstIndex(where: { $0.id == id }),
                   case .pending = phoneConversations[curIdx].transcriptionState {
                    pausedOrPreempted = true
                    break
                }
                continue
            } catch {
                hadAnyError = error
                break
            }
        }

        guard let finalIdx = phoneConversations.firstIndex(where: { $0.id == id }) else { return }

        if let error = hadAnyError {
            phoneConversations[finalIdx].transcriptionState = .failed(error.localizedDescription)
            phoneConversations[finalIdx].updatedAt = Date()
            savePhoneLibrary()
            store.appendDiagnostic("On-iPhone tinyasr failed: \(error.localizedDescription)")
            return
        }

        if batchStop.isStopped || pausedOrPreempted || !phoneConversations[finalIdx].pendingSegmentsForTranscription.isEmpty {
            phoneConversations[finalIdx].transcriptionState = .pending
            phoneConversations[finalIdx].updatedAt = Date()
            savePhoneLibrary()
            return
        }

        let elapsed = CFAbsoluteTimeGetCurrent() - startedAtClock
        phoneConversations[finalIdx].transcriptionState = .completed
        phoneConversations[finalIdx].updatedAt = Date()
        if prioritizedPhoneConversationID == id {
            prioritizedPhoneConversationID = nil
        }
        if !phoneConversations[finalIdx].isCustomTitle {
            phoneConversations[finalIdx].title = ConversationOrganizer.generateTitle(
                startedAt: phoneConversations[finalIdx].startedAt,
                utterances: phoneConversations[finalIdx].utterances
            )
        }
        savePhoneLibrary()
        let label = phoneConversations[finalIdx].languageIdentifier
        let lineCount = phoneConversations[finalIdx].utterances.count
        let segCount = phoneConversations[finalIdx].segments.count
        store.appendDiagnostic(
            String(
                format: "On-iPhone tinyasr (%@): \"%@\" (%d clip(s), %d lines in %.1fs)",
                label,
                phoneConversations[finalIdx].title,
                segCount,
                lineCount,
                elapsed
            )
        )
        statusBanner = "Transcribed on iPhone (\(label))"
    }

    public func scheduleBackgroundTranscriptionTask() {
        guard OnDeviceTinyASRService.isAvailable, phonePendingTranscriptionCount > 0 else { return }
        let request = BGProcessingTaskRequest(identifier: Self.backgroundTranscribeTaskIdentifier)
        request.requiresNetworkConnectivity = false
        request.requiresExternalPower = false
        try? BGTaskScheduler.shared.submit(request)
    }

    public func handleBackgroundProcessingTask(_ task: BGProcessingTask) {
        let stopSignal = TranscriptionStopSignal()
        task.expirationHandler = { [weak self] in
            stopSignal.trigger()
            Task { @MainActor [weak self] in
                self?.currentSegmentStopSignal?.trigger()
                self?.scheduleBackgroundTranscriptionTask()
            }
        }
        Task { @MainActor in
            await self.transcribePendingPhoneConversations(isBackground: true, externalStopSignal: stopSignal)
            if !stopSignal.isStopped && self.phoneKeptWaitingCount > 0 {
                await self.uploadKeptPhoneConversationsToMac()
            }
            task.setTaskCompleted(success: !stopSignal.isStopped)
        }
    }

    private func ingestSegmentIntoPhoneTriage(_ metadata: AudioSegmentMetadata) {
        let wasActiveID = activeTranscriptionConversationID
        let (convID, isNew) = ConversationOrganizer.ingestSegment(
            metadata,
            into: &phoneConversations,
            mergeGapSeconds: settings.conversationMergeGapSeconds,
            defaultLanguage: "tinyasr"
        )
        if let idx = phoneConversations.firstIndex(where: { $0.id == convID }), isNew {
            if wasActiveID == convID {
                // Keep `.transcribing` — the active loop will seamlessly pick up the new un-transcribed segment.
                phoneConversations[idx].transcriptionState = .transcribing
            } else {
                phoneConversations[idx].transcriptionState = .pending
            }
        }
        savePhoneLibrary()
        refreshRelayStats()
        if isNew {
            let inBackground = UIApplication.shared.applicationState != .active
            statusBanner = "Received clip from Watch — transcribing on iPhone"
            if inBackground {
                scheduleBackgroundTranscriptionTask()
            }
            if transcriptionLoopTask == nil {
                Task {
                    await transcribePendingPhoneConversations(isBackground: inBackground)
                }
            }
        }
    }

    private func loadPhoneLibrary() {
        guard let data = try? Data(contentsOf: phoneLibraryFileURL),
              let decoded = try? SyncProtocol.makeJSONDecoder().decode([ConversationRecord].self, from: data) else {
            return
        }
        phoneConversations = decoded.sorted { $0.startedAt > $1.startedAt }
        // Reset any interrupted `.transcribing` state from a prior process kill back to `.pending`.
        var changed = false
        for i in phoneConversations.indices {
            if case .transcribing = phoneConversations[i].transcriptionState {
                phoneConversations[i].transcriptionState = .pending
                changed = true
            }
        }
        if changed { savePhoneLibrary() }
    }

    private func savePhoneLibrary() {
        guard let data = try? SyncProtocol.makeJSONEncoder().encode(phoneConversations) else { return }
        try? data.write(to: phoneLibraryFileURL, options: .atomic)
        LocalNetworkPolicy.excludeFromBackup(url: phoneLibraryFileURL)
    }

    private func reconcileOrphanedSegmentsIntoPhoneLibrary() {
        guard settings.preferPhoneTriage else { return }
        let knownSegIDs = Set(phoneConversations.flatMap { $0.segments.map(\.id) })
        let orphans = store.pendingSegments().filter { !knownSegIDs.contains($0.id) }
        guard !orphans.isEmpty else { return }
        for seg in orphans {
            _ = ConversationOrganizer.ingestSegment(
                seg,
                into: &phoneConversations,
                mergeGapSeconds: settings.conversationMergeGapSeconds,
                defaultLanguage: "tinyasr"
            )
        }
        savePhoneLibrary()
    }

    private func installMemoryWarningObserver() {
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.tinyASR.unloadModels()
            }
        }
    }

    // MARK: - Mac Transcript Library & Review

    public func refreshConversations() async {
        guard settings.isSyncConfigured else {
            libraryError = nil
            return
        }
        guard !isLoadingLibrary else { return }
        isLoadingLibrary = true
        defer { isLoadingLibrary = false }

        guard let target = await resolveMacTarget() else {
            libraryError = "Mac app not reachable on local Wi-Fi or Tailscale."
            return
        }

        do {
            let response = try await client.fetchConversations(
                host: target.host,
                port: target.port,
                pairingToken: settings.pairingToken
            )
            conversations = response.conversations.sorted { $0.startedAt > $1.startedAt }
            totalMacAudioBytes = response.totalAudioBytes
            connectedMacName = response.serverHostName
            lastLibrarySyncAt = Date()
            libraryError = nil
        } catch {
            cachedReachableMac = nil
            libraryError = friendlyLibraryError(error)
        }
    }

    public func refreshConversation(id: UUID) async {
        guard settings.isSyncConfigured else { return }
        guard let target = await resolveMacTarget() else {
            libraryError = "Mac app not reachable on local Wi-Fi or Tailscale."
            return
        }

        do {
            let updated = try await client.fetchConversation(
                id: id,
                host: target.host,
                port: target.port,
                pairingToken: settings.pairingToken
            )
            if let idx = conversations.firstIndex(where: { $0.id == id }) {
                conversations[idx] = updated
            } else {
                conversations.insert(updated, at: 0)
                conversations.sort { $0.startedAt > $1.startedAt }
            }
            totalMacAudioBytes = conversations.reduce(0) { $0 + $1.totalAudioBytes }
            lastLibrarySyncAt = Date()
            libraryError = nil
        } catch LocalSyncClient.SyncError.httpError(404, _) {
            conversations.removeAll { $0.id == id }
            totalMacAudioBytes = conversations.reduce(0) { $0 + $1.totalAudioBytes }
        } catch {
            cachedReachableMac = nil
            libraryError = friendlyLibraryError(error)
        }
    }

    @discardableResult
    public func setReviewStatus(id: UUID, status: ReviewStatus) async -> Bool {
        guard settings.isSyncConfigured else { return false }
        mutatingConversationIDs.insert(id)
        defer { mutatingConversationIDs.remove(id) }

        guard let target = await resolveMacTarget() else {
            libraryError = "Mac app not reachable on local Wi-Fi or Tailscale."
            return false
        }

        do {
            let updated = try await client.updateReviewStatus(
                conversationID: id,
                status: status,
                host: target.host,
                port: target.port,
                pairingToken: settings.pairingToken
            )
            if let idx = conversations.firstIndex(where: { $0.id == id }) {
                conversations[idx] = updated
            }
            libraryError = nil
            return true
        } catch {
            cachedReachableMac = nil
            libraryError = friendlyLibraryError(error)
            return false
        }
    }

    @discardableResult
    public func deleteConversation(id: UUID) async -> Bool {
        guard settings.isSyncConfigured else { return false }
        mutatingConversationIDs.insert(id)
        defer { mutatingConversationIDs.remove(id) }

        guard let target = await resolveMacTarget() else {
            libraryError = "Mac app not reachable on local Wi-Fi or Tailscale."
            return false
        }

        do {
            _ = try await client.deleteConversation(
                id: id,
                host: target.host,
                port: target.port,
                pairingToken: settings.pairingToken
            )
            conversations.removeAll { $0.id == id }
            totalMacAudioBytes = conversations.reduce(0) { $0 + $1.totalAudioBytes }
            libraryError = nil
            return true
        } catch LocalSyncClient.SyncError.httpError(404, _) {
            conversations.removeAll { $0.id == id }
            totalMacAudioBytes = conversations.reduce(0) { $0 + $1.totalAudioBytes }
            libraryError = nil
            return true
        } catch {
            cachedReachableMac = nil
            libraryError = friendlyLibraryError(error)
            return false
        }
    }

    public func fetchSegmentAudio(segmentID: UUID) async throws -> Data {
        guard let target = await resolveMacTarget() else {
            throw LocalSyncClient.SyncError.httpError(0, "Mac app not reachable on local Wi-Fi or Tailscale.")
        }
        return try await client.fetchSegmentAudio(
            segmentID: segmentID,
            host: target.host,
            port: target.port,
            pairingToken: settings.pairingToken
        )
    }

    private func resolveMacTarget() async -> DiscoveredMacServer? {
        if let cached = cachedReachableMac {
            return cached
        }
        let resolved = await resolveReachableMac()
        if let resolved {
            cachedReachableMac = resolved
            connectedMacName = resolved.name
        }
        return resolved
    }

    private func friendlyLibraryError(_ error: Error) -> String {
        if case let LocalSyncClient.SyncError.httpError(code, _) = error {
            switch code {
            case 401:
                return "Pairing token rejected by Mac. Check the token in Setup."
            case 404:
                return "Your Mac app needs an update to share transcripts with iPhone."
            default:
                break
            }
        }
        return error.localizedDescription
    }

    public func refreshRelayStats() {
        if settings.preferPhoneTriage {
            let kept = phoneConversations.filter { $0.reviewStatus == .kept }
            relayQueueCount = kept.reduce(0) { $0 + $1.segments.count }
            relayQueueBytes = kept.reduce(0) { $0 + $1.totalAudioBytes }
        } else {
            let pending = store.pendingSegments()
            relayQueueCount = pending.count
            relayQueueBytes = pending.reduce(0) { $0 + $1.fileSizeBytes }
        }
    }

    private func resolveReachableMac() async -> DiscoveredMacServer? {
        var candidates: [(host: String, port: UInt16)] = []
        let primary = settings.macHost.trimmingCharacters(in: .whitespacesAndNewlines)
        if !primary.isEmpty { candidates.append((primary, settings.macPort)) }
        for fb in settings.macFallbackHosts {
            let cleaned = fb.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty && !cleaned.hasPrefix("169.254.") && !candidates.contains(where: { $0.host == cleaned }) {
                candidates.append((cleaned, settings.macPort))
            }
        }
        for peer in discoveredMacs where !candidates.contains(where: { $0.host == peer.host }) {
            candidates.append((peer.host, peer.port))
        }

        let probeClient = LocalSyncClient(timeout: 4, allowsCellularAccess: true)
        let valid = candidates.filter { LocalNetworkPolicy.isLocalOnlyHost($0.host) }
        return await withTaskGroup(of: (DiscoveredMacServer, [String]?)?.self) { group in
            for item in valid {
                group.addTask {
                    if let health = try? await probeClient.checkHealth(host: item.host, port: item.port), health.ok {
                        let server = DiscoveredMacServer(name: health.hostName, host: item.host, port: item.port)
                        return (server, health.localIPs)
                    }
                    return nil
                }
            }
            for await found in group {
                if let (server, ips) = found {
                    group.cancelAll()
                    if let ips, !ips.isEmpty {
                        self.settings.macFallbackHosts = ips
                    }
                    return server
                }
            }
            return nil
        }
    }

    /// Requests a live Watch status snapshot ONLY if the Watch app is currently reachable
    /// (zero wakeups when Watch is asleep; automatic checks are throttled to once per 30s).
    public func requestWatchStatus(force: Bool = false) {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated, session.isReachable else { return }
        let now = Date()
        if !force && now.timeIntervalSince(lastWatchStatusPollAt) < 30 {
            return
        }
        guard !isCheckingWatchStatus else { return }
        lastWatchStatusPollAt = now
        isCheckingWatchStatus = true

        session.sendMessage(
            ["command": "getWatchStatus"],
            replyHandler: { [weak self] reply in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.isCheckingWatchStatus = false
                    self.applyWatchStatusPayload(reply)
                }
            },
            errorHandler: { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.isCheckingWatchStatus = false
                }
            }
        )
    }

    /// Asks the Watch to sync its queued recordings immediately (live message when reachable,
    /// or queued via applicationContext for the Watch's next wake when sleeping).
    public func requestWatchSyncNow() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated else {
            statusBanner = "Apple Watch session not active"
            return
        }
        guard !isRequestingWatchSync else { return }

        if session.isReachable {
            isRequestingWatchSync = true
            statusBanner = "Asking Watch to sync queued clips…"
            session.sendMessage(
                ["command": "syncNow"],
                replyHandler: { [weak self] reply in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.isRequestingWatchSync = false
                        self.applyWatchStatusPayload(reply)
                        await self.relayPendingToMac()
                        await self.refreshConversations()
                    }
                },
                errorHandler: { [weak self] error in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.isRequestingWatchSync = false
                        self.queueWatchSyncViaContext(session: session)
                        self.statusBanner = "Watch busy (\(error.localizedDescription)); sync queued"
                    }
                }
            )
        } else {
            queueWatchSyncViaContext(session: session)
        }
    }

    private func queueWatchSyncViaContext(session: WCSession) {
        do {
            let settingsData = try SyncProtocol.makeJSONEncoder().encode(settings)
            try session.updateApplicationContext([
                "settingsJSON": settingsData,
                "syncRequestID": Date().timeIntervalSince1970
            ])
            statusBanner = "Queued sync request for Watch's next wake"
        } catch {
            statusBanner = "Could not queue Watch sync: \(error.localizedDescription)"
        }
    }

    /// Toggles Apple Watch recording mode (Start if currently idle/paused/error/unknown, Stop if monitoring)
    /// triggered by long-pressing the Watch Status card on iPhone.
    public func toggleWatchMonitoring() {
        let shouldStop = (watchStatus?.mode.isMonitoring == true)
        setWatchMonitoring(active: !shouldStop)
    }

    public func setWatchMonitoring(active: Bool) {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated else {
            watchControlNotice = "Apple Watch session not active yet."
            return
        }
        guard !isTogglingWatchMonitoring else { return }

        let command = active ? "startMonitoring" : "stopMonitoring"
        let contextCmd = active ? "start" : "stop"
        watchControlNotice = nil

        if session.isReachable {
            isTogglingWatchMonitoring = true
            statusBanner = active ? "Starting monitoring on Watch…" : "Stopping monitoring on Watch…"
            session.sendMessage(
                ["command": command],
                replyHandler: { [weak self] reply in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.isTogglingWatchMonitoring = false
                        self.applyWatchStatusPayload(reply)
                        let succeeded = (reply["remoteCommandSuccess"] as? Bool) ?? true
                        let message = reply["remoteCommandMessage"] as? String
                        let feedback = UINotificationFeedbackGenerator()
                        if succeeded {
                            self.watchControlNotice = nil
                            self.statusBanner = active ? "Apple Watch monitoring started" : "Apple Watch monitoring stopped"
                            feedback.notificationOccurred(.success)
                        } else {
                            self.watchControlNotice = message ?? "Could not change Watch recording state."
                            self.statusBanner = self.watchControlNotice ?? self.statusBanner
                            feedback.notificationOccurred(.warning)
                        }
                    }
                },
                errorHandler: { [weak self] error in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.isTogglingWatchMonitoring = false
                        self.queueWatchControlViaContext(session: session, command: contextCmd, active: active, fallbackReason: error.localizedDescription)
                    }
                }
            )
        } else {
            queueWatchControlViaContext(session: session, command: contextCmd, active: active, fallbackReason: nil)
        }
    }

    private func queueWatchControlViaContext(session: WCSession, command: String, active: Bool, fallbackReason: String?) {
        do {
            let settingsData = try SyncProtocol.makeJSONEncoder().encode(settings)
            try session.updateApplicationContext([
                "settingsJSON": settingsData,
                "remoteControlCommand": command,
                "remoteControlID": Date().timeIntervalSince1970
            ])
            let action = active ? "Start" : "Stop"
            watchControlNotice = active
                ? "Watch is asleep — queued Start. Open WatchRecorder on Watch to activate the mic."
                : "Watch is asleep — queued Stop for its next wake."
            statusBanner = fallbackReason == nil
                ? "Queued \(action) for Apple Watch"
                : "Watch unreachable; queued \(action)"
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
        } catch {
            watchControlNotice = "Could not send \(active ? "start" : "stop") command: \(error.localizedDescription)"
            UINotificationFeedbackGenerator().notificationOccurred(.error)
        }
    }

    private func applyWatchStatusPayload(_ payload: [String: Any]) {
        guard let data = payload["watchStatusJSON"] as? Data,
              let incoming = try? SyncProtocol.makeJSONDecoder().decode(WatchStatusSnapshot.self, from: data) else {
            return
        }
        if let current = watchStatus, incoming.updatedAt < current.updatedAt {
            return
        }
        watchStatus = incoming
        Self.saveCachedWatchStatus(incoming)
    }

    private static func loadCachedWatchStatus() -> WatchStatusSnapshot? {
        guard let data = UserDefaults.standard.data(forKey: watchStatusDefaultsKey) else { return nil }
        return try? SyncProtocol.makeJSONDecoder().decode(WatchStatusSnapshot.self, from: data)
    }

    private static func saveCachedWatchStatus(_ snapshot: WatchStatusSnapshot) {
        if let data = try? SyncProtocol.makeJSONEncoder().encode(snapshot) {
            UserDefaults.standard.set(data, forKey: watchStatusDefaultsKey)
        }
    }

    private func activateWatchConnectivity() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        session.delegate = self
        session.activate()
    }

    private func refreshWatchFlags(_ session: WCSession) {
        watchPaired = session.isPaired
        watchAppInstalled = session.isWatchAppInstalled
        watchReachable = session.isReachable
    }
}

extension CompanionSyncModel: WCSessionDelegate {
    nonisolated public func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {
        let received = activationState == .activated ? session.receivedApplicationContext : [:]
        Task { @MainActor in
            self.refreshWatchFlags(session)
            if !received.isEmpty {
                self.applyWatchStatusPayload(received)
            }
            if session.isReachable {
                self.requestWatchStatus(force: false)
            }
            if self.relayQueueCount > 0 {
                await self.relayPendingToMac()
            }
        }
    }

    nonisolated public func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        Task { @MainActor in
            self.applyWatchStatusPayload(applicationContext)
        }
    }

    nonisolated public func sessionDidBecomeInactive(_ session: WCSession) {}

    nonisolated public func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
    }

    nonisolated public func sessionWatchStateDidChange(_ session: WCSession) {
        Task { @MainActor in
            self.refreshWatchFlags(session)
        }
    }

    nonisolated public func sessionReachabilityDidChange(_ session: WCSession) {
        let reachable = session.isReachable
        Task { @MainActor in
            self.refreshWatchFlags(session)
            if reachable {
                self.requestWatchStatus(force: false)
            }
        }
    }

    nonisolated public func session(_ session: WCSession, didReceive file: WCSessionFile) {
        guard let encodedMeta = file.metadata?["metadataBase64"] as? String,
              let meta = try? SyncProtocol.decodeMetadataHeader(encodedMeta),
              let data = try? Data(contentsOf: file.fileURL) else {
            store.appendDiagnostic("Received WatchConnectivity file with missing/invalid metadata")
            return
        }
        do {
            try store.saveSegment(audioData: data, metadata: meta)
            var savedMeta = meta
            savedMeta.fileSizeBytes = Int64(data.count)
            savedMeta.sha256 = LocalNetworkPolicy.sha256Hex(of: data)
            store.appendDiagnostic("Received clip \(meta.id.uuidString.prefix(8)) (\(data.count) bytes) from Apple Watch")
            Task { @MainActor in
                if self.settings.preferPhoneTriage {
                    self.ingestSegmentIntoPhoneTriage(savedMeta)
                } else {
                    self.refreshRelayStats()
                    self.statusBanner = "Received clip from Watch — relaying to Mac"
                    await self.relayPendingToMac()
                }
            }
        } catch {
            store.appendDiagnostic("Relay save failed: \(error.localizedDescription)")
            Task { @MainActor in
                self.statusBanner = "Relay save failed: \(error.localizedDescription)"
            }
        }
    }
}
