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

    public static var backgroundMacSyncTaskIdentifier: String {
        let bundleID = Bundle.main.bundleIdentifier ?? "com.example.WatchRecorder"
        return "\(bundleID).macsync"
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
    @Published public private(set) var isPhoneCharging: Bool = false
    @Published public private(set) var isTranscribingOnPhone: Bool = false
    @Published public private(set) var phoneTranscriptionProgress: [UUID: PhoneTranscriptionProgress] = [:]
    @Published public private(set) var statusBanner: String = "Local-only mode active"
    @Published public private(set) var connectionStatus: String?

    /// Local on-iPhone conversations received from Watch for instant `tinyasr` triage.
    /// - `.unreviewed`: stays on iPhone until user Deletes or taps "Keep for Mac".
    /// - `.kept`: queued to upload to Mac for full Whisper Large v3 Turbo transcription.
    @Published public private(set) var phoneConversations: [ConversationRecord] = []
    @Published public private(set) var uploadedToMacSegmentIDs: Set<UUID> = []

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
    private let macSyncStateFileURL: URL
    private var macConversationIDBySegmentID: [UUID: UUID] = [:]
    private var pendingMacDeleteConversationIDs: Set<UUID> = []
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
    private var batteryStateObserver: NSObjectProtocol?
    private var pendingAutoUploadToMacRequested: Bool = false
    private var pendingIncludeUnreviewedUpload: Bool = false
    private static let watchStatusDefaultsKey = "WatchRecorder.LastWatchStatus.v1"

    /// True whenever either iPhone or Apple Watch is plugged in / charging.
    public var isAnyDeviceCharging: Bool {
        isPhoneCharging || (watchStatus?.isCharging == true)
    }

    /// True when iPhone should automatically upload all pending Watch clips to Mac over Wi-Fi / Tailscale.
    public var shouldAutoUploadAllToMac: Bool {
        settings.autoSyncWhileCharging && isAnyDeviceCharging
    }

    public var phoneUnreviewedCount: Int {
        phoneConversations.filter { $0.reviewStatus == .unreviewed }.count
    }

    public var phoneKeptWaitingCount: Int {
        phoneConversations.filter { $0.reviewStatus == .kept && hasUnuploadedSegments($0) }.count
    }

    public var phoneUnuploadedConversationsCount: Int {
        phoneConversations.filter { hasUnuploadedSegments($0) }.count
    }

    public var phonePendingTranscriptionCount: Int {
        phoneConversations.filter { !$0.transcriptionState.isFinished }.count
    }

    public var totalPhoneAudioBytes: Int64 {
        phoneConversations.reduce(0) { $0 + $1.totalAudioBytes }
    }

    /// Mac conversation IDs that currently overlap an active on-iPhone conversation (still awaiting
    /// completed Mac Whisper transcription). Hidden from the Mac section so each recording appears once.
    public var hiddenMacConversationIDs: Set<UUID> {
        let phoneSegIDs = Set(phoneConversations.flatMap { $0.segments.map(\.id) })
        guard !phoneSegIDs.isEmpty else { return [] }
        var hidden: Set<UUID> = []
        for macConv in conversations {
            if macConv.segments.contains(where: { phoneSegIDs.contains($0.id) }) {
                hidden.insert(macConv.id)
            }
        }
        return hidden
    }

    public var visibleMacConversations: [ConversationRecord] {
        let hidden = hiddenMacConversationIDs
        return conversations.filter { !hidden.contains($0.id) }
    }

    public var unreviewedCount: Int {
        phoneUnreviewedCount + visibleMacConversations.filter { $0.reviewStatus == .unreviewed }.count
    }

    public var keptCount: Int {
        phoneConversations.filter { $0.reviewStatus == .kept }.count
            + visibleMacConversations.filter { $0.reviewStatus == .kept }.count
    }

    public var totalConversationsCount: Int {
        phoneConversations.count + visibleMacConversations.count
    }

    public func hasUnuploadedSegments(_ conv: ConversationRecord) -> Bool {
        conv.segments.contains { !uploadedToMacSegmentIDs.contains($0.id) }
    }

    public func isUploadedToMac(_ conv: ConversationRecord) -> Bool {
        !conv.segments.isEmpty && conv.segments.allSatisfy { uploadedToMacSegmentIDs.contains($0.id) }
    }

    public func matchingMacConversation(for phoneConv: ConversationRecord) -> ConversationRecord? {
        let segIDs = Set(phoneConv.segments.map(\.id))
        if let bySegment = conversations.first(where: { macConv in
            macConv.segments.contains(where: { segIDs.contains($0.id) })
        }) {
            return bySegment
        }
        for seg in phoneConv.segments {
            if let macID = macConversationIDBySegmentID[seg.id],
               let byID = conversations.first(where: { $0.id == macID }) {
                return byID
            }
        }
        return nil
    }

    public init(store: LocalSegmentStore = LocalSegmentStore(directoryName: "WatchRecorderRelayQueue")) {
        self.store = store
        self.phoneLibraryFileURL = store.baseDirectory.appendingPathComponent("phone-triage-library.json")
        self.macSyncStateFileURL = store.baseDirectory.appendingPathComponent("phone-mac-sync-state.json")
        self.settings = RecorderSettingsStore.load()
        self.watchStatus = Self.loadCachedWatchStatus()
        super.init()

        loadMacSyncState()
        loadPhoneLibrary()
        reconcileOrphanedSegmentsIntoPhoneLibrary()
        refreshRelayStats()
        installMemoryWarningObserver()
        installBatteryStateObserver()
        updatePhoneChargingState(autoTrigger: false)
        startBonjour()
        activateWatchConnectivity()

        if phonePendingTranscriptionCount > 0 && OnDeviceTinyASRService.isAvailable {
            Task { await transcribePendingPhoneConversations(isBackground: false) }
        }
        if shouldAutoUploadAllToMac && phoneUnuploadedConversationsCount > 0 {
            Task { await uploadPhoneConversationsToMac(includeUnreviewed: true) }
        } else if phoneKeptWaitingCount > 0 || !pendingMacDeleteConversationIDs.isEmpty {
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
        if let obs = batteryStateObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    public func updatePhoneChargingState(autoTrigger: Bool = true) {
        UIDevice.current.isBatteryMonitoringEnabled = true
        let state = UIDevice.current.batteryState
        let nowCharging = (state == .charging || state == .full)
        let becameCharging = !isPhoneCharging && nowCharging
        isPhoneCharging = nowCharging
        if autoTrigger && becameCharging && settings.autoSyncWhileCharging && phoneUnuploadedConversationsCount > 0 {
            store.appendDiagnostic("iPhone charging detected — auto-uploading \(phoneUnuploadedConversationsCount) conversation(s) to Mac")
            Task { await uploadPhoneConversationsToMac(includeUnreviewed: true) }
        }
    }

    private func installBatteryStateObserver() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        batteryStateObserver = NotificationCenter.default.addObserver(
            forName: UIDevice.batteryStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.updatePhoneChargingState(autoTrigger: true)
            }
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

    /// Uploads pending conversations to Mac over local Wi-Fi / Tailscale:
    /// - Uploads all conversations when Watch or iPhone is charging (or requested on demand).
    /// - Otherwise uploads Kept conversations only so unreviewed clips stay on iPhone for triage.
    public func relayPendingToMac() async {
        await uploadPhoneConversationsToMac(includeUnreviewed: shouldAutoUploadAllToMac || pendingAutoUploadToMacRequested)
    }

    /// On-demand user action: uploads all conversations currently on iPhone to Mac over Wi-Fi / Tailscale,
    /// and asks Watch to forward any remaining Watch clips straight through to Mac as well.
    public func uploadAllPhoneConversationsToMac() async {
        pendingAutoUploadToMacRequested = true
        if (watchStatus?.pendingSegmentCount ?? 0) > 0 {
            requestWatchSync(to: .mac)
        }
        await uploadPhoneConversationsToMac(includeUnreviewed: true)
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
    /// If any clips were already uploaded to Mac, also cancels the Mac transcription job
    /// and permanently deletes the matching recording on Mac (retrying automatically if Mac is offline).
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

        let removedSegIDs = Set(removed.segments.map(\.id))
        var macIDsToDelete: Set<UUID> = []
        for seg in removed.segments {
            if let mappedMacID = macConversationIDBySegmentID.removeValue(forKey: seg.id) {
                macIDsToDelete.insert(mappedMacID)
            }
            uploadedToMacSegmentIDs.remove(seg.id)
            let url = localAudioURL(for: seg)
            store.removeSegment(id: seg.id)
            try? FileManager.default.removeItem(at: url)
        }
        for macConv in conversations where macConv.segments.contains(where: { removedSegIDs.contains($0.id) }) {
            macIDsToDelete.insert(macConv.id)
        }

        if !macIDsToDelete.isEmpty {
            pendingMacDeleteConversationIDs.formUnion(macIDsToDelete)
            conversations.removeAll { macIDsToDelete.contains($0.id) }
            totalMacAudioBytes = conversations.reduce(0) { $0 + $1.totalAudioBytes }
        }

        savePhoneLibrary()
        saveMacSyncState()
        refreshRelayStats()

        if !macIDsToDelete.isEmpty {
            store.appendDiagnostic("Deleted on-iPhone conversation \"\(removed.title)\" and queued cancel/delete on Mac (\(macIDsToDelete.count) job(s))")
            statusBanner = "Deleted recording on iPhone & cancelling on Mac…"
            Task { await self.drainPendingMacDeletes() }
        } else {
            store.appendDiagnostic("Deleted on-iPhone conversation \"\(removed.title)\" (\(removed.segments.count) clip(s)) without sending to Mac")
            statusBanner = "Deleted recording on iPhone"
        }
    }

    /// Sends pending DELETE requests to Mac (cancelling any active Whisper job and deleting audio on Mac).
    public func drainPendingMacDeletes() async {
        guard !pendingMacDeleteConversationIDs.isEmpty, settings.isSyncConfigured else { return }
        guard let target = await resolveMacTarget() else {
            scheduleBackgroundMacSyncTask()
            return
        }
        let ids = Array(pendingMacDeleteConversationIDs)
        var deletedAny = false
        for macID in ids {
            do {
                _ = try await client.deleteConversation(
                    id: macID,
                    host: target.host,
                    port: target.port,
                    pairingToken: settings.pairingToken
                )
                pendingMacDeleteConversationIDs.remove(macID)
                conversations.removeAll { $0.id == macID }
                deletedAny = true
                store.appendDiagnostic("Cancelled & deleted Mac conversation \(macID.uuidString.prefix(8))")
            } catch LocalSyncClient.SyncError.httpError(404, _) {
                pendingMacDeleteConversationIDs.remove(macID)
                conversations.removeAll { $0.id == macID }
                deletedAny = true
            } catch {
                cachedReachableMac = nil
                store.appendDiagnostic("Mac cancel/delete deferred (\(macID.uuidString.prefix(8))): \(error.localizedDescription)")
                scheduleBackgroundMacSyncTask()
                break
            }
        }
        saveMacSyncState()
        if deletedAny {
            totalMacAudioBytes = conversations.reduce(0) { $0 + $1.totalAudioBytes }
            statusBanner = "Deleted recording on iPhone & Mac"
        }
    }

    /// Uploads all Kept On-iPhone conversations to Mac with SHA-256 verification.
    public func uploadKeptPhoneConversationsToMac() async {
        await uploadPhoneConversationsToMac(includeUnreviewed: false)
    }

    /// Uploads On-iPhone clips to Mac over local Wi-Fi / Tailscale with SHA-256 verification
    /// WITHOUT interrupting or removing local on-iPhone `tinyasr` transcription.
    /// Both iPhone (`tinyasr`) and Mac (`whisper.cpp`) always run; local iPhone copies are only
    /// pruned once Mac's Whisper transcription completes (or when the user deletes the recording).
    public func uploadPhoneConversationsToMac(includeUnreviewed: Bool) async {
        if includeUnreviewed {
            pendingIncludeUnreviewedUpload = true
        }
        guard !isRelaying else { return }

        await drainPendingMacDeletes()

        let initialIncludeAll = includeUnreviewed || pendingIncludeUnreviewedUpload || shouldAutoUploadAllToMac || pendingAutoUploadToMacRequested
        let hasWork = phoneConversations.contains { (initialIncludeAll || $0.reviewStatus == .kept) && hasUnuploadedSegments($0) }
        guard hasWork else {
            pendingIncludeUnreviewedUpload = false
            return
        }
        guard settings.isSyncConfigured else {
            let count = phoneConversations.filter { (initialIncludeAll || $0.reviewStatus == .kept) && hasUnuploadedSegments($0) }.count
            statusBanner = "\(count) conversation\(count == 1 ? "" : "s") waiting — configure Mac pairing in Setup"
            pendingIncludeUnreviewedUpload = false
            return
        }

        let stopSignal = TranscriptionStopSignal()
        let bgTaskID = UIApplication.shared.beginBackgroundTask(withName: "WatchRecorderUploadToMac") { [weak self] in
            stopSignal.trigger()
            Task { @MainActor [weak self] in
                self?.scheduleBackgroundMacSyncTask()
            }
        }
        isRelaying = true
        defer {
            isRelaying = false
            pendingIncludeUnreviewedUpload = false
            refreshRelayStats()
            if bgTaskID != .invalid {
                UIApplication.shared.endBackgroundTask(bgTaskID)
            }
        }

        var uploadedConversations = 0
        var uploadedSegments = 0
        var targetName = connectedMacName ?? "Mac"
        var hadFailure = false

        // Drain loop: re-check after each pass so clips arriving mid-upload from Watch are never stranded.
        while !stopSignal.isStopped {
            let uploadAll = includeUnreviewed || pendingIncludeUnreviewedUpload || shouldAutoUploadAllToMac || pendingAutoUploadToMacRequested
            let candidates = phoneConversations
                .filter { (uploadAll || $0.reviewStatus == .kept) && hasUnuploadedSegments($0) }
                .sorted { $0.startedAt < $1.startedAt }
            guard !candidates.isEmpty else { break }

            guard let target = await resolveMacTarget() else {
                hadFailure = true
                statusBanner = "\(candidates.count) conversation\(candidates.count == 1 ? "" : "s") on iPhone waiting for Mac (Wi-Fi / Tailscale)"
                store.appendDiagnostic("iPhone->Mac paused: Mac unreachable (\(candidates.count) conversation(s) waiting)")
                scheduleBackgroundMacSyncTask()
                break
            }
            targetName = target.name
            statusBanner = "Sending \(candidates.count) conversation\(candidates.count == 1 ? "" : "s") → \(target.name)…"

            var madeProgress = false
            for conv in candidates {
                if stopSignal.isStopped { break }
                // Re-verify the user didn't delete this conversation while earlier conversations uploaded.
                guard phoneConversations.contains(where: { $0.id == conv.id }) else { continue }

                var allSegmentsAccepted = true
                var lastMacConvID: UUID?
                var uploadedAnyInConv = false

                for seg in conv.segments {
                    if stopSignal.isStopped {
                        allSegmentsAccepted = false
                        break
                    }
                    // If user deleted this conversation mid-upload, stop uploading immediately.
                    guard phoneConversations.contains(where: { $0.id == conv.id }) else {
                        allSegmentsAccepted = false
                        break
                    }
                    if uploadedToMacSegmentIDs.contains(seg.id) {
                        continue
                    }
                    let url = localAudioURL(for: seg)
                    guard FileManager.default.fileExists(atPath: url.path) else {
                        uploadedToMacSegmentIDs.insert(seg.id)
                        continue
                    }
                    do {
                        let receipt = try await client.uploadSegment(
                            audioURL: url,
                            metadata: seg,
                            host: target.host,
                            port: target.port,
                            pairingToken: settings.pairingToken
                        )
                        // If the user deleted the conversation on iPhone while this HTTP POST was in flight,
                        // immediately queue a cancel/delete for the newly created/updated Mac conversation.
                        if !phoneConversations.contains(where: { $0.id == conv.id }) {
                            pendingMacDeleteConversationIDs.insert(receipt.conversationID)
                            saveMacSyncState()
                            Task { await self.drainPendingMacDeletes() }
                            allSegmentsAccepted = false
                            break
                        }
                        uploadedToMacSegmentIDs.insert(seg.id)
                        macConversationIDBySegmentID[seg.id] = receipt.conversationID
                        lastMacConvID = receipt.conversationID
                        uploadedSegments += 1
                        uploadedAnyInConv = true
                        madeProgress = true
                        saveMacSyncState()
                        refreshRelayStats()
                        store.appendDiagnostic("Sent clip \(seg.id.uuidString.prefix(8)) -> \(target.host):\(target.port) (Mac conv \(receipt.conversationID.uuidString.prefix(8)))")
                    } catch {
                        allSegmentsAccepted = false
                        hadFailure = true
                        cachedReachableMac = nil
                        statusBanner = "Mac upload paused: \(error.localizedDescription)"
                        store.appendDiagnostic("iPhone->Mac upload failed: \(error.localizedDescription)")
                        scheduleBackgroundMacSyncTask()
                        break
                    }
                }

                if uploadedAnyInConv && allSegmentsAccepted {
                    uploadedConversations += 1
                    if conv.reviewStatus == .kept, let macConvID = lastMacConvID {
                        _ = try? await client.updateReviewStatus(
                            conversationID: macConvID,
                            status: .kept,
                            host: target.host,
                            port: target.port,
                            pairingToken: settings.pairingToken
                        )
                    }
                }

                if hadFailure {
                    break
                }
            }

            if hadFailure || !madeProgress {
                break
            }
        }

        if phoneUnuploadedConversationsCount == 0 {
            pendingAutoUploadToMacRequested = false
        } else if stopSignal.isStopped || hadFailure {
            scheduleBackgroundMacSyncTask()
        }

        if uploadedSegments > 0 {
            let convWord = uploadedConversations == 1 ? "conversation" : "conversations"
            let clipWord = uploadedSegments == 1 ? "clip" : "clips"
            statusBanner = "Sent \(uploadedConversations) \(convWord) (\(uploadedSegments) \(clipWord)) to \(targetName) · keeping iPhone tinyasr until Mac finishes"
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
    /// and schedules background transcription + Mac sync tasks if work remains.
    public func handleDidEnterBackground() {
        transcriptionDesiredBackground = true
        scheduleBackgroundTranscriptionTask()
        scheduleBackgroundMacSyncTask()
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

    public func scheduleBackgroundMacSyncTask() {
        guard settings.isSyncConfigured else { return }
        let hasWork = !pendingMacDeleteConversationIDs.isEmpty
            || phoneKeptWaitingCount > 0
            || ((shouldAutoUploadAllToMac || pendingAutoUploadToMacRequested) && phoneUnuploadedConversationsCount > 0)
        guard hasWork else { return }
        let request = BGProcessingTaskRequest(identifier: Self.backgroundMacSyncTaskIdentifier)
        request.requiresNetworkConnectivity = true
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
            if !stopSignal.isStopped {
                let uploadAll = self.shouldAutoUploadAllToMac || self.pendingAutoUploadToMacRequested
                if uploadAll || self.phoneKeptWaitingCount > 0 {
                    await self.uploadPhoneConversationsToMac(includeUnreviewed: uploadAll)
                }
            }
            task.setTaskCompleted(success: !stopSignal.isStopped)
        }
    }

    public func handleBackgroundMacSyncTask(_ task: BGProcessingTask) {
        let stopSignal = TranscriptionStopSignal()
        task.expirationHandler = { [weak self] in
            stopSignal.trigger()
            Task { @MainActor [weak self] in
                self?.scheduleBackgroundMacSyncTask()
            }
        }
        Task { @MainActor in
            self.updatePhoneChargingState(autoTrigger: false)
            let uploadAll = self.shouldAutoUploadAllToMac || self.pendingAutoUploadToMacRequested
            await self.uploadPhoneConversationsToMac(includeUnreviewed: uploadAll)
            task.setTaskCompleted(success: !stopSignal.isStopped)
        }
    }

    private func ingestSegmentIntoPhoneTriage(
        _ metadata: AudioSegmentMetadata,
        watchCharging: Bool = false,
        autoUploadToMac: Bool = false
    ) {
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

        updatePhoneChargingState(autoTrigger: false)
        if autoUploadToMac {
            pendingAutoUploadToMacRequested = true
        }
        let shouldUploadNow = autoUploadToMac
            || (settings.autoSyncWhileCharging && (watchCharging || isPhoneCharging || watchStatus?.isCharging == true))

        let inBackground = UIApplication.shared.applicationState != .active
        if isNew {
            statusBanner = shouldUploadNow
                ? "Received clip from Watch — transcribing on iPhone & syncing to Mac"
                : "Received clip from Watch — transcribing on iPhone"
            if inBackground {
                scheduleBackgroundTranscriptionTask()
            }
            if transcriptionLoopTask == nil {
                Task {
                    await transcribePendingPhoneConversations(isBackground: inBackground)
                }
            }
        }

        if shouldUploadNow && phoneUnuploadedConversationsCount > 0 {
            if inBackground {
                scheduleBackgroundMacSyncTask()
            }
            Task {
                await uploadPhoneConversationsToMac(includeUnreviewed: true)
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

    private struct PhoneMacSyncState: Codable {
        var uploadedSegmentIDs: Set<UUID> = []
        var macConversationIDBySegmentID: [UUID: UUID] = [:]
        var pendingMacDeleteConversationIDs: Set<UUID> = []
    }

    private func loadMacSyncState() {
        guard let data = try? Data(contentsOf: macSyncStateFileURL),
              let state = try? SyncProtocol.makeJSONDecoder().decode(PhoneMacSyncState.self, from: data) else {
            return
        }
        uploadedToMacSegmentIDs = state.uploadedSegmentIDs
        macConversationIDBySegmentID = state.macConversationIDBySegmentID
        pendingMacDeleteConversationIDs = state.pendingMacDeleteConversationIDs
    }

    private func saveMacSyncState() {
        let state = PhoneMacSyncState(
            uploadedSegmentIDs: uploadedToMacSegmentIDs,
            macConversationIDBySegmentID: macConversationIDBySegmentID,
            pendingMacDeleteConversationIDs: pendingMacDeleteConversationIDs
        )
        guard let data = try? SyncProtocol.makeJSONEncoder().encode(state) else { return }
        try? data.write(to: macSyncStateFileURL, options: .atomic)
        LocalNetworkPolicy.excludeFromBackup(url: macSyncStateFileURL)
    }

    /// Removes local on-iPhone conversations ONLY once Mac's matching Whisper transcription
    /// has finished (`.completed`). While Mac is still queued or transcribing, the local iPhone
    /// `tinyasr` copy stays alive and readable so both iPhone and Mac transcription always work.
    private func prunePhoneConversationsAlreadyOnMac() {
        let completedMacSegmentIDs = Set(
            conversations
                .filter { $0.transcriptionState == .completed }
                .flatMap { $0.segments.map(\.id) }
        )
        guard !completedMacSegmentIDs.isEmpty else { return }
        var removedCount = 0
        phoneConversations.removeAll { conv in
            guard !conv.segments.isEmpty else { return false }
            let allCompletedOnMac = conv.segments.allSatisfy { completedMacSegmentIDs.contains($0.id) }
            if allCompletedOnMac {
                if activeTranscriptionConversationID == conv.id {
                    currentSegmentStopSignal?.trigger()
                }
                if prioritizedPhoneConversationID == conv.id {
                    prioritizedPhoneConversationID = nil
                }
                pendingLanguageOverrides.removeValue(forKey: conv.id)
                phoneTranscriptionProgress.removeValue(forKey: conv.id)
                for seg in conv.segments {
                    uploadedToMacSegmentIDs.remove(seg.id)
                    macConversationIDBySegmentID.removeValue(forKey: seg.id)
                    let url = localAudioURL(for: seg)
                    store.removeSegment(id: seg.id)
                    try? FileManager.default.removeItem(at: url)
                }
                removedCount += 1
            }
            return allCompletedOnMac
        }
        if removedCount > 0 {
            savePhoneLibrary()
            saveMacSyncState()
            refreshRelayStats()
            store.appendDiagnostic("Replaced \(removedCount) local iPhone draft(s) with completed Mac Whisper transcript(s)")
        }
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

        if !pendingMacDeleteConversationIDs.isEmpty {
            await drainPendingMacDeletes()
        }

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
            prunePhoneConversationsAlreadyOnMac()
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
        let unuploadedKept = phoneConversations
            .filter { $0.reviewStatus == .kept }
            .flatMap(\.segments)
            .filter { !uploadedToMacSegmentIDs.contains($0.id) }
        relayQueueCount = unuploadedKept.count
        relayQueueBytes = unuploadedKept.reduce(0) { $0 + $1.fileSizeBytes }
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

    public enum WatchSyncRequestTarget: String, Sendable {
        case mac
        case phone
    }

    public func requestWatchSyncNow() {
        requestWatchSync(to: .mac)
    }

    /// Asks the Watch to transfer its queued recordings to iPhone immediately.
    /// When `target == .mac`, iPhone also immediately forwards both existing iPhone clips and
    /// incoming Watch clips straight to Mac over local Wi-Fi / Tailscale.
    public func requestWatchSync(to target: WatchSyncRequestTarget) {
        if target == .mac {
            pendingAutoUploadToMacRequested = true
            if !phoneConversations.isEmpty {
                Task { await uploadPhoneConversationsToMac(includeUnreviewed: true) }
            }
        }

        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated else {
            statusBanner = "Apple Watch session not active"
            return
        }
        guard !isRequestingWatchSync else { return }

        let command = (target == .mac) ? "syncToMac" : "syncToPhone"
        let label = (target == .mac) ? "iPhone → Mac" : "iPhone"

        if session.isReachable {
            isRequestingWatchSync = true
            statusBanner = "Asking Watch to send to \(label)…"
            session.sendMessage(
                ["command": command],
                replyHandler: { [weak self] reply in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.isRequestingWatchSync = false
                        self.applyWatchStatusPayload(reply)
                        if target == .mac {
                            await self.uploadPhoneConversationsToMac(includeUnreviewed: true)
                            await self.refreshConversations()
                        }
                    }
                },
                errorHandler: { [weak self] error in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.isRequestingWatchSync = false
                        self.queueWatchSyncViaContext(session: session, target: target)
                        self.statusBanner = "Watch busy (\(error.localizedDescription)); queued sync to \(label)"
                    }
                }
            )
        } else {
            queueWatchSyncViaContext(session: session, target: target)
        }
    }

    private func queueWatchSyncViaContext(session: WCSession, target: WatchSyncRequestTarget) {
        do {
            let settingsData = try SyncProtocol.makeJSONEncoder().encode(settings)
            try session.updateApplicationContext([
                "settingsJSON": settingsData,
                "syncRequestID": Date().timeIntervalSince1970,
                "syncRequestTarget": target.rawValue
            ])
            statusBanner = "Queued Watch -> \(target == .mac ? "Mac" : "iPhone") sync for Watch's next wake"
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
        let wasCharging = watchStatus?.isCharging ?? false
        watchStatus = incoming
        Self.saveCachedWatchStatus(incoming)

        if incoming.isCharging && settings.autoSyncWhileCharging && phoneUnuploadedConversationsCount > 0 {
            if !wasCharging {
                store.appendDiagnostic("Watch charging status received — uploading \(phoneUnuploadedConversationsCount) conversation(s) from iPhone -> Mac")
            }
            Task { await self.uploadPhoneConversationsToMac(includeUnreviewed: true) }
        }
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
        let watchCharging = (file.metadata?["watchCharging"] as? Bool) ?? false
        let autoUploadToMac = (file.metadata?["autoUploadToMac"] as? Bool) ?? false
        do {
            try store.saveSegment(audioData: data, metadata: meta)
            var savedMeta = meta
            savedMeta.fileSizeBytes = Int64(data.count)
            savedMeta.sha256 = LocalNetworkPolicy.sha256Hex(of: data)
            store.appendDiagnostic("Received clip \(meta.id.uuidString.prefix(8)) (\(data.count) bytes) from Apple Watch (watchCharging=\(watchCharging), autoMac=\(autoUploadToMac))")
            Task { @MainActor in
                self.ingestSegmentIntoPhoneTriage(
                    savedMeta,
                    watchCharging: watchCharging,
                    autoUploadToMac: autoUploadToMac
                )
            }
        } catch {
            store.appendDiagnostic("Relay save failed: \(error.localizedDescription)")
            Task { @MainActor in
                self.statusBanner = "Relay save failed: \(error.localizedDescription)"
            }
        }
    }
}
