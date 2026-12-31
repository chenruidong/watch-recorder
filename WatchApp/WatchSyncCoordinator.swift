import Foundation
import WatchKit
import WatchConnectivity
import Combine

public enum WatchSyncDestination: String, Sendable {
    /// Upload directly from Watch -> Mac over local Wi-Fi / Tailscale (fallback to iPhone only if Mac unreachable).
    case macFirst
    /// Transfer from Watch -> iPhone via paced WatchConnectivity for instant on-iPhone `tinyasr` transcription.
    case phoneOnly
}

/// Handles zero-cloud Watch sync:
/// - Whenever charging (or on-demand Transfer to Mac): uploads directly Watch -> Mac over fast local Wi-Fi / Tailscale,
///   cancelling any redundant WatchConnectivity transfers for uploaded clips so the two paths never conflict.
/// - Off charger / on-demand Sync to iPhone (or fallback if Mac unreachable): streams clips 3-at-a-time via
///   WatchConnectivity to iPhone for instant on-iPhone `tinyasr` transcription.
@MainActor
public final class WatchSyncCoordinator: NSObject, ObservableObject {
    @Published public private(set) var isSyncing: Bool = false
    @Published public private(set) var isCharging: Bool = false
    @Published public private(set) var discoveredMacs: [DiscoveredMacServer] = []
    @Published public private(set) var lastSyncDate: Date?
    @Published public private(set) var syncStatusMessage: String = "Waiting for charger"
    @Published public private(set) var syncedSegmentsCount: Int = 0
    @Published public private(set) var inFlightRelayCount: Int = 0

    private let store: LocalSegmentStore
    private let client = LocalSyncClient(timeout: 20, allowsCellularAccess: true)
    private let browser = LocalMacBrowser()
    private weak var recorder: WatchAudioRecorder?
    private var batteryCheckTimer: Timer?
    private var batteryStateObserver: NSObjectProtocol?
    private var inFlightRelayIDs: Set<UUID> = []
    private var lastRelayProgressAt: Date = .distantPast
    private var isHandlingCharger: Bool = false
    private var statusPublishPolicy = WatchStatusPublishPolicy()
    private var lastHandledSyncRequestID: Double = 0
    private var lastHandledControlRequestID: Double = 0
    private var pendingRemoteStartExpiry: Date?

    /// Apple's WatchConnectivity daemon stalls when dozens of files are queued at once.
    /// Keeping a small sliding window (3 in flight) keeps transfers fast and responsive.
    private static let maxConcurrentRelayTransfers = 3
    private static let relayStallTimeoutSeconds: TimeInterval = 90

    public init(store: LocalSegmentStore, recorder: WatchAudioRecorder) {
        self.store = store
        self.recorder = recorder
        super.init()

        WKInterfaceDevice.current().isBatteryMonitoringEnabled = true
        updateChargingState(autoTrigger: false)
        activateWatchConnectivity()
        setupBrowserCallbacks()
        startChargingObserver()

        // Wire recorder events directly to charger sync and low-power iPhone status mirroring.
        recorder.onSegmentFinalized = { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.handleNewSegmentSaved()
            }
        }
        recorder.onChargerDetectedWhileMonitoring = { [weak self] in
            Task { @MainActor [weak self] in
                await self?.handleChargerConnected()
            }
        }
        recorder.onStateChanged = { [weak self] oldState, newState in
            Task { @MainActor [weak self] in
                self?.handleRecorderStateChanged(from: oldState, to: newState)
            }
        }
        recorder.onPeriodicStatusTick = { [weak self] in
            Task { @MainActor [weak self] in
                self?.publishWatchStatusIfNeeded(reason: .periodicHeartbeat)
            }
        }
    }

    deinit {
        batteryCheckTimer?.invalidate()
        if let obs = batteryStateObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        browser.stop()
    }

    public func updateChargingState(autoTrigger: Bool = true) {
        let device = WKInterfaceDevice.current()
        device.isBatteryMonitoringEnabled = true
        let nowCharging = (device.batteryState == .charging || device.batteryState == .full)
        let chargingChanged = (isCharging != nowCharging)
        let becameCharging = !isCharging && nowCharging
        isCharging = nowCharging

        if autoTrigger && becameCharging {
            Task { await handleChargerConnected() }
        } else if !nowCharging && !isSyncing {
            syncStatusMessage = "Syncs automatically on charger"
        }

        if chargingChanged {
            publishWatchStatusIfNeeded(reason: .chargingChanged)
        }
    }

    /// Called immediately when the Watch is placed on the charger (even while monitoring in background).
    public func handleChargerConnected() async {
        guard !isHandlingCharger else { return }
        isHandlingCharger = true
        defer { isHandlingCharger = false }

        isCharging = true
        syncStatusMessage = "On charger — syncing to Mac"
        store.appendDiagnostic("Charger connected (state=\(WKInterfaceDevice.current().batteryState.rawValue))")
        scheduleNextNighttimeRefresh()

        guard recorder?.settings.autoSyncWhileCharging == true else { return }

        let wasActive = (recorder?.state.isActive == true)
        if wasActive {
            // Finalize any open conversation FIRST, keeping AVAudioSession active until
            // upload or WatchConnectivity handoff finishes so watchOS doesn't suspend mid-sync.
            recorder?.finalizePendingSegmentKeepSessionAwake()
        }

        await syncNow(destination: .macFirst, triggeredByCharger: true)

        if wasActive {
            // Now that sync/handoff is finished or queued, release the microphone & audio session for charging.
            recorder?.stopMonitoring(reason: .manualStop)
        }
    }

    public func handleNewSegmentSaved() async {
        updateChargingState(autoTrigger: false)
        scheduleNextNighttimeRefresh()
        publishWatchStatusIfNeeded(reason: .segmentSaved)
        if isCharging && recorder?.settings.autoSyncWhileCharging == true {
            await handleChargerConnected()
        }
    }

    /// Runs a local sync pass:
    /// - `.macFirst` (always used on charger & on-demand Transfer to Mac): uploads Watch -> Mac over Wi-Fi first,
    ///   cancelling any matching in-flight WatchConnectivity transfers; falls back to Watch -> iPhone if Mac is unreachable.
    /// - `.phoneOnly` (used off-charger or on-demand Sync to iPhone): streams clips 3-at-a-time to iPhone for `tinyasr`.
    public func syncNow(
        destination: WatchSyncDestination? = nil,
        triggeredByCharger: Bool = false
    ) async {
        guard !isSyncing else { return }

        // If the user triggers Sync Now manually while a conversation is open, finalize it first.
        if !triggeredByCharger, case .recordingConversation = recorder?.state {
            recorder?.stopMonitoring(reason: .manualStop)
        }

        let pending = store.pendingSegments()
        guard !pending.isEmpty else {
            syncStatusMessage = "All conversations synced"
            recorder?.refreshQueueStats()
            return
        }

        guard let settings = recorder?.settings else { return }
        let resolvedDestination: WatchSyncDestination = destination ?? ((triggeredByCharger || isCharging) ? .macFirst : .phoneOnly)

        isSyncing = true
        defer {
            isSyncing = false
            browser.stop()
            recorder?.refreshQueueStats()
        }

        if resolvedDestination == .phoneOnly {
            if WCSession.isSupported(), WCSession.default.activationState == .activated {
                let queued = pumpPhoneRelayQueue(pending: pending, forceResetStalled: !triggeredByCharger)
                let totalPending = store.pendingSegments().count
                if queued > 0 {
                    syncStatusMessage = "Sending to iPhone (\(inFlightRelayCount) active, \(totalPending) left)"
                    store.appendDiagnostic("Paced Watch->iPhone queued \(queued) clip(s) (\(inFlightRelayCount) active, \(totalPending) pending)")
                    publishWatchStatusIfNeeded(reason: .syncFinished)
                } else if inFlightRelayCount > 0 {
                    syncStatusMessage = "Sending to iPhone (\(inFlightRelayCount) active, \(totalPending) left)"
                } else {
                    syncStatusMessage = "iPhone WatchConnectivity unavailable"
                }
            } else {
                syncStatusMessage = "iPhone not connected"
            }
            return
        }

        // `.macFirst`: Watch -> Mac direct over local Wi-Fi / Tailscale whenever on charger or requested on demand.
        if settings.isSyncConfigured {
            syncStatusMessage = "Finding Mac on local Wi-Fi…"
            store.appendDiagnostic("Watch->Mac sync started: \(pending.count) clip(s), charging=\(isCharging), host=\(settings.macHost), fallbacks=\(settings.macFallbackHosts.joined(separator: ","))")
            if let target = await resolveTargetMac(settings: settings, allowBonjourFallback: true) {
                store.appendDiagnostic("Resolved Mac at \(target.host):\(target.port) (\(target.name))")
                var uploaded = 0
                for segment in pending {
                    let audioURL = store.baseDirectory.appendingPathComponent(segment.fileName)
                    guard FileManager.default.fileExists(atPath: audioURL.path) else {
                        store.removeSegment(id: segment.id)
                        cancelInFlightPhoneTransfer(for: segment.id)
                        continue
                    }
                    syncStatusMessage = "Syncing \(uploaded + 1)/\(pending.count) to Mac…"
                    do {
                        _ = try await client.uploadSegment(
                            audioURL: audioURL,
                            metadata: segment,
                            host: target.host,
                            port: target.port,
                            pairingToken: settings.pairingToken
                        )
                        // Verified SHA-256 receipt confirmed — delete Watch copy and cancel any overlapping iPhone transfer.
                        store.removeSegment(id: segment.id)
                        try? FileManager.default.removeItem(at: audioURL)
                        cancelInFlightPhoneTransfer(for: segment.id)
                        uploaded += 1
                        syncedSegmentsCount += 1
                        recorder?.refreshQueueStats()
                        store.appendDiagnostic("Uploaded & verified segment \(segment.id.uuidString.prefix(8)) -> Mac")
                    } catch {
                        syncStatusMessage = error.localizedDescription
                        store.appendDiagnostic("Watch->Mac upload failed: \(error.localizedDescription)")
                        break
                    }
                }
                if uploaded > 0 {
                    lastSyncDate = Date()
                    WKInterfaceDevice.current().play(.success)
                    let remaining = store.pendingSegments().count
                    syncStatusMessage = remaining == 0
                        ? "Synced \(uploaded) clip\(uploaded == 1 ? "" : "s") to Mac"
                        : "Synced \(uploaded) to Mac, \(remaining) left"
                    publishWatchStatusIfNeeded(reason: .syncFinished)
                    return
                }
            }
        } else {
            store.appendDiagnostic("Watch->Mac skipped: pairing token not configured; trying iPhone")
        }

        // Fallback to paced Watch -> iPhone transfer if Mac isn't reachable right now (e.g. charging away from home).
        if settings.allowPhoneRelayFallback,
           WCSession.isSupported(),
           WCSession.default.activationState == .activated {
            let remaining = store.pendingSegments()
            let queued = pumpPhoneRelayQueue(pending: remaining, forceResetStalled: !triggeredByCharger)
            if queued > 0 {
                syncStatusMessage = "Mac offline · sending to iPhone (\(inFlightRelayCount) active, \(remaining.count) left)"
                store.appendDiagnostic("Mac unreachable; fell back to Watch->iPhone (\(queued) queued)")
                publishWatchStatusIfNeeded(reason: .syncFinished)
                return
            } else if inFlightRelayCount > 0 {
                syncStatusMessage = "Mac offline · sending to iPhone (\(inFlightRelayCount) active)"
                return
            }
        }

        if triggeredByCharger {
            syncStatusMessage = "Mac not reachable on Wi-Fi yet"
            scheduleNextNighttimeRefresh()
        } else {
            syncStatusMessage = settings.isSyncConfigured ? "Mac not found on local Wi-Fi" : "Set pairing code on iPhone"
        }
    }

    public func handleBackgroundRefresh() async {
        updateChargingState(autoTrigger: false)
        let pendingCount = store.pendingSegments().count
        store.appendDiagnostic("Background refresh wake: charging=\(isCharging) pending=\(pendingCount)")
        if isCharging && recorder?.settings.autoSyncWhileCharging == true && pendingCount > 0 {
            await handleChargerConnected()
        } else {
            publishWatchStatusIfNeeded(reason: .periodicHeartbeat)
        }
        scheduleNextNighttimeRefresh()
    }

    public func scheduleNextNighttimeRefresh() {
        let hasPending = !store.pendingSegments().isEmpty
        // Check more frequently while charging or when unsynced clips are queued on Watch.
        let interval: TimeInterval
        if isCharging && hasPending {
            interval = 5 * 60
        } else if hasPending {
            interval = 15 * 60
        } else {
            interval = 60 * 60
        }
        WKApplication.shared().scheduleBackgroundRefresh(
            withPreferredDate: Date().addingTimeInterval(interval),
            userInfo: nil
        ) { _ in }
    }

    // MARK: - Low-Power Watch Status Mirroring to iPhone

    public func currentWatchStatusSnapshot(now: Date = Date()) -> WatchStatusSnapshot {
        let device = WKInterfaceDevice.current()
        device.isBatteryMonitoringEnabled = true
        let rawLevel = device.batteryLevel
        let batteryPercent: Int? = rawLevel >= 0 ? Int((rawLevel * 100).rounded()) : nil
        let charging = (device.batteryState == .charging || device.batteryState == .full)

        let mode: WatchRecorderMode
        var errorMsg: String?
        var activeStart: Date?
        switch recorder?.state ?? .idle {
        case .idle:
            mode = .idle
        case .listening:
            mode = .listening
        case .recordingConversation(let startedAt):
            mode = .recordingConversation
            activeStart = startedAt
        case .interrupted:
            mode = .interrupted
        case .pausedLowBattery:
            mode = .pausedLowBattery
        case .error(let msg):
            mode = .error
            errorMsg = msg
        }

        return WatchStatusSnapshot(
            mode: mode,
            errorMessage: errorMsg,
            statusNote: recorder?.lastStatusNote ?? "Ready",
            updatedAt: now,
            activeSegmentStartedAt: activeStart,
            pendingSegmentCount: recorder?.pendingSegmentCount ?? 0,
            pendingBytes: recorder?.pendingBytes ?? 0,
            segmentsRecordedToday: recorder?.segmentsRecordedToday ?? 0,
            speechSecondsCapturedToday: recorder?.speechSecondsCapturedToday ?? 0,
            isCharging: charging,
            batteryPercent: batteryPercent,
            isSyncing: isSyncing,
            lastSyncDate: lastSyncDate,
            syncStatusMessage: syncStatusMessage
        )
    }

    public func consumePendingRemoteStartIfNeeded() {
        guard let expiry = pendingRemoteStartExpiry else { return }
        pendingRemoteStartExpiry = nil
        guard expiry > Date(), let recorder, !recorder.state.isActive else { return }
        store.appendDiagnostic("Applying pending remote Start Monitoring on foreground")
        recorder.startMonitoring()
    }

    public func publishWatchStatusIfNeeded(reason: WatchStatusPublishReason) {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated else { return }
        let now = Date()
        let snapshot = currentWatchStatusSnapshot(now: now)
        guard statusPublishPolicy.shouldPublish(snapshot, reason: reason, now: now) else { return }
        do {
            let data = try SyncProtocol.makeJSONEncoder().encode(snapshot)
            try WCSession.default.updateApplicationContext(["watchStatusJSON": data])
            statusPublishPolicy.recordPublished(snapshot, at: now)
        } catch {
            store.appendDiagnostic("Watch status context update failed: \(error.localizedDescription)")
        }
    }

    private func handleRecorderStateChanged(from oldState: WatchAudioRecorder.State, to newState: WatchAudioRecorder.State) {
        let isSpeechToggle: Bool
        switch (oldState, newState) {
        case (.listening, .recordingConversation), (.recordingConversation, .listening):
            isSpeechToggle = true
        default:
            isSpeechToggle = false
        }
        publishWatchStatusIfNeeded(reason: isSpeechToggle ? .speechStateChanged : .lifecycleTransition)
    }

    // MARK: - Private Helpers

    private func setupBrowserCallbacks() {
        browser.onServersChanged = { [weak self] servers in
            Task { @MainActor [weak self] in
                self?.discoveredMacs = servers
            }
        }
    }

    private func startChargingObserver() {
        batteryStateObserver = NotificationCenter.default.addObserver(
            forName: Notification.Name("WKInterfaceDeviceBatteryStateDidChangeNotification"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.updateChargingState(autoTrigger: true)
            }
        }
        batteryCheckTimer = Timer.scheduledTimer(withTimeInterval: 8, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.updateChargingState(autoTrigger: true)
            }
        }
    }

    private func resolveTargetMac(settings: RecorderSettings, allowBonjourFallback: Bool = true) async -> DiscoveredMacServer? {
        // 1. Race configured local Mac host AND known LAN/Tailscale fallback IPs concurrently.
        //    Use a 6s timeout + allowsCellularAccess (strictly guarded by LocalNetworkPolicy) so Watch Wi-Fi
        //    or proxied Tailscale has time to wake when placed on the charger.
        var candidates: [String] = []
        let primary = settings.macHost.trimmingCharacters(in: .whitespacesAndNewlines)
        if !primary.isEmpty { candidates.append(primary) }
        for fb in settings.macFallbackHosts {
            let cleaned = fb.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty && !cleaned.hasPrefix("169.254.") && !candidates.contains(cleaned) {
                candidates.append(cleaned)
            }
        }

        let validCandidates = candidates.filter { LocalNetworkPolicy.isLocalOnlyHost($0) }
        if !validCandidates.isEmpty {
            let probeClient = LocalSyncClient(timeout: 6.0, allowsCellularAccess: true)
            let port = settings.macPort
            let winner: DiscoveredMacServer? = await withTaskGroup(of: DiscoveredMacServer?.self) { group in
                for host in validCandidates {
                    group.addTask {
                        if let health = try? await probeClient.checkHealth(host: host, port: port), health.ok {
                            return DiscoveredMacServer(name: health.hostName, host: host, port: port)
                        }
                        return nil
                    }
                }
                for await result in group {
                    if let found = result {
                        group.cancelAll()
                        return found
                    }
                }
                return nil
            }
            if let winner { return winner }
            store.appendDiagnostic("Direct probes failed (6s) for: \(validCandidates.joined(separator: ", "))")
        }

        guard allowBonjourFallback else { return nil }

        browser.start()
        try? await Task.sleep(nanoseconds: 2_500_000_000)
        let peers = browser.currentServers()
        let probeClient = LocalSyncClient(timeout: 4.0, allowsCellularAccess: true)
        for peer in peers {
            if let health = try? await probeClient.checkHealth(host: peer.host, port: peer.port), health.ok {
                return peer
            }
        }
        store.appendDiagnostic("No Mac reachable via configured hosts or Bonjour (\(peers.count) peers)")
        return nil
    }

    private func cancelInFlightPhoneTransfer(for segmentID: UUID) {
        inFlightRelayIDs.remove(segmentID)
        guard WCSession.isSupported(), WCSession.default.activationState == .activated else {
            inFlightRelayCount = inFlightRelayIDs.count
            return
        }
        for transfer in WCSession.default.outstandingFileTransfers {
            if (transfer.file.metadata?["segmentID"] as? String) == segmentID.uuidString {
                transfer.cancel()
            }
        }
        inFlightRelayCount = inFlightRelayIDs.count
    }

    /// Feeds WatchConnectivity with at most `maxConcurrentRelayTransfers` (3) files at a time.
    /// Automatically cancels oversized/stalled OS transfer queues so `wcsessiond` never jams.
    @discardableResult
    private func pumpPhoneRelayQueue(pending: [AudioSegmentMetadata]? = nil, forceResetStalled: Bool = false) -> Int {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated else { return 0 }
        let session = WCSession.default
        let outstanding = session.outstandingFileTransfers
        let now = Date()

        let isOversizedBacklog = outstanding.count > Self.maxConcurrentRelayTransfers
        let isStalled = !outstanding.isEmpty
            && lastRelayProgressAt != .distantPast
            && now.timeIntervalSince(lastRelayProgressAt) > Self.relayStallTimeoutSeconds

        if (forceResetStalled && !outstanding.isEmpty) || isOversizedBacklog || isStalled {
            let reason = isOversizedBacklog ? "oversized backlog (\(outstanding.count))" : (forceResetStalled ? "manual reset" : "stalled >90s")
            for transfer in outstanding {
                transfer.cancel()
            }
            inFlightRelayIDs.removeAll()
            inFlightRelayCount = 0
            lastRelayProgressAt = now
            store.appendDiagnostic("Cancelled \(outstanding.count) WatchConnectivity transfer(s) (\(reason)); restarting paced queue")
        } else {
            let liveIDs: Set<UUID> = Set(
                outstanding.compactMap { transfer in
                    (transfer.file.metadata?["segmentID"] as? String).flatMap(UUID.init(uuidString:))
                }
            )
            inFlightRelayIDs = liveIDs
            inFlightRelayCount = liveIDs.count
        }

        let slotsAvailable = max(0, Self.maxConcurrentRelayTransfers - inFlightRelayIDs.count)
        guard slotsAvailable > 0 else { return 0 }

        let candidates = pending ?? store.pendingSegments()
        var queued = 0
        for segment in candidates {
            guard queued < slotsAvailable else { break }
            guard !inFlightRelayIDs.contains(segment.id) else { continue }
            let url = store.baseDirectory.appendingPathComponent(segment.fileName)
            guard FileManager.default.fileExists(atPath: url.path),
                  let encodedMeta = try? SyncProtocol.encodeMetadataHeader(segment) else {
                continue
            }
            inFlightRelayIDs.insert(segment.id)
            session.transferFile(url, metadata: [
                "segmentID": segment.id.uuidString,
                "metadataBase64": encodedMeta
            ])
            queued += 1
        }
        if queued > 0 {
            inFlightRelayCount = inFlightRelayIDs.count
            lastRelayProgressAt = now
        }
        return queued
    }

    private func activateWatchConnectivity() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        session.delegate = self
        session.activate()
    }
}

extension WatchSyncCoordinator: WCSessionDelegate {
    nonisolated public func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {
        if activationState == .activated {
            let ctx = session.receivedApplicationContext
            let outstandingCount = session.outstandingFileTransfers.count
            Task { @MainActor in
                if !ctx.isEmpty {
                    self.applyReceivedContext(ctx)
                }
                self.updateChargingState(autoTrigger: false)
                if self.isCharging && self.recorder?.settings.autoSyncWhileCharging == true && !self.store.pendingSegments().isEmpty {
                    await self.handleChargerConnected()
                } else if outstandingCount > Self.maxConcurrentRelayTransfers {
                    _ = self.pumpPhoneRelayQueue(forceResetStalled: true)
                    let rem = self.store.pendingSegments().count
                    if rem > 0 {
                        self.syncStatusMessage = "Sending to iPhone (\(self.inFlightRelayCount) active, \(rem) left)"
                    }
                } else if outstandingCount > 0 {
                    self.inFlightRelayCount = outstandingCount
                    self.lastRelayProgressAt = Date()
                }
                self.publishWatchStatusIfNeeded(reason: .lifecycleTransition)
            }
        }
    }

    nonisolated public func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        Task { @MainActor in
            self.applyReceivedContext(applicationContext)
        }
    }

    nonisolated public func session(
        _ session: WCSession,
        didReceiveMessage message: [String: Any],
        replyHandler: @escaping ([String: Any]) -> Void
    ) {
        let command = message["command"] as? String
        switch command {
        case "getWatchStatus":
            Task { @MainActor in
                let snapshot = self.currentWatchStatusSnapshot()
                if let data = try? SyncProtocol.makeJSONEncoder().encode(snapshot) {
                    replyHandler(["watchStatusJSON": data])
                } else {
                    replyHandler([:])
                }
            }
        case "syncNow", "syncToMac":
            Task { @MainActor in
                self.store.appendDiagnostic("Remote Watch->Mac sync requested from iPhone")
                await self.syncNow(destination: .macFirst, triggeredByCharger: false)
                let snapshot = self.currentWatchStatusSnapshot()
                if let data = try? SyncProtocol.makeJSONEncoder().encode(snapshot) {
                    replyHandler(["watchStatusJSON": data])
                } else {
                    replyHandler([:])
                }
            }
        case "syncToPhone":
            Task { @MainActor in
                self.store.appendDiagnostic("Remote Watch->iPhone sync requested from iPhone")
                await self.syncNow(destination: .phoneOnly, triggeredByCharger: false)
                let snapshot = self.currentWatchStatusSnapshot()
                if let data = try? SyncProtocol.makeJSONEncoder().encode(snapshot) {
                    replyHandler(["watchStatusJSON": data])
                } else {
                    replyHandler([:])
                }
            }
        case "startMonitoring":
            Task { @MainActor in
                self.store.appendDiagnostic("Remote Start Monitoring requested from iPhone")
                let result = await self.recorder?.startMonitoringFromRemote() ?? (started: false, message: "Recorder unavailable")
                if !result.started {
                    self.pendingRemoteStartExpiry = Date().addingTimeInterval(180)
                } else {
                    self.pendingRemoteStartExpiry = nil
                }
                self.publishWatchStatusIfNeeded(reason: .lifecycleTransition)
                let snapshot = self.currentWatchStatusSnapshot()
                var reply: [String: Any] = ["remoteCommandSuccess": result.started]
                if let msg = result.message { reply["remoteCommandMessage"] = msg }
                if let data = try? SyncProtocol.makeJSONEncoder().encode(snapshot) {
                    reply["watchStatusJSON"] = data
                }
                replyHandler(reply)
            }
        case "stopMonitoring":
            Task { @MainActor in
                self.store.appendDiagnostic("Remote Stop Monitoring requested from iPhone")
                self.pendingRemoteStartExpiry = nil
                if self.recorder?.state.isActive == true {
                    WKInterfaceDevice.current().play(.stop)
                    self.recorder?.stopMonitoring(reason: .manualStop)
                }
                self.publishWatchStatusIfNeeded(reason: .lifecycleTransition)
                let snapshot = self.currentWatchStatusSnapshot()
                var reply: [String: Any] = ["remoteCommandSuccess": true]
                if let data = try? SyncProtocol.makeJSONEncoder().encode(snapshot) {
                    reply["watchStatusJSON"] = data
                }
                replyHandler(reply)
            }
        default:
            replyHandler([:])
        }
    }

    nonisolated public func session(_ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: Error?) {
        let segIDString = fileTransfer.file.metadata?["segmentID"] as? String
        Task { @MainActor in
            self.lastRelayProgressAt = Date()
            if let segIDString, let segID = UUID(uuidString: segIDString) {
                self.inFlightRelayIDs.remove(segID)
                self.inFlightRelayCount = self.inFlightRelayIDs.count
                if error == nil {
                    self.store.removeSegment(id: segID)
                    self.syncedSegmentsCount += 1
                    self.lastSyncDate = Date()
                    self.recorder?.refreshQueueStats()
                    self.store.appendDiagnostic("WatchConnectivity transfer finished for \(segID.uuidString.prefix(8))")

                    // If Watch is now on the charger, switch immediately to fast direct Watch -> Mac Wi-Fi!
                    self.updateChargingState(autoTrigger: false)
                    let remaining = self.store.pendingSegments()
                    if !remaining.isEmpty {
                        if self.isCharging && self.recorder?.settings.autoSyncWhileCharging == true {
                            await self.handleChargerConnected()
                        } else {
                            _ = self.pumpPhoneRelayQueue(pending: remaining, forceResetStalled: false)
                            self.syncStatusMessage = "Sent \(self.syncedSegmentsCount) · \(remaining.count) left"
                        }
                    } else {
                        self.syncStatusMessage = "All clips synced"
                        WKInterfaceDevice.current().play(.success)
                    }
                    self.publishWatchStatusIfNeeded(reason: .syncFinished)
                } else {
                    let nsErr = error! as NSError
                    // Ignore expected cancellation errors from our own stall-recovery reset.
                    if !(nsErr.domain == WCErrorDomain && nsErr.code == WCError.Code.transferTimedOut.rawValue) {
                        self.store.appendDiagnostic("WatchConnectivity transfer error (\(segID.uuidString.prefix(8))): \(error!.localizedDescription)")
                    }
                }
            }
        }
    }

    @MainActor
    private func applyReceivedContext(_ context: [String: Any]) {
        if let data = context["settingsJSON"] as? Data,
           let incoming = try? SyncProtocol.makeJSONDecoder().decode(RecorderSettings.self, from: data) {
            recorder?.settings = incoming
            syncStatusMessage = incoming.isSyncConfigured ? "Paired with Mac" : "Pairing cleared"
            store.appendDiagnostic("Applied iPhone settings: host=\(incoming.macHost) fallbacks=\(incoming.macFallbackHosts.count)")
        }

        updateChargingState(autoTrigger: false)

        if let cmd = context["remoteControlCommand"] as? String,
           let ctrlID = context["remoteControlID"] as? Double,
           ctrlID > lastHandledControlRequestID {
            lastHandledControlRequestID = ctrlID
            // Ignore stale commands older than 5 minutes (e.g. after a reboot).
            let age = Date().timeIntervalSince1970 - ctrlID
            if age < 300 {
                if cmd == "stop" {
                    pendingRemoteStartExpiry = nil
                    if recorder?.state.isActive == true {
                        store.appendDiagnostic("Applying queued iPhone Stop Monitoring command")
                        WKInterfaceDevice.current().play(.stop)
                        recorder?.stopMonitoring(reason: .manualStop)
                        publishWatchStatusIfNeeded(reason: .lifecycleTransition)
                    }
                } else if cmd == "start" {
                    if recorder?.state.isActive != true {
                        store.appendDiagnostic("Applying queued iPhone Start Monitoring command")
                        Task {
                            let res = await self.recorder?.startMonitoringFromRemote() ?? (started: false, message: nil)
                            if !res.started {
                                self.pendingRemoteStartExpiry = Date().addingTimeInterval(180)
                            }
                            self.publishWatchStatusIfNeeded(reason: .lifecycleTransition)
                        }
                    }
                }
            }
        }

        let pendingCount = store.pendingSegments().count
        if let reqID = context["syncRequestID"] as? Double, reqID > lastHandledSyncRequestID {
            lastHandledSyncRequestID = reqID
            if pendingCount > 0 {
                let targetStr = (context["syncRequestTarget"] as? String) ?? "mac"
                let dest: WatchSyncDestination = (targetStr == "phone") ? .phoneOnly : .macFirst
                store.appendDiagnostic("Handling queued iPhone sync request -> \(dest.rawValue) (\(pendingCount) clip(s))")
                Task { await syncNow(destination: dest, triggeredByCharger: false) }
                return
            }
        }

        if isCharging && recorder?.settings.autoSyncWhileCharging == true && pendingCount > 0 {
            Task { await handleChargerConnected() }
        }
    }
}
