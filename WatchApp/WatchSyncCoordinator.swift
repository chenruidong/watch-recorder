import Foundation
import WatchKit
import WatchConnectivity
import Combine

/// Handles zero-cloud nighttime charging sync from Apple Watch to Mac over local Wi-Fi.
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
    private let client = LocalSyncClient(timeout: 12)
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

        await syncNow(triggeredByCharger: true)

        if wasActive {
            // Now that sync/handoff is queued, release the microphone & audio session for overnight charging.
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

    /// Runs a local Wi-Fi sync pass right now (triggered by nighttime charger or Sync Now button).
    public func syncNow(triggeredByCharger: Bool = false) async {
        guard !isSyncing else { return }

        // If the user taps Sync Now while a conversation is still open, finalize it first so it gets synced.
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
        if !settings.preferPhoneTriage && !settings.isSyncConfigured {
            syncStatusMessage = "Set pairing code on iPhone"
            store.appendDiagnostic("Sync skipped: pairing token not configured")
            return
        }

        isSyncing = true
        defer {
            isSyncing = false
            browser.stop()
            recorder?.refreshQueueStats()
        }

        // When iPhone Triage mode is enabled (default), hand clips straight to iPhone via WatchConnectivity
        // using a paced 3-file sliding window so `wcsessiond` never jams on large batches.
        if settings.preferPhoneTriage,
           settings.allowPhoneRelayFallback,
           WCSession.isSupported(),
           WCSession.default.activationState == .activated {
            let forceReset = !triggeredByCharger
            let queued = pumpPhoneRelayQueue(pending: pending, forceResetStalled: forceReset)
            if queued > 0 {
                let totalPending = store.pendingSegments().count
                syncStatusMessage = "Sending to iPhone (\(inFlightRelayCount) active, \(totalPending) left)"
                store.appendDiagnostic("Paced relay queued \(queued) clip(s) (\(inFlightRelayCount) active, \(totalPending) pending)")
                publishWatchStatusIfNeeded(reason: .syncFinished)
                return
            } else if inFlightRelayCount > 0 {
                syncStatusMessage = "Sending to iPhone (\(inFlightRelayCount) active, \(pending.count) left)"
                return
            }
        }

        guard settings.isSyncConfigured else {
            syncStatusMessage = "Set pairing code on iPhone"
            return
        }

        syncStatusMessage = "Finding Mac on local Wi-Fi…"
        store.appendDiagnostic("Sync started: \(pending.count) clip(s), host=\(settings.macHost), fallbacks=\(settings.macFallbackHosts.joined(separator: ","))")
        let target = await resolveTargetMac(settings: settings)

        if let target {
            store.appendDiagnostic("Resolved Mac at \(target.host):\(target.port) (\(target.name))")
            var uploaded = 0
            for segment in pending {
                let audioURL = store.baseDirectory.appendingPathComponent(segment.fileName)
                guard FileManager.default.fileExists(atPath: audioURL.path) else {
                    store.removeSegment(id: segment.id)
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
                    // Verified SHA-256 receipt confirmed — safe to delete Watch copy.
                    store.removeSegment(id: segment.id)
                    try? FileManager.default.removeItem(at: audioURL)
                    uploaded += 1
                    syncedSegmentsCount += 1
                    recorder?.refreshQueueStats()
                    store.appendDiagnostic("Uploaded & verified segment \(segment.id.uuidString.prefix(8))")
                } catch {
                    syncStatusMessage = error.localizedDescription
                    store.appendDiagnostic("Upload failed: \(error.localizedDescription)")
                    break
                }
            }
            if uploaded > 0 {
                lastSyncDate = Date()
                WKInterfaceDevice.current().play(.success)
                let remaining = store.pendingSegments().count
                syncStatusMessage = remaining == 0
                    ? "Synced \(uploaded) clip\(uploaded == 1 ? "" : "s") to Mac"
                    : "Synced \(uploaded), \(remaining) left"
                publishWatchStatusIfNeeded(reason: .syncFinished)
                return
            }
        }

        // Optional peer-to-peer local fallback via iPhone Companion if Watch can't reach Mac directly.
        if settings.allowPhoneRelayFallback,
           WCSession.isSupported(),
           WCSession.default.activationState == .activated {
            let queued = pumpPhoneRelayQueue(pending: pending, forceResetStalled: !triggeredByCharger)
            if queued > 0 {
                syncStatusMessage = "Relaying to iPhone (\(inFlightRelayCount) active, \(pending.count) left)"
                store.appendDiagnostic("Queued \(queued) clip(s) via paced WatchConnectivity iPhone relay")
                publishWatchStatusIfNeeded(reason: .syncFinished)
                return
            }
        }

        if triggeredByCharger {
            syncStatusMessage = "Mac not reachable on Wi-Fi yet"
            scheduleNextNighttimeRefresh()
        } else if target == nil {
            syncStatusMessage = "Mac not found on local Wi-Fi"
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

    private func resolveTargetMac(settings: RecorderSettings) async -> DiscoveredMacServer? {
        // 1. Race configured local Mac host AND known LAN/Tailscale fallback IPs concurrently (fast 4s probe).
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
            let probeClient = LocalSyncClient(timeout: 2.5)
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
            store.appendDiagnostic("Direct probes failed (2.5s) for: \(validCandidates.joined(separator: ", "))")
        }

        // 2. Skip slow Bonjour browse when iPhone WatchConnectivity relay is ready & allowed,
        // because paired Apple Watch traffic proxies through iPhone rather than direct LAN mDNS.
        if settings.allowPhoneRelayFallback,
           WCSession.isSupported(),
           WCSession.default.activationState == .activated {
            return nil
        }

        browser.start()
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        let peers = browser.currentServers()
        let probeClient = LocalSyncClient(timeout: 2.5)
        for peer in peers {
            if let health = try? await probeClient.checkHealth(host: peer.host, port: peer.port), health.ok {
                return peer
            }
        }
        store.appendDiagnostic("No Mac reachable via configured hosts or Bonjour (\(peers.count) peers)")
        return nil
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
                // Clear any jammed oversized backlog left over from earlier versions and resume paced transfers.
                if outstandingCount > Self.maxConcurrentRelayTransfers {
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
        case "syncNow":
            Task { @MainActor in
                self.store.appendDiagnostic("Remote Sync Now requested from iPhone")
                await self.syncNow(triggeredByCharger: false)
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

                    // Immediately pump the next clip(s) into the 3-slot sliding window!
                    let remaining = self.store.pendingSegments()
                    if !remaining.isEmpty {
                        _ = self.pumpPhoneRelayQueue(pending: remaining, forceResetStalled: false)
                        self.syncStatusMessage = "Sent \(self.syncedSegmentsCount) · \(remaining.count) left"
                    } else {
                        self.syncStatusMessage = "All clips sent to iPhone"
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
                store.appendDiagnostic("Handling queued iPhone sync request (\(pendingCount) clip(s))")
                Task { await syncNow(triggeredByCharger: false) }
                return
            }
        }

        if isCharging && recorder?.settings.autoSyncWhileCharging == true && pendingCount > 0 {
            Task { await handleChargerConnected() }
        }
    }
}
